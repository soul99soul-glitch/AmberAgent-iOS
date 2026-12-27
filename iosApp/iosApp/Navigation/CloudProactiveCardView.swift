import SwiftUI

// MARK: - Cloud Proactive Card Presentation Model

enum CloudProactiveCardAction: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case act
    case snooze
    case mute

    var id: String { rawValue }

    var title: String {
        switch self {
        case .act:
            return macGatewayL("让 Amber 处理")
        case .snooze:
            return macGatewayL("1 小时后")
        case .mute:
            return macGatewayL("减少此类")
        }
    }

    var systemImage: String {
        switch self {
        case .act:
            return "sparkles"
        case .snooze:
            return "clock"
        case .mute:
            return "bell.slash"
        }
    }

    var successMessage: String {
        switch self {
        case .act:
            return macGatewayL("已交由 Amber 处理")
        case .snooze:
            return macGatewayL("已推迟 1 小时")
        case .mute:
            return macGatewayL("已减少此类提醒")
        }
    }

    var isProminent: Bool {
        self == .act
    }
}

struct CloudProactiveCardPresentation: Equatable, Sendable {
    let signalId: String?
    let sourceLabel: String
    let sourceIconName: String
    let title: String
    let bodyText: String
    let isUrgent: Bool
    let urgentBadgeText: String?
    let isSilent: Bool
    let actions: [CloudProactiveCardAction]
    let hasMetadata: Bool
    let createdAtMs: Int64?
    let formattedTimestamp: String?
    let pixelHelperKey: String

    init(event: MacGatewayCloudDialogueEvent, timeZone: TimeZone = .current) {
        let meta = event.proactive
        self.hasMetadata = meta != nil
        self.signalId = event.proactiveSignalId
        let trimmedTopic = meta?.topicKey.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTopic.isEmpty {
            self.pixelHelperKey = trimmedTopic
        } else if let signal = event.proactiveSignalId?.trimmingCharacters(in: .whitespacesAndNewlines), !signal.isEmpty {
            self.pixelHelperKey = signal
        } else {
            self.pixelHelperKey = event.id
        }
        let effectiveTimestampMs: Int64? = {
            if let created = event.createdAtMs, created > 0 { return created }
            if let updated = event.updatedAtMs, updated > 0 { return updated }
            return nil
        }()
        self.createdAtMs = effectiveTimestampMs
        self.formattedTimestamp = effectiveTimestampMs.flatMap { ms in
            let text = CloudProactiveCenterPresentation.formatTimestamp(ms, timeZone: timeZone)
            return text.isEmpty ? nil : text
        }

        let rawSource = meta?.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawSource.isEmpty {
            self.sourceLabel = rawSource
        } else {
            self.sourceLabel = Self.fallbackSourceLabel(forCategory: meta?.category)
        }
        self.sourceIconName = Self.sourceIcon(forCategory: meta?.category)

        let rawTitle = meta?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = rawTitle.isEmpty ? macGatewayL("主动提醒") : rawTitle

        let trimmedBody = stripAssistantBubbleSplitMarkers(text: event.text).trimmingCharacters(in: .whitespacesAndNewlines)
        self.bodyText = trimmedBody.isEmpty ? macGatewayL("暂无详细内容") : trimmedBody

        let normalizedUrgency = meta?.urgency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "normal"
        self.isUrgent = normalizedUrgency == "urgent"
        self.urgentBadgeText = self.isUrgent ? macGatewayL("紧急") : nil
        self.isSilent = meta?.silent ?? false

        if let rawActions = meta?.actions {
            self.actions = Self.parseActions(rawActions)
        } else {
            self.actions = []
        }
    }

    static func fallbackSourceLabel(forCategory rawCategory: String?) -> String {
        let normalized = rawCategory?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        switch normalized {
        case "CLOCK_CRON":
            return macGatewayL("定时提醒")
        case "EXTERNAL_SENSOR":
            return macGatewayL("外部监控")
        case "EDGE_NODE_EVENT":
            return macGatewayL("设备动态")
        case "MEMORY_COMMITMENT":
            return macGatewayL("承诺跟进")
        case "TASK_LIFECYCLE":
            return macGatewayL("任务动态")
        default:
            return macGatewayL("主动提醒")
        }
    }

    static func sourceIcon(forCategory rawCategory: String?) -> String {
        let normalized = rawCategory?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        switch normalized {
        case "CLOCK_CRON":
            return "clock.badge"
        case "EXTERNAL_SENSOR":
            return "antenna.radiowaves.left.and.right"
        case "EDGE_NODE_EVENT":
            return "desktopcomputer"
        case "MEMORY_COMMITMENT":
            return "bookmark.circle"
        case "TASK_LIFECYCLE":
            return "checklist"
        default:
            return "sparkles"
        }
    }

    static func parseActions(_ rawActions: [String]) -> [CloudProactiveCardAction] {
        var result: [CloudProactiveCardAction] = []
        var seen = Set<CloudProactiveCardAction>()
        for raw in rawActions {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let action = CloudProactiveCardAction(rawValue: normalized),
                  seen.insert(action).inserted else {
                continue
            }
            result.append(action)
        }
        return result
    }
}

// MARK: - Read-only Reply Reference Card (§5.1)

struct CloudReplyToReferenceCard: View {
    let replyTo: MacGatewayCloudDialogueReplyTo
    var onTapLoadedTarget: (() -> Bool)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedUnloadedPreview = false

    private var isUnavailable: Bool {
        replyTo.unavailable || replyTo.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Button {
            guard !isUnavailable else { return }
            if onTapLoadedTarget?() != true {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.25, dampingFraction: 0.85)) {
                    expandedUnloadedPreview.toggle()
                }
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isUnavailable ? AmberTheme.muted.opacity(0.45) : AmberTheme.accent.opacity(0.75))
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: replyTo.role == "user" ? macGatewayL("引用原问题") : macGatewayL("引用原回复"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                    Text(verbatim: isUnavailable ? macGatewayL("原消息不可用") : replyTo.preview)
                        .font(.caption)
                        .foregroundStyle(isUnavailable ? AmberTheme.muted : AmberTheme.foreground2)
                        .lineLimit(expandedUnloadedPreview ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AmberTheme.surface2.opacity(0.72), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.7)
            }
        }
        .buttonStyle(.plain)
        .disabled(isUnavailable)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: isUnavailable ? macGatewayL("原消息不可用") : "\(replyTo.role == "user" ? macGatewayL("引用原问题") : macGatewayL("引用原回复"))：\(replyTo.preview)"))
        .accessibilityIdentifier("chat.cloudReplyTo.\(replyTo.eventId)")
    }
}

struct CloudReactionBadgeGroup: Equatable, Identifiable {
    let emoji: String
    let hasUser: Bool
    let hasAgent: Bool
    let count: Int
    let animationKeys: [String]
    var id: String { emoji }
}

struct CloudMessageReactionPillsView: View {
    let targetCanonicalKey: String
    let reactions: [String: MacGatewayMessageReactionState]
    var animatedKeys: Set<String> = []
    var canToggleUserReaction: Bool = true
    var onToggleUserReaction: ((String) -> Void)? = nil
    var overlappingBubble: Bool = false
    var isUserBubble: Bool = false
    var specialistBotEmoji: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    static func groupedReactions(
        _ reactions: [String: MacGatewayMessageReactionState],
        targetCanonicalKey: String
    ) -> [CloudReactionBadgeGroup] {
        var order: [String] = []
        var byEmoji: [String: [(actor: String, state: MacGatewayMessageReactionState)]] = [:]
        for actor in [MacGatewayMessageReactionConstants.actorAgent, MacGatewayMessageReactionConstants.actorUser] {
            guard let state = reactions[actor] else { continue }
            let clean = state.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if byEmoji[clean] == nil { order.append(clean) }
            byEmoji[clean, default: []].append((actor, state))
        }
        return order.compactMap { emoji in
            guard let items = byEmoji[emoji], !items.isEmpty else { return nil }
            let hasUser = items.contains { $0.actor == MacGatewayMessageReactionConstants.actorUser }
            let hasAgent = items.contains { $0.actor == MacGatewayMessageReactionConstants.actorAgent }
            let animKeys = items.map { "\(targetCanonicalKey)|\($0.actor)|\($0.state.seq)|\($0.state.emoji)" }
            return CloudReactionBadgeGroup(
                emoji: emoji,
                hasUser: hasUser,
                hasAgent: hasAgent,
                count: items.count,
                animationKeys: animKeys
            )
        }
    }

    private var groupedEntries: [CloudReactionBadgeGroup] {
        Self.groupedReactions(reactions, targetCanonicalKey: targetCanonicalKey)
    }

    var body: some View {
        if !groupedEntries.isEmpty {
            HStack(spacing: 6) {
                ForEach(groupedEntries) { group in
                    let shouldAnimate = group.animationKeys.contains { animatedKeys.contains($0) }
                    let canTap = group.hasUser && canToggleUserReaction && onToggleUserReaction != nil
                    Button {
                        if canTap {
                            onToggleUserReaction?(group.emoji)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: group.emoji)
                                .font(.system(size: 13))
                            if group.hasAgent {
                                AgentReactionMiniAvatarView(
                                    size: 16,
                                    specialistBotEmoji: specialistBotEmoji
                                )
                            }
                            if group.count > 1 {
                                Text(verbatim: "\(group.count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(group.hasUser ? AmberTheme.accent : AmberTheme.muted)
                            }
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, (group.hasAgent && group.count <= 1) ? 5 : 7)
                        .padding(.vertical, 3)
                        .background(
                            group.hasUser ? AmberTheme.accentTint : AmberTheme.surface,
                            in: Capsule(style: .continuous)
                        )
                        .overlay {
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    group.hasUser ? AmberTheme.accent.opacity(0.45) : AmberTheme.borderSoft,
                                    lineWidth: 0.75
                                )
                        }
                        .padding(overlappingBubble ? 1.5 : 0)
                        .background {
                            if overlappingBubble {
                                Capsule(style: .continuous)
                                    .fill(AmberTheme.background)
                            }
                        }
                        .shadow(
                            color: overlappingBubble && colorScheme != .dark ? .black.opacity(0.06) : .clear,
                            radius: 2,
                            x: 0,
                            y: 1
                        )
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(canTap)
                    .accessibilityLabel(
                        Text(verbatim: {
                            if group.hasUser && group.hasAgent {
                                return "你和 Amber 都对这条消息回应了 \(group.emoji)"
                            } else if group.hasUser {
                                return "你对这条消息回应了 \(group.emoji)"
                            } else {
                                return "Amber 对这条消息回应了 \(group.emoji)"
                            }
                        }())
                    )
                    .transition(
                        shouldAnimate
                            ? (reduceMotion ? .opacity : .scale(scale: 0.74).combined(with: .opacity))
                            : .identity
                    )
                }
            }
            .padding(.trailing, overlappingBubble && isUserBubble ? 10 : 0)
            .padding(.leading, overlappingBubble && !isUserBubble ? 10 : 0)
            .padding(.top, overlappingBubble ? -12 : 0)
            .zIndex(overlappingBubble ? 2 : 0)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.26, dampingFraction: 0.74),
                value: reactions
            )
            .accessibilityIdentifier("chat.messageReactions.\(targetCanonicalKey)")
        }
    }
}

private struct AgentReactionMiniAvatarView: View {
    @Environment(\.chatBotAvatarURL) private var botAvatarURL
    let size: CGFloat
    var specialistBotEmoji: String? = nil

    var body: some View {
        ZStack {
            Circle()
                .fill(AmberTheme.accentTint)
            if let emoji = specialistBotEmoji?.trimmingCharacters(in: .whitespacesAndNewlines), !emoji.isEmpty {
                SpecialistBotAvatarView(url: botAvatarURL, emoji: emoji, diameter: size)
            } else if AmberPersonaStore.shared.preset == .customPortrait,
                      let uiImage = AmberPersonaStore.shared.customAvatarImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                let rawName = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let initial = String((rawName.isEmpty ? "A" : rawName).prefix(1))
                Text(verbatim: initial)
                    .font(.system(size: max(8.5, size * 0.56), weight: .semibold))
                    .foregroundStyle(AmberTheme.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle()
                .strokeBorder(AmberTheme.borderSoft.opacity(0.8), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Structured Proactive Timeline Card

struct CloudProactiveCardView: View {
    let event: MacGatewayCloudDialogueEvent
    var isHighlighted: Bool = false
    @ObservedObject var store: CloudProactiveStore
    var reactions: [String: MacGatewayMessageReactionState] = [:]
    var targetCanonicalKey: String = ""
    var animatedReactionKeys: Set<String> = []
    var reactionNotice: String? = nil
    var canReply: Bool = false
    var canReact: Bool = false
    var onReply: (() -> Void)? = nil
    var onToggleReaction: ((String) -> Void)? = nil
    var onTapQuote: ((MacGatewayCloudDialogueReplyTo) -> Bool)? = nil
    var onActionCompleted: ((CloudProactiveCardAction) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var pixelHelpers: IOSProactivePixelHelperStore?
    @State private var inFlightAction: CloudProactiveCardAction?
    @State private var localQuote: MacGatewayCloudDialogueReplyTo?
    @State private var completedAction: CloudProactiveCardAction?
    @State private var feedbackMessage: String?
    @State private var isErrorFeedback = false
    @State private var needsRepliedFeedback = false

    init(
        event: MacGatewayCloudDialogueEvent,
        isHighlighted: Bool = false,
        store: CloudProactiveStore = .shared,
        reactions: [String: MacGatewayMessageReactionState] = [:],
        targetCanonicalKey: String = "",
        animatedReactionKeys: Set<String> = [],
        reactionNotice: String? = nil,
        canReply: Bool = false,
        canReact: Bool = false,
        onReply: (() -> Void)? = nil,
        onToggleReaction: ((String) -> Void)? = nil,
        onTapQuote: ((MacGatewayCloudDialogueReplyTo) -> Bool)? = nil,
        onActionCompleted: ((CloudProactiveCardAction) -> Void)? = nil
    ) {
        self.event = event
        self.isHighlighted = isHighlighted
        self._store = ObservedObject(wrappedValue: store)
        self.reactions = reactions
        self.targetCanonicalKey = targetCanonicalKey
        self.animatedReactionKeys = animatedReactionKeys
        self.reactionNotice = reactionNotice
        self.canReply = canReply
        self.canReact = canReact
        self.onReply = onReply
        self.onToggleReaction = onToggleReaction
        self.onTapQuote = onTapQuote
        self.onActionCompleted = onActionCompleted
    }

    private var presentation: CloudProactiveCardPresentation {
        CloudProactiveCardPresentation(event: event)
    }

    private var borderColor: Color {
        if isHighlighted {
            return AmberTheme.accent
        }
        if presentation.isUrgent {
            return MacDelegationSemanticInk.danger.opacity(colorScheme == .dark ? 0.55 : 0.4)
        }
        return AmberTheme.borderSoft
    }

    private var borderLineWidth: CGFloat {
        isHighlighted ? 1.8 : (presentation.isUrgent ? 1.1 : 0.8)
    }

    private var cardBackground: Color {
        if isHighlighted {
            return AmberTheme.accent.opacity(colorScheme == .dark ? 0.14 : 0.07)
        }
        return AmberTheme.surface
    }

    var body: some View {
        let model = presentation
        VStack(alignment: .leading, spacing: 11) {
            if event.assistantSourceSuffix == nil || event.voiceMessage != nil {
                ChatAgentName(sourceSuffix: event.assistantSourceSuffix)
            } else {
                headerSection(model)
            }

            if let replyTo = localQuote ?? event.replyTo {
                CloudReplyToReferenceCard(replyTo: replyTo) {
                    localQuote == nil && (onTapQuote?(replyTo) ?? false)
                }
            }

            Group {
                if let voice = event.voiceMessage {
                    CloudVoiceRow(eventID: event.id, voice: voice, text: model.bodyText) { Text(verbatim: $0) }
                } else {
                    Text(verbatim: model.bodyText)
                }
            }
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground2)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if !reactions.isEmpty {
                CloudMessageReactionPillsView(
                    targetCanonicalKey: targetCanonicalKey.isEmpty ? event.id : targetCanonicalKey,
                    reactions: reactions,
                    animatedKeys: animatedReactionKeys,
                    canToggleUserReaction: canReact,
                    onToggleUserReaction: onToggleReaction
                )
            }

            if let reactionNotice, !reactionNotice.isEmpty {
                Text(verbatim: reactionNotice)
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !model.actions.isEmpty {
                actionBar(model)
            }

            if let feedbackMessage, !feedbackMessage.isEmpty {
                feedbackBanner(feedbackMessage)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderLineWidth)
        }
        .contextMenu {
            if canReply, let onReply {
                Button {
                    onReply()
                } label: {
                    Label(macGatewayL("引用回复"), systemImage: "arrowshape.turn.up.left")
                }
            }
            if canReact, let onToggleReaction {
                let currentEmoji = reactions[MacGatewayMessageReactionConstants.actorUser]?.emoji
                ForEach(MacGatewayMessageReactionConstants.proactiveWhitelist, id: \.self) { emoji in
                    Button {
                        onToggleReaction(emoji)
                    } label: {
                        Text(verbatim: currentEmoji == emoji ? "\(emoji) 撤回" : emoji)
                    }
                }
            }
        }
        .task(id: event.timelineOrigin) {
            localQuote = nil
            guard let anchor = event.localAnchorMessageId else { return }
            let slot = MacGatewayStore.shared.slot(for: .cloud)
            guard let client = slot.client, let device = slot.connection?.deviceId,
                  let conversations = slot.chatSync.conversations else { return }
            let quote = await event.localQuote(deviceID: device) {
                try await conversations.storylineAnchor(in: $0, messageID: anchor)
            }
            guard !Task.isCancelled, slot.client === client else { return }
            localQuote = quote
        }
        .animation(.easeInOut(duration: 0.22), value: isHighlighted)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.cloudProactive.card.\(model.signalId ?? event.id)")
    }

    private func headerSection(_ model: CloudProactiveCardPresentation) -> some View {
        let helperName = pixelHelpers?.existingHelperName(forKey: model.pixelHelperKey)
            ?? ChatSubAgentPixelSpriteLibrary.spriteName(for: model.pixelHelperKey)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 6) {
                HStack(spacing: 4) {
                    ChatSubAgentPixelAvatar(
                        identity: helperName,
                        size: 16,
                        isRunning: false
                    )
                    Text(verbatim: helperName)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(AmberTheme.foreground)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(AmberTheme.surface2, in: Capsule(style: .continuous))

                HStack(spacing: 4) {
                    Image(systemName: model.sourceIconName)
                        .font(.caption2.weight(.semibold))
                    Text(verbatim: model.sourceLabel)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(AmberTheme.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(AmberTheme.accentTint, in: Capsule(style: .continuous))

                if let urgentText = model.urgentBadgeText {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.semibold))
                        Text(verbatim: urgentText)
                            .font(.caption2.weight(.bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        MacDelegationSemanticInk.danger.opacity(colorScheme == .dark ? 0.22 : 0.12),
                        in: Capsule(style: .continuous)
                    )
                    .accessibilityLabel(Text(verbatim: macGatewayL("紧急提醒")))
                }

                Spacer(minLength: 0)

                if let timestamp = model.formattedTimestamp {
                    Text(verbatim: timestamp)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                }
            }

            Text(verbatim: model.title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: model.pixelHelperKey) {
            let store = IOSProactivePixelHelperStore.shared
            store.helperName(forKey: model.pixelHelperKey)
            pixelHelpers = store
        }
    }

    @ViewBuilder
    private func actionBar(_ model: CloudProactiveCardPresentation) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(model.actions) { action in
                    actionButton(action, model: model, expandsFullWidth: false)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.actions) { action in
                    actionButton(action, model: model, expandsFullWidth: dynamicTypeSize.isAccessibilitySize)
                }
            }
        }
        .padding(.top, 2)
    }

    private func actionButton(
        _ action: CloudProactiveCardAction,
        model: CloudProactiveCardPresentation,
        expandsFullWidth: Bool
    ) -> some View {
        let isRunning = inFlightAction == action
        let isBusy = inFlightAction != nil
        let isCompleted = completedAction == action && !isErrorFeedback

        let foreground: Color = {
            if action.isProminent {
                return AmberTheme.accentInk
            }
            if isCompleted {
                return MacDelegationSemanticInk.success
            }
            return action == .mute ? AmberTheme.muted : AmberTheme.foreground
        }()

        let fill: Color = {
            if action.isProminent {
                return AmberTheme.accent
            }
            if isCompleted {
                return MacDelegationSemanticInk.success.opacity(colorScheme == .dark ? 0.2 : 0.12)
            }
            return AmberTheme.surface2
        }()

        return Button {
            perform(action, signalId: model.signalId)
        } label: {
            HStack(spacing: 5) {
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(foreground)
                } else {
                    Image(systemName: isCompleted ? "checkmark" : action.systemImage)
                        .font(.caption.weight(.semibold))
                }
                Text(verbatim: action == .act && needsRepliedFeedback ? macGatewayL("重试记录反馈") : action.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .frame(maxWidth: expandsFullWidth ? .infinity : nil, minHeight: 34)
            .background(fill, in: Capsule(style: .continuous))
            .overlay {
                if !action.isProminent {
                    Capsule(style: .continuous)
                        .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.6)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .opacity(isBusy && !isRunning ? 0.55 : 1.0)
        .accessibilityIdentifier("chat.cloudProactive.action.\(action.rawValue)")
    }

    private func feedbackBanner(_ message: String) -> some View {
        let tint = isErrorFeedback ? MacDelegationSemanticInk.warning : MacDelegationSemanticInk.success
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: isErrorFeedback ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(isErrorFeedback ? tint : AmberTheme.foreground2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tint.opacity(colorScheme == .dark ? 0.16 : 0.1),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func perform(_ action: CloudProactiveCardAction, signalId: String?) {
        guard inFlightAction == nil else { return }
        inFlightAction = action
        feedbackMessage = nil
        isErrorFeedback = false

        Task { @MainActor in
            let scope = event.requiresConversationScope ? event.conversationId : nil
            var replyFeedbackError: String?
            let succeeded: Bool
            switch action {
            case .act:
                if needsRepliedFeedback, let signalId {
                    succeeded = await store.sendFeedback(signalId: signalId, action: .replied, conversationId: scope)
                    needsRepliedFeedback = !succeeded
                    replyFeedbackError = succeeded ? nil : store.lastError
                } else {
                    switch await store.submitAct(on: event) {
                    case .sendFailed: succeeded = false
                    case .submitted: succeeded = true
                    case .submittedWithFeedbackError(let message):
                        succeeded = true
                        needsRepliedFeedback = true
                        replyFeedbackError = message
                    }
                }
            case .snooze:
                if let signalId {
                    succeeded = await store.sendFeedback(signalId: signalId, action: .snooze, conversationId: scope)
                } else {
                    inFlightAction = nil
                    isErrorFeedback = true
                    feedbackMessage = macGatewayL("缺少有效提醒标识，无法推迟该提醒")
                    return
                }
            case .mute:
                if let signalId {
                    succeeded = await store.sendFeedback(signalId: signalId, action: .muteTopic, conversationId: scope)
                } else {
                    inFlightAction = nil
                    isErrorFeedback = true
                    feedbackMessage = macGatewayL("缺少有效提醒标识，无法静音此类提醒")
                    return
                }
            }

            inFlightAction = nil
            if action == .act && needsRepliedFeedback {
                isErrorFeedback = true
                feedbackMessage = macGatewayL("已交由 Amber 处理，反馈记录失败。") + " " + (replyFeedbackError ?? "")
            } else if succeeded {
                completedAction = action
                isErrorFeedback = false
                feedbackMessage = action.successMessage
                if let signalId {
                    if action == .mute {
                        _ = AgentNotesStore.shared.archiveCloudCard(signalId)
                        _ = MacGatewayStore.shared.slot(for: .cloud).removeArchivedProactiveEvent(signalId: signalId)
                    } else {
                        _ = AgentNotesStore.shared.markCloudCardRead(signalId)
                    }
                }
                onActionCompleted?(action)
            } else {
                isErrorFeedback = true
                feedbackMessage = store.lastError ?? macGatewayL("操作未能完成，请稍后重试")
            }
        }
    }
}

// MARK: - Reusable Proactive Signal Detail Sheet

struct CloudProactiveSignalDetailSheet: View {
    let signalId: String
    @ObservedObject var store: CloudProactiveStore

    private enum LoadState: Equatable {
        case loading
        case loaded(MacGatewayCloudDialogueEvent)
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var loadState: LoadState = .loading
    @State private var reloadNonce = 0

    init(signalId: String, store: CloudProactiveStore = .shared) {
        self.signalId = signalId
        self._store = ObservedObject(wrappedValue: store)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmberTheme.background.ignoresSafeArea()
                content
            }
            .navigationTitle(Text(verbatim: macGatewayL("主动提醒详情")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(macGatewayL("关闭")) {
                        dismiss()
                    }
                }
            }
        }
        .tint(AmberTheme.accent)
        .task(id: "\(signalId):\(reloadNonce)") {
            await fetchSignal()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text(verbatim: macGatewayL("正在加载主动提醒…"))
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)

        case .loaded(let event):
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    CloudProactiveCardView(event: event, store: store)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .scrollIndicators(.hidden)

        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(MacDelegationSemanticInk.warning)

                Text(verbatim: macGatewayL("无法加载提醒详情"))
                    .font(.headline)
                    .foregroundStyle(AmberTheme.foreground)

                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    MacGatewayCapsuleButton(title: macGatewayL("重试")) {
                        reloadNonce += 1
                    }
                    Button(macGatewayL("关闭")) {
                        dismiss()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(28)
        }
    }

    private func fetchSignal() async {
        loadState = .loading
        if let event = await store.loadSignal(signalId) {
            guard !Task.isCancelled else { return }
            loadState = .loaded(event)
        } else {
            guard !Task.isCancelled else { return }
            let reason = store.lastError?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (reason?.isEmpty == false)
                ? reason!
                : macGatewayL("未找到该主动提醒，可能已过期或已被清理。")
            loadState = .failed(message)
        }
    }
}

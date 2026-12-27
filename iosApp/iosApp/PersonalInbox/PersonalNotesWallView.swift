import SwiftUI
import UIKit

@MainActor
private final class PersonalNotesWallActionBox {
    var onContinueInChat: ((NotesWallEntry) -> Void)? = nil
    var onOpenProactiveSettings: (() -> Void)? = nil
    var onDismissPanel: (() -> Void)? = nil
    var onHeaderDragChanged: ((DragGesture.Value) -> Void)? = nil
    var onHeaderDragEnded: ((DragGesture.Value) -> Void)? = nil

    func update(from panel: PersonalNotesWallPanel) {
        onContinueInChat = panel.onContinueInChat
        onOpenProactiveSettings = panel.onOpenProactiveSettings
        onDismissPanel = panel.onDismissPanel
        onHeaderDragChanged = panel.onHeaderDragChanged
        onHeaderDragEnded = panel.onHeaderDragEnded
    }
}

/// Tab 3 ("动态") warm-paper Markdown sticky-note wall:
/// - Zero settings switches, configuration forms, or raw run logs on the main surface.
/// - Top bar gear button jumps straight to "设置 → 主动任务与定时".
/// - Promotes top pinned/unread note to a full-width editorial postcard; remaining notes flow
///   in a 2-column staggered warm-paper grid.
/// - Card previews render styled inline Markdown with zero raw `**` / `###` leakage; tapping opens
///   a detail sheet powered by `MarkdownView` with "接着聊", "置顶", and "知道了".
struct PersonalNotesWallPanel: View, Equatable {
    var notesStore: AgentNotesStore = .shared
    var gateway: MacGatewayStore = .shared
    var agentSoulStore: AgentSoulStore = .shared
    var specialistBotStore: SpecialistBotStore = .shared
    var isEmbeddedInModalSheet: Bool = false
    var onContinueInChat: ((NotesWallEntry) -> Void)? = nil
    var onOpenProactiveSettings: (() -> Void)? = nil
    var onDismissPanel: (() -> Void)? = nil
    var onHeaderDragChanged: ((DragGesture.Value) -> Void)? = nil
    var onHeaderDragEnded: ((DragGesture.Value) -> Void)? = nil

    @State private var actionBox = PersonalNotesWallActionBox()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.notesStore === rhs.notesStore
            && lhs.gateway === rhs.gateway
            && lhs.agentSoulStore === rhs.agentSoulStore
            && lhs.specialistBotStore === rhs.specialistBotStore
            && lhs.isEmbeddedInModalSheet == rhs.isEmbeddedInModalSheet
    }

    var body: some View {
        let _ = actionBox.update(from: self)
        PersonalNotesWallContent(
            notesStore: notesStore,
            gateway: gateway,
            agentSoulStore: agentSoulStore,
            specialistBotStore: specialistBotStore,
            isEmbeddedInModalSheet: isEmbeddedInModalSheet,
            actions: actionBox
        )
    }
}

private struct PersonalNotesWallContent: View {
    let notesStore: AgentNotesStore
    let gateway: MacGatewayStore
    let agentSoulStore: AgentSoulStore
    let specialistBotStore: SpecialistBotStore
    let isEmbeddedInModalSheet: Bool
    let actions: PersonalNotesWallActionBox

    static let heartbeatTipDismissedAtKey = "amber.wall.heartbeatTipDismissedAt"

    @ObservedObject private var proactiveStore: CloudProactiveStore = .shared
    @State private var selectedNoteId: String? = nil
    @State private var heartbeatTipDismissedAt: Double = UserDefaults.standard.double(forKey: "amber.wall.heartbeatTipDismissedAt")
    @State private var selectedHeartbeatMinutes: Int = CloudProactiveCenterPresentation.defaultRecommendedHeartbeatIntervalMinutes
    @State private var isEnablingHeartbeat = false
    @State private var heartbeatEnableError: String? = nil

    private var projection: NotesWallProjection {
        _ = notesStore.revision
        return AgentNotesWallBuilder.liveProjection(
            notesStore: notesStore,
            gateway: gateway,
            agentSoulStore: agentSoulStore,
            specialistBotStore: specialistBotStore
        )
    }

    var body: some View {
        let _ = ChatRenderProbe.record("panel-notes-wall-body")
        let current = projection
        let nowMs = Int64((Date().timeIntervalSince1970 * 1_000).rounded())

        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(
                        minimumDistance: 8,
                        coordinateSpace: ChatSheetDismissSmoothnessPolicy.inlinePanelDragCoordinateSpace
                    )
                    .onChanged { actions.onHeaderDragChanged?($0) }
                    .onEnded { actions.onHeaderDragEnded?($0) }
                )

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    if CloudProactiveCenterPresentation.shouldShowHeartbeatTip(
                        connected: gateway.slot(for: .cloud).connection != nil,
                        intervalMinutes: proactiveStore.summary?.restraint.heartbeatIntervalMinutes,
                        dismissedAt: heartbeatTipDismissedAt > 0 ? heartbeatTipDismissedAt : nil
                    ) {
                        heartbeatDiscoveryTipBanner
                    }

                    if current.isEmpty {
                        emptyState
                    } else {
                        if let focus = current.focusNote {
                            FocusPostcardNoteCard(
                                entry: focus,
                                nowMs: nowMs,
                                onTap: { openDetail(focus) },
                                onContinueInChat: { continueFromWall(focus) }
                            )
                        }

                        if !current.gridNotes.isEmpty {
                            staggeredTwoColumnGrid(current.gridNotes, nowMs: nowMs)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 2)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .amberInlinePanelScrollDismiss()
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("chat.duet.notesWallPanel")
        .task {
            let cloudSlot = gateway.slot(for: .cloud)
            guard cloudSlot.connection != nil else { return }
            if proactiveStore.summary == nil {
                await proactiveStore.refreshSummary()
            }
            if gateway === MacGatewayStore.shared { await proactiveStore.refreshStorylines() }
            await cloudSlot.pollCloudDialogueCatchUp()
        }
        .sheet(isPresented: Binding(
            get: { current.findById(selectedNoteId) != nil },
            set: { if !$0 { selectedNoteId = nil } }
        )) {
            if let entry = current.findById(selectedNoteId) {
                PersonalNoteDetailSheet(
                    entry: entry,
                    nowMs: nowMs,
                    onContinueInChat: {
                        continueFromWall(entry)
                    },
                    onTogglePin: {
                        togglePin(entry)
                    },
                    onArchive: {
                        selectedNoteId = nil
                        archive(entry)
                    }
                )
                .amberFloatingSheet(detents: [.medium, .large])
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            if !isEmbeddedInModalSheet {
                HStack {
                    Spacer()
                    Capsule()
                        .fill(AmberTheme.border)
                        .frame(width: 36, height: 4)
                    Spacer()
                }
                .padding(.top, 10)
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(IOSAppLocalization.string("动态", defaultValue: "动态"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground)
                    Text(IOSAppLocalization.string("主动留言与发现", defaultValue: "主动留言与发现"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(AmberTheme.muted)
                }

                Spacer(minLength: 8)

                if let onOpenProactiveSettings = actions.onOpenProactiveSettings {
                    Button(action: onOpenProactiveSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(AmberTheme.muted)
                            .frame(width: 30, height: 30)
                            .background(AmberTheme.surface, in: Circle())
                            .overlay {
                                Circle().stroke(AmberTheme.borderSoft, lineWidth: 0.6)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(IOSAppLocalization.string("主动任务与定时设置", defaultValue: "主动任务与定时设置"))
                    .accessibilityIdentifier("chat.duet.notes.openProactiveSettings")
                }

                if let onDismissPanel = actions.onDismissPanel {
                    Button(action: onDismissPanel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted)
                            .frame(width: 30, height: 30)
                            .background(AmberTheme.surface, in: Circle())
                            .overlay {
                                Circle().stroke(AmberTheme.borderSoft, lineWidth: 0.6)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(IOSAppLocalization.string("关闭动态面板", defaultValue: "关闭动态面板"))
                    .accessibilityIdentifier("chat.duet.notes.closeButton")
                }
            }
        }
    }

    // MARK: - Staggered 2-Column Sticky Wall

    private func staggeredTwoColumnGrid(_ notes: [NotesWallEntry], nowMs: Int64) -> some View {
        let columns = splitIntoBalancedColumns(notes)
        return HStack(alignment: .top, spacing: 10) {
            LazyVStack(spacing: 10) {
                ForEach(columns.left) { note in
                    StickyGridNoteCard(
                        entry: note,
                        nowMs: nowMs,
                        onTap: { openDetail(note) }
                    )
                }
            }
            .frame(maxWidth: .infinity)

            LazyVStack(spacing: 10) {
                ForEach(columns.right) { note in
                    StickyGridNoteCard(
                        entry: note,
                        nowMs: nowMs,
                        onTap: { openDetail(note) }
                    )
                }
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("personal-notes-wall-grid")
    }

    private func splitIntoBalancedColumns(_ notes: [NotesWallEntry]) -> (left: [NotesWallEntry], right: [NotesWallEntry]) {
        var left: [NotesWallEntry] = []
        var right: [NotesWallEntry] = []
        var leftWeight = 0
        var rightWeight = 0
        for note in notes {
            let estimatedWeight = 60 + min(note.title.count, 36) + min(note.body.count, 140)
            if leftWeight <= rightWeight {
                left.append(note)
                leftWeight += estimatedWeight
            } else {
                right.append(note)
                rightWeight += estimatedWeight
            }
        }
        return (left, right)
    }

    // MARK: - Empty State (Strictly no Sparkles)

    private var emptyState: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(AmberTheme.accent.opacity(0.12))
                    .frame(width: 46, height: 46)
                Image(systemName: "note.text")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(AmberTheme.accent)
            }

            Text(IOSAppLocalization.string("动态墙还空着", defaultValue: "动态墙还空着"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AmberTheme.foreground)
                .multilineTextAlignment(.center)

            Text(IOSAppLocalization.string(
                "Amber 和专职 Bot 在定时巡检、后台研究或发现值得留意的事后，会把便签贴在这里。",
                defaultValue: "Amber 和专职 Bot 在定时巡检、后台研究或发现值得留意的事后，会把便签贴在这里。"
            ))
            .font(.system(size: 13))
            .foregroundStyle(AmberTheme.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            if let onOpenProactiveSettings = actions.onOpenProactiveSettings {
                Button(action: onOpenProactiveSettings) {
                    Text(IOSAppLocalization.string("配置主动任务与定时", defaultValue: "配置主动任务与定时"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(AmberTheme.accent.opacity(0.24), lineWidth: 0.6)
                        }
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .accessibilityIdentifier("notes-empty-open-settings")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.vertical, 44)
        .accessibilityIdentifier("personal-notes-empty")
    }

    // MARK: - Heartbeat Discovery Tip

    private var heartbeatDiscoveryTipBanner: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            Text(IOSAppLocalization.string("要不要我在后台帮你盯着？", defaultValue: "要不要我在后台帮你盯着？"))
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(AmberTheme.foreground)

            Text(verbatim: CloudProactiveCenterPresentation.heartbeatTipBodyText(intervalMinutes: selectedHeartbeatMinutes))
                .font(.system(size: 12.5))
                .foregroundStyle(AmberTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(CloudProactiveCenterPresentation.heartbeatTipIntervalChoices, id: \.minutes) { choice in
                        let selected = selectedHeartbeatMinutes == choice.minutes
                        Button {
                            selectedHeartbeatMinutes = choice.minutes
                        } label: {
                            Text(verbatim: choice.label)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .foregroundStyle(selected ? .white : AmberTheme.foreground2)
                                .background(
                                    selected ? AmberTheme.accent : AmberTheme.surface2,
                                    in: Capsule(style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(isEnablingHeartbeat)
                        .accessibilityIdentifier("notes.heartbeatTip.interval.\(choice.minutes)")
                    }
                }
            }

            if let error = heartbeatEnableError, !error.isEmpty {
                Text(verbatim: error)
                    .font(.caption2)
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button {
                    enableHeartbeatFromTip()
                } label: {
                    HStack(spacing: 6) {
                        if isEnablingHeartbeat {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        }
                        Text(IOSAppLocalization.string("开启", defaultValue: "开启"))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(AmberTheme.accent, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isEnablingHeartbeat)
                .accessibilityIdentifier("notes.heartbeatTip.enable")

                Button {
                    dismissHeartbeatTip()
                } label: {
                    Text(IOSAppLocalization.string("先不用", defaultValue: "先不用"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(AmberTheme.foreground2)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AmberTheme.surface2, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isEnablingHeartbeat)
                .accessibilityIdentifier("notes.heartbeatTip.dismiss")
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface, in: shape)
        .overlay {
            shape.stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        }
        .accessibilityIdentifier("notes.heartbeatTip.banner")
    }

    private func enableHeartbeatFromTip() {
        guard !isEnablingHeartbeat else { return }
        isEnablingHeartbeat = true
        heartbeatEnableError = nil
        Task { @MainActor in
            defer { isEnablingHeartbeat = false }
            await proactiveStore.updateRestraint(CloudProactiveRestraintPatch(heartbeatIntervalMinutes: selectedHeartbeatMinutes))
            if let error = proactiveStore.lastError, !error.isEmpty {
                heartbeatEnableError = error
            } else if (proactiveStore.summary?.restraint.heartbeatIntervalMinutes ?? 0) == 0 {
                heartbeatEnableError = IOSAppLocalization.string("开启未生效，请稍后重试", defaultValue: "开启未生效，请稍后重试")
            }
        }
    }

    private func dismissHeartbeatTip() {
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(now, forKey: Self.heartbeatTipDismissedAtKey)
        withAnimation(.snappy(duration: 0.2)) {
            heartbeatTipDismissedAt = now
        }
    }

    // MARK: - Actions

    private func openDetail(_ entry: NotesWallEntry) {
        markEntryReadIfNeeded(entry)
        selectedNoteId = entry.id
    }

    private func continueFromWall(_ entry: NotesWallEntry) {
        markEntryReadIfNeeded(entry)
        selectedNoteId = nil
        actions.onContinueInChat?(entry)
    }

    private func markEntryReadIfNeeded(_ entry: NotesWallEntry) {
        guard !entry.read else { return }
        if entry.isCloudCard {
            _ = notesStore.markCloudCardRead(entry.rawId)
            sendCloudFeedback(.opened, for: entry)
        } else {
            _ = notesStore.markRead(entry.rawId)
        }
    }

    private func togglePin(_ entry: NotesWallEntry) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy(duration: 0.2)) {
            if entry.isCloudCard {
                _ = notesStore.toggleCloudCardPinned(entry.rawId)
            } else {
                _ = notesStore.togglePinned(entry.rawId)
            }
        }
    }

    private func archive(_ entry: NotesWallEntry) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy(duration: 0.2)) {
            if entry.isCloudCard {
                if notesStore.archiveCloudCard(entry.rawId) {
                    _ = gateway.slot(for: .cloud).removeArchivedProactiveEvent(signalId: entry.rawId)
                    sendCloudFeedback(.dismiss, for: entry)
                }
            } else {
                _ = notesStore.archive(entry.rawId)
            }
        }
    }

    private func sendCloudFeedback(_ action: CloudProactiveFeedbackAction, for entry: NotesWallEntry) {
        let cloudSlot = gateway.slot(for: .cloud)
        guard let client = cloudSlot.client, let event = entry.cloudEvent else { return }
        Task {
            _ = try? await client.sendProactiveFeedback(
                signalId: entry.rawId,
                action: action,
                conversationId: event.requiresConversationScope ? event.conversationId : nil
            )
        }
    }
}

// MARK: - Focus Postcard Note (Full-Width Top Spotlight)

private struct FocusPostcardNoteCard: View {
    let entry: NotesWallEntry
    let nowMs: Int64
    let onTap: () -> Void
    let onContinueInChat: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var cardFill: Color {
        if colorScheme == .dark {
            return Color(red: 0.16, green: 0.15, blue: 0.13)
        }
        return Color(red: 0.985, green: 0.961, blue: 0.922)
    }

    private var borderColor: Color {
        AmberTheme.accent.opacity(colorScheme == .dark ? 0.34 : 0.24)
    }

    var body: some View {
        let relativeTime = PersonalTasksInboxBuilder.formatRelativeTaskTime(
            timestampMs: entry.createdAtMs,
            nowMs: nowMs
        )
        let metadata = [entry.sourceBadgeLabel, relativeTime.nilIfBlank].compactMap { $0 }.joined(separator: " · ")
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let preview = AgentNoteMarkdownFormatter.cachedCardPreview(
            from: entry.body,
            bodyFontSize: 13,
            boldColor: AmberTheme.foreground,
            codeBackground: AmberTheme.foreground.opacity(colorScheme == .dark ? 0.14 : 0.08),
            isDark: colorScheme == .dark
        )
        let strippedBody = preview.plain
        let previewBody = preview.attributed

        VStack(alignment: .leading, spacing: 10) {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        NoteAuthorAvatarView(
                            isMainPersona: entry.isMainPersona,
                            botId: entry.authorBotId,
                            emoji: entry.authorAvatarEmoji,
                            size: 34
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.authorName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            if !metadata.isEmpty {
                                Text(verbatim: metadata)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(AmberTheme.muted2)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 6)

                        if entry.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AmberTheme.accent)
                                .accessibilityLabel("已置顶")
                        }
                        if !entry.read {
                            Circle()
                                .fill(AmberTheme.accent)
                                .frame(width: 8, height: 8)
                                .accessibilityIdentifier("notes-unread-dot-\(entry.id)")
                        }
                    }

                    if !entry.title.isEmpty {
                        Text(entry.title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    if !strippedBody.isEmpty && strippedBody != entry.title {
                        Text(previewBody)
                            .font(.system(size: 13))
                            .foregroundStyle(AmberTheme.foreground2)
                            .lineSpacing(3)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack {
                Spacer()
                Button(action: onContinueInChat) {
                    HStack(spacing: 5) {
                        Image(systemName: "bubble.left.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(IOSAppLocalization.string("接着聊", defaultValue: "接着聊"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(AmberTheme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("notes-focus-continue-chat")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: shape)
        .overlay {
            shape.stroke(borderColor, lineWidth: 0.75)
        }
        .accessibilityIdentifier("notes-focus-card")
    }
}

// MARK: - Staggered Sticky Grid Note Card

private struct StickyGridNoteCard: View {
    let entry: NotesWallEntry
    let nowMs: Int64
    let onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var paperFill: Color {
        let bucket = abs(entry.id.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }) % 4
        if colorScheme == .dark {
            switch bucket {
            case 0: return AmberTheme.surface
            case 1: return Color(red: 0.145, green: 0.140, blue: 0.132)
            case 2: return Color(red: 0.155, green: 0.138, blue: 0.125)
            default: return Color(red: 0.132, green: 0.148, blue: 0.138)
            }
        } else {
            switch bucket {
            case 0: return Color(red: 0.996, green: 0.980, blue: 0.945)
            case 1: return Color(red: 0.969, green: 0.949, blue: 0.910)
            case 2: return Color(red: 0.984, green: 0.945, blue: 0.918)
            default: return Color(red: 0.949, green: 0.957, blue: 0.925)
            }
        }
    }

    private var borderColor: Color {
        if entry.pinned || !entry.read {
            return AmberTheme.accent.opacity(colorScheme == .dark ? 0.30 : 0.22)
        }
        return AmberTheme.border
    }

    var body: some View {
        let relativeTime = PersonalTasksInboxBuilder.formatRelativeTaskTime(
            timestampMs: entry.createdAtMs,
            nowMs: nowMs
        )
        let metadata = [entry.sourceBadgeLabel, relativeTime.nilIfBlank].compactMap { $0 }.joined(separator: " · ")
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let preview = AgentNoteMarkdownFormatter.cachedCardPreview(
            from: entry.body,
            bodyFontSize: 12.5,
            boldColor: AmberTheme.foreground,
            codeBackground: AmberTheme.foreground.opacity(colorScheme == .dark ? 0.14 : 0.08),
            isDark: colorScheme == .dark
        )
        let strippedBody = preview.plain
        let previewBody = preview.attributed

        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 6) {
                    NoteAuthorAvatarView(
                        isMainPersona: entry.isMainPersona,
                        botId: entry.authorBotId,
                        emoji: entry.authorAvatarEmoji,
                        size: 22
                    )
                    Text(entry.authorName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                    }
                    if !entry.read {
                        Circle()
                            .fill(AmberTheme.accent)
                            .frame(width: 6, height: 6)
                    }
                }

                if !entry.title.isEmpty {
                    Text(entry.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                if !strippedBody.isEmpty && strippedBody != entry.title {
                    Text(previewBody)
                        .font(.system(size: 12.5))
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineSpacing(2.5)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                }

                if !metadata.isEmpty {
                    Text(verbatim: metadata)
                        .font(.system(size: 10.5))
                        .foregroundStyle(AmberTheme.muted2)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(paperFill, in: shape)
            .overlay {
                shape.stroke(borderColor, lineWidth: 0.55)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("notes-grid-card-\(entry.id)")
    }
}

// MARK: - Note Detail Sheet (Full MarkdownView + Actions)

private struct PersonalNoteDetailSheet: View {
    let entry: NotesWallEntry
    let nowMs: Int64
    let onContinueInChat: () -> Void
    let onTogglePin: () -> Void
    let onArchive: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let relativeTime = PersonalTasksInboxBuilder.formatRelativeTaskTime(
            timestampMs: entry.createdAtMs,
            nowMs: nowMs
        )
        let metadata = [entry.sourceBadgeLabel, relativeTime.nilIfBlank].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                NoteAuthorAvatarView(
                    isMainPersona: entry.isMainPersona,
                    botId: entry.authorBotId,
                    emoji: entry.authorAvatarEmoji,
                    size: 38
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.authorName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                    if !metadata.isEmpty {
                        Text(verbatim: metadata)
                            .font(.system(size: 12))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if entry.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AmberTheme.accent)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 28, height: 28)
                        .background(AmberTheme.surface, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭便签详情")
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    if !entry.title.isEmpty {
                        Text(entry.title)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(AmberTheme.foreground)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !entry.body.isEmpty {
                        AmberMarkdownView(markdown: entry.body, style: .standard)
                            .foregroundStyle(AmberTheme.foreground2)
                            .accessibilityIdentifier("note-detail-markdown-body")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                Button(action: onContinueInChat) {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text(IOSAppLocalization.string("接着聊", defaultValue: "接着聊"))
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(AmberTheme.accent, in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("note-detail-continue-chat")

                Button(action: onTogglePin) {
                    Text(
                        entry.pinned
                            ? IOSAppLocalization.string("取消置顶", defaultValue: "取消置顶")
                            : IOSAppLocalization.string("置顶", defaultValue: "置顶")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(entry.pinned ? AmberTheme.accent : AmberTheme.foreground2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(AmberTheme.surface, in: Capsule(style: .continuous))
                    .overlay {
                        Capsule(style: .continuous)
                            .stroke(AmberTheme.border, lineWidth: 0.6)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("note-detail-toggle-pin")

                Button(action: onArchive) {
                    Text(IOSAppLocalization.string("知道了", defaultValue: "知道了"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(AmberTheme.surface, in: Capsule(style: .continuous))
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(AmberTheme.border, lineWidth: 0.6)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("note-detail-archive")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .background(AmberTheme.background.ignoresSafeArea())
        .accessibilityIdentifier("note-detail-sheet")
    }
}

// MARK: - Author Avatar

private struct NoteAuthorAvatarView: View {
    let isMainPersona: Bool
    let botId: String?
    let emoji: String?
    let size: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if isMainPersona {
            AmberAgentPersonaMedallionView(mood: .idle, diameter: size, reduceMotionOverride: true)
        } else {
            ZStack {
                Circle()
                    .fill(AmberTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.13))
                    .frame(width: size, height: size)
                let store = SpecialistBotStore.shared
                SpecialistBotAvatarView(url: store.avatarURL(store.findById(botId)?.avatarFileName),
                                        emoji: emoji ?? SpecialistBotStore.defaultAvatarEmoji, diameter: size)
            }
        }
    }
}

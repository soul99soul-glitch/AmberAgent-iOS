import SwiftUI
@preconcurrency import Shared

// MARK: - Execution Conclusion Card Metadata & Model

enum ChatExecutionCardStatus: String, Codable, Equatable, Sendable {
    case triggered
    case completed
    case failed
    case interrupted

    var badgeTitle: String {
        switch self {
        case .triggered: "已触发"
        case .completed: "已完成"
        case .failed: "执行失败"
        case .interrupted: "执行中断"
        }
    }

    var systemImage: String {
        switch self {
        case .triggered: "bell.badge.fill"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .interrupted: "pause.circle.fill"
        }
    }
}

struct ChatExecutionCardPayload: Codable, Equatable, Sendable {
    let taskId: String
    let executionConversationId: String
    let runId: String
    let status: String
    var title: String? = nil
    var pixelHelperName: String? = nil
    /// Older cards only identify the execution line, so export checks that line.
    var containsHealthData: Bool? = nil

    var resolvedStatus: ChatExecutionCardStatus {
        ChatExecutionCardStatus(rawValue: status.lowercased()) ?? .completed
    }

    var displayTitle: String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "定时任务结论" : trimmed
    }

    var resolvedPixelHelperName: String {
        if let trimmed = pixelHelperName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return trimmed
        }
        return ChatSubAgentPixelSpriteLibrary.spriteName(for: taskId)
    }
}

enum ChatExecutionCardMetadata {
    static let key = "amber.execution.card"

    static func makeMessage(
        id: KotlinUuid,
        payload: ChatExecutionCardPayload,
        conclusionText: String, snapshot: String? = nil
    ) -> UIMessage {
        let seed = UIMessage.companion.assistant(prompt: "")
        var metadata: [String: Kotlinx_serialization_jsonJsonElement] = [:]
        if let encoded = try? JSONEncoder().encode(payload),
           let jsonString = String(data: encoded, encoding: .utf8),
           let literalData = try? JSONEncoder().encode(jsonString),
           let literal = String(data: literalData, encoding: .utf8) {
            metadata[key] = Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: literal)
        }
        var part = IosToolOutputJsonBridge.shared.textPart(text: conclusionText, metadata: metadata)
        if let snapshot {
            part = IosToolOutputJsonBridge.shared.mergeTextMetadata(part: part, updates: [GenUINativeSurface.metadataKey: snapshot])
        }
        return UIMessage(
            id: id,
            role: seed.role,
            parts: [part],
            annotations: seed.annotations,
            createdAt: seed.createdAt,
            finishedAt: chatNowLocalDateTime(),
            modelId: seed.modelId,
            usage: seed.usage,
            translation: seed.translation
        )
    }

    static func decode(from message: UIMessage?, parts: [UIMessagePart]? = nil) -> ChatExecutionCardPayload? {
        guard let message, message.role == MessageRole.assistant else { return nil }
        let resolvedParts = parts ?? message.parts
        for part in resolvedParts {
            guard let textPart = part as? UIMessagePart.Text else { continue }
            // Fast guard: skip ordinary messages without `amber.execution.card` before
            // ever touching `metadataJson` (Kotlin `JsonObject.toString()` + Swift `JSONSerialization`).
            guard let metadata = textPart.metadata, metadata[key] != nil else { continue }
            #if DEBUG
            ChatRenderProbe.record("execution-card:decode")
            #endif
            if let encodedString = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: key) {
                if let cardData = encodedString.data(using: .utf8),
                   let payload = try? JSONDecoder().decode(ChatExecutionCardPayload.self, from: cardData) {
                    return payload
                }
                continue
            }
            #if DEBUG
            ChatRenderProbe.record("execution-card:json-fallback")
            #endif
            guard let rawJSON = IosToolOutputJsonBridge.shared.metadataJson(part: textPart),
                  let data = rawJSON.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cardValue = root[key] else {
                continue
            }
            if let dict = cardValue as? [String: Any],
               let cardData = try? JSONSerialization.data(withJSONObject: dict),
               let payload = try? JSONDecoder().decode(ChatExecutionCardPayload.self, from: cardData) {
                return payload
            }
            if let encodedString = cardValue as? String,
               let cardData = encodedString.data(using: .utf8),
               let payload = try? JSONDecoder().decode(ChatExecutionCardPayload.self, from: cardData) {
                return payload
            }
        }
        return nil
    }
}

// MARK: - Bot Relay Compact Card Model

struct ChatBotRelayCardModel: Equatable, Sendable {
    let senderId: String
    let senderName: String
    let hop: Int?
    let body: String

    var isCollapsible: Bool {
        body.count > 120 || body.contains("\n")
    }

    static func decode(from message: UIMessage?, parts: [UIMessagePart]? = nil) -> ChatBotRelayCardModel? {
        guard let message, message.role == MessageRole.user else { return nil }
        let resolvedParts = parts ?? message.parts
        for part in resolvedParts {
            guard let textPart = part as? UIMessagePart.Text else { continue }
            guard let senderId = IosToolOutputJsonBridge.shared.metadataString(
                part: textPart,
                key: BotCollaborationToolCatalog.relayFromIdMetadataKey
            )?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !senderId.isEmpty else {
                continue
            }
            let senderName = IosToolOutputJsonBridge.shared.metadataString(
                part: textPart,
                key: BotCollaborationToolCatalog.relayFromNameMetadataKey
            )?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? senderId
            let hop = IosToolOutputJsonBridge.shared.metadataString(
                part: textPart,
                key: BotCollaborationToolCatalog.relayHopMetadataKey
            ).flatMap(Int.init)
            let cleanedBody = cleanDisplayBody(textPart.text, senderName: senderName)
            return ChatBotRelayCardModel(
                senderId: senderId,
                senderName: senderName,
                hop: hop,
                body: cleanedBody
            )
        }
        return nil
    }

    private static func cleanDisplayBody(_ raw: String, senderName: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let headerPrefix = "来自「\(senderName)」的协作消息："
        if text.hasPrefix(headerPrefix) {
            text = String(text.dropFirst(headerPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let replyFooter = "（完成后请直接给出清晰简洁的结论，系统会自动转告「\(senderName)」。）"
        if text.hasSuffix(replyFooter) {
            text = String(text.dropLast(replyFooter.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}

// MARK: - Execution Line Read-Only Presentation Target

struct ExecutionLinePresentationTarget: Identifiable, Equatable {
    let executionConversationID: String
    let title: String

    var id: String { executionConversationID }
}

// MARK: - Conclusion Card View

struct ChatExecutionCardView: View {
    let card: ChatExecutionCardPayload
    let conclusionText: String
    var surface: GenUINativeSurface? = nil

    @Environment(IOSConversationStore.self) private var conversationStore: IOSConversationStore?
    @Environment(ChatViewModel.self) private var chatViewModel: ChatViewModel?
    @Environment(IOSWorkspaceStore.self) private var workspaceStore: IOSWorkspaceStore?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var presentedLine: ExecutionLinePresentationTarget?

    private var status: ChatExecutionCardStatus { card.resolvedStatus }

    private var statusForeground: Color {
        switch status {
        case .triggered: AmberTheme.accent
        case .completed: MacDelegationSemanticInk.success
        case .failed, .interrupted: MacDelegationSemanticInk.danger
        }
    }

    private var statusBackground: Color {
        statusForeground.opacity(colorScheme == .dark ? 0.20 : 0.11)
    }

    private var trimmedConclusion: String {
        conclusionText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

        VStack(alignment: .leading, spacing: 10) {
            headerLayout {
                HStack(alignment: .center, spacing: 8) {
                    ChatSubAgentPixelAvatar(
                        identity: card.resolvedPixelHelperName,
                        size: 22,
                        isRunning: false
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: card.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(verbatim: card.resolvedPixelHelperName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: status.badgeTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(statusForeground)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(statusBackground, in: Capsule(style: .continuous))
                    .fixedSize()
            }

            if let surface, chatViewModel?.sharedSettings.snapshot.agentRuntime.generativeUi.enabled != false {
                GenUINativeSurfaceView(surface: surface)
                    .environment(\.genUINativeActionsEnabled, false)
                    .id(surface.surfaceId)
            } else if !trimmedConclusion.isEmpty {
                AmberMarkdownView(markdown: trimmedConclusion, displaySetting: chatViewModel?.sharedSettings.displaySetting)
                    .foregroundStyle(AmberTheme.foreground2)
                    .textSelection(.enabled)
            }

            if !card.executionConversationId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Divider()
                    .overlay(AmberTheme.separator.opacity(0.65))

                Button {
                    presentedLine = ExecutionLinePresentationTarget(
                        executionConversationID: card.executionConversationId,
                        title: card.displayTitle
                    )
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.caption.weight(.medium))
                        Text("查看执行过程")
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                    .foregroundStyle(AmberTheme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看执行过程")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            AmberTheme.surface.opacity(colorScheme == .dark ? 0.92 : 0.98),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $presentedLine) { target in
            ExecutionLineTranscriptSheet(
                executionConversationID: target.executionConversationID,
                title: target.title,
                conversationStore: conversationStore,
                sharedSettings: chatViewModel?.sharedSettings ?? IOSSharedSettingsStore(),
                workspaceStore: workspaceStore ?? IOSWorkspaceStore.shared
            )
        }
    }
}

// MARK: - Bot Relay Compact Card View

struct ChatBotRelayCardView: View {
    let card: ChatBotRelayCardModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 7) {
                ZStack {
                    Circle()
                        .fill(AmberTheme.accentTint)
                        .frame(width: 24, height: 24)
                    if let bot = SpecialistBotStore.shared.findById(card.senderId) {
                        SpecialistBotAvatarView(url: SpecialistBotStore.shared.avatarURL(bot.avatarFileName),
                                                emoji: bot.avatarEmoji, diameter: 24)
                    } else {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                    }
                }
                .accessibilityHidden(true)

                Text(verbatim: "来自 \(card.senderName) 的消息")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if card.isCollapsible {
                    HStack(spacing: 3) {
                        Text(isExpanded ? "收起" : "展开")
                            .font(.caption2.weight(.medium))
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(AmberTheme.muted)
                }
            }

            if !card.body.isEmpty {
                Text(verbatim: card.body)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(isExpanded || !card.isCollapsible ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            AmberTheme.surface2.opacity(colorScheme == .dark ? 0.72 : 0.82),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.6)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            guard card.isCollapsible else { return }
            if reduceMotion {
                isExpanded.toggle()
            } else {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(card.isCollapsible ? (isExpanded ? "双击收起消息" : "双击展开完整消息") : "")
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Execution Line Read-Only Transcript Sheet

@MainActor
struct ExecutionLineTranscriptSheet: View {
    let executionConversationID: String
    let title: String
    let conversationStore: IOSConversationStore?
    let sharedSettings: IOSSharedSettingsStore
    let workspaceStore: IOSWorkspaceStore

    @Environment(\.dismiss) private var dismiss
    @State private var messages: [UIMessage] = []
    @State private var signal = ChatMessageUpdateSignal()
    @State private var timelineUpdates = ChatTimelineUpdates()
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var retryRevision = 0
    @State private var viewport = ChatViewportState()
    @State private var bottomTrigger = 0

    var body: some View {
        NavigationStack {
            ZStack {
                AmberTheme.background.ignoresSafeArea()
                if let loadError, messages.isEmpty {
                    ContentUnavailableView {
                        Label("无法读取执行过程", systemImage: "doc.text")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("重试") { retryRevision &+= 1 }
                            .disabled(isLoading)
                    }
                } else if isLoading && messages.isEmpty {
                    ProgressView("正在读取执行过程…")
                } else if messages.isEmpty {
                    ContentUnavailableView {
                        Label("暂无执行记录", systemImage: "clock")
                    } description: {
                        Text("这项任务尚未产生执行过程记录。")
                    }
                } else {
                    NativeChatTimelineView(
                        signal: signal,
                        timelineUpdates: timelineUpdates,
                        configurationIssue: nil,
                        isGenerationActive: false,
                        isLoading: false,
                        isRecognizingImages: false,
                        contextCompactState: .idle,
                        followGeneration: !viewport.followPaused,
                        displaySetting: sharedSettings.displaySetting,
                        generativeUiSetting: sharedSettings.agentRuntime.generativeUi,
                        reasoningLevelLabel: nil,
                        workspaceStore: workspaceStore,
                        scrollToBottomTrigger: bottomTrigger,
                        scrollToBottomSource: .button,
                        messageAnchor: nil,
                        currentConversationID: executionConversationID,
                        messagesProvider: { messages },
                        variantInfoProvider: { _ in nil },
                        onAction: { _ in },
                        onViewportStateChange: { viewport = $0 },
                        onDismissKeyboard: {}
                    )
                    .environment(\.chatMessageEditingAllowed, false)
                    .overlay(alignment: .bottomTrailing) {
                        if viewport.showScrollToBottom {
                            Button { bottomTrigger &+= 1 } label: {
                                Image(systemName: "arrow.down")
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("查看最新记录")
                            .padding(16)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: "\(executionConversationID)|\(retryRevision)") {
            await loadExecutionLine()
        }
    }

    private func loadExecutionLine() async {
        isLoading = true
        defer { isLoading = false }
        guard let conversationStore else {
            loadError = "会话存储尚未就绪。"
            return
        }
        guard let uuid = IOSOrchestrationLaunchPolicy.parseKotlinUuid(executionConversationID) else {
            loadError = "执行线标识无效。"
            return
        }
        do {
            guard let window = try await conversationStore.storage.loadHotWindow(
                id: uuid,
                minTail: 200,
                hardCap: 400
            ) else {
                loadError = "该执行过程记录已被删除或不存在。"
                return
            }
            guard !Task.isCancelled else { return }
            loadError = nil
            let loaded = (window.conversation.currentMessages as? [UIMessage] ?? [])
                .filter { $0.role != MessageRole.system }
            guard loaded != messages else { return }
            let initial = messages.isEmpty
            let nextSignal = ChatMessageUpdateSignal(
                revision: signal.revision + 1,
                reason: initial ? .initialLoad : .toolResultAppended
            )
            timelineUpdates.publish(nextSignal, messages: loaded)
            messages = loaded
            signal = nextSignal
        } catch {
            guard !Task.isCancelled else { return }
            loadError = "读取执行过程失败：\(error.localizedDescription)"
        }
    }
}

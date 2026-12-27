import Foundation
@preconcurrency import Shared

// MARK: - Bot Collaboration Tool Catalog

enum BotCollaborationToolCatalog {
    nonisolated static let createToolName = "bot_create"
    nonisolated static let listToolName = "bot_list"
    nonisolated static let sendMessageToolName = "bot_send_message"

    nonisolated static let toolNames: Set<String> = [
        createToolName,
        listToolName,
        sendMessageToolName,
    ]

    nonisolated static let maxRelayHops = 4
    nonisolated static let relayHopMetadataKey = "bot_relay_hop"
    nonisolated static let relayFromIdMetadataKey = "bot_relay_from_id"
    nonisolated static let relayFromNameMetadataKey = "bot_relay_from_name"
    nonisolated static let relayTargetBotIdMetadataKey = "bot_relay_target_id"

    nonisolated static var declarations: [Tool] {
        [
            makeTool(
                name: createToolName,
                description: "Create a new persistent on-device Specialist Bot with its own independent conversation and tailored role instructions (main persona session only). Optionally send an initial_message so the new bot starts working immediately in parallel.",
                schema: """
                {
                  "type": "object",
                  "properties": {
                    "name": {
                      "type": "string",
                      "description": "Clear short name for the specialist bot (e.g. 管钱助手, 英语陪练, 日程助理)."
                    },
                    "instructions": {
                      "type": "string",
                      "description": "Complete role instructions / system prompt written specifically for this bot: responsibilities, workflow, boundaries, and speaking tone."
                    },
                    "avatar_path": {
                      "type": "string",
                      "description": "Optional image file in /workspace. To replace later, set persona_bots.avatarPath via app_config, or clear with an empty string."
                    },
                    "avatar_emoji": {
                      "type": "string",
                      "description": "Optional single emoji avatar for the bot (e.g. 💰, 📅, 📚). Defaults to 🤖."
                    },
                    "tagline": {
                      "type": "string",
                      "description": "Optional concise one-line summary of what this bot handles."
                    },
                    "initial_message": {
                      "type": "string",
                      "description": "Optional initial task or handoff message sent asynchronously to start the new bot immediately."
                    }
                  },
                  "required": ["name", "instructions"],
                  "additionalProperties": false
                }
                """
            ),
            makeTool(
                name: listToolName,
                description: "List the main persona and all on-device Specialist Bots, including id, name, tagline, avatar_emoji, is_running, unread_count, and last_preview.",
                schema: """
                {
                  "type": "object",
                  "properties": {},
                  "additionalProperties": false
                }
                """
            ),
            makeTool(
                name: sendMessageToolName,
                description: "Send an asynchronous message or task to another Specialist Bot (by bot_id or name) or back to the main persona (target=\"main\"). Runs concurrently on the target's own conversation without blocking you. Guarded by max_hops=\(maxRelayHops) and forbids sending to yourself.",
                schema: """
                {
                  "type": "object",
                  "properties": {
                    "target": {
                      "type": "string",
                      "description": "Target bot_id, bot name, or 'main' to message the main persona."
                    },
                    "message": {
                      "type": "string",
                      "description": "Clear message, handoff instruction, or report to send to the target bot."
                    },
                    "reply_to_sender": {
                      "type": "boolean",
                      "description": "Optional. If true, automatically relay the target bot's reply back to your conversation when done (subject to max_hops=\(maxRelayHops)). Defaults to false."
                    }
                  },
                  "required": ["target", "message"],
                  "additionalProperties": false
                }
                """
            ),
        ]
    }

    nonisolated static let mainPersonaGuidancePrompt: String = """
    Specialist Bot collaboration:
    - You are the main persona. When the user wants a dedicated specialist bot (e.g. 管钱助手, 日程助手) or wants multiple independent assistants working in parallel, call `bot_create` and write a clear, actionable `instructions` prompt covering its exact duties, boundaries, and tone.
    - Use `bot_list` to inspect existing specialist bots and their running/unread state, and `bot_send_message` to delegate or coordinate asynchronously across bots (max_hops=\(maxRelayHops)).
    """

    /// Single source of truth shared across tool exposure, prompt guidance, and runtime gating.
    @MainActor
    static func canCreateBot(
        conversationId: String?,
        isOrchestratedChild: Bool = false,
        specialistBotStore: SpecialistBotStore = .shared
    ) -> Bool {
        guard !isOrchestratedChild else { return false }
        let normalized = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalized.isEmpty else { return true }
        return specialistBotStore.canSyncPrimary(normalized)
    }

    private nonisolated static func makeTool(name: String, description: String, schema: String) -> Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name,
            version: "1",
            description: description,
            inputsJson: schema,
            effectClass: "pure"
        )
        return Tool(
            name: base.name,
            description: base.description_,
            parameters: base.parameters,
            systemPrompt: base.systemPrompt,
            needsApproval: false,
            allowsAutoApproval: true,
            mandatoryApproval: false,
            execute: base.execute
        )
    }
}

// MARK: - Dispatch Contracts & Per-Target Concurrent Queue

struct BotMessageDispatchResult: Equatable, Sendable {
    let dispatched: Bool
    let status: String
    let error: String?

    init(dispatched: Bool, status: String, error: String? = nil) {
        self.dispatched = dispatched
        self.status = status
        self.error = error
    }
}

struct BotMessageTurnOutcome: Equatable, Sendable {
    let succeeded: Bool
    let replyText: String?

    init(succeeded: Bool, replyText: String? = nil) {
        self.succeeded = succeeded
        self.replyText = replyText
    }
}

@MainActor
protocol BotMessageDispatching: AnyObject {
    func isRunning(conversationId: String) -> Bool
    func dispatchAsync(
        targetConversationId: String,
        messageText: String,
        metadata: [String: String],
        onCompleted: @escaping @MainActor (BotMessageTurnOutcome) -> Void
    ) async -> BotMessageDispatchResult
}

/// Per-target FIFO queue that allows distinct bots to run concurrently while serializing turns
/// directed at the same conversation ID.
@MainActor
final class BotPerTargetDispatchQueue: BotMessageDispatching {
    typealias TurnRunner = @MainActor (
        _ targetConversationId: String,
        _ messageText: String,
        _ metadata: [String: String]
    ) async -> BotMessageTurnOutcome

    private struct QueuedTurn {
        let targetConversationId: String
        let messageText: String
        let metadata: [String: String]
        let onCompleted: @MainActor (BotMessageTurnOutcome) -> Void
    }

    private var activeTargets: Set<String> = []
    private var pendingByTarget: [String: [QueuedTurn]] = [:]
    private var activeTasksByTarget: [String: Task<Void, Never>] = [:]
    private let externalBusyCheck: (@MainActor (String) -> Bool)?
    private let turnRunner: TurnRunner

    init(
        externalBusyCheck: (@MainActor (String) -> Bool)? = nil,
        turnRunner: @escaping TurnRunner
    ) {
        self.externalBusyCheck = externalBusyCheck
        self.turnRunner = turnRunner
    }

    func isRunning(conversationId: String) -> Bool {
        let key = conversationId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        if activeTargets.contains(key) || !(pendingByTarget[key]?.isEmpty ?? true) {
            return true
        }
        return externalBusyCheck?(key) == true
    }

    func dispatchAsync(
        targetConversationId: String,
        messageText: String,
        metadata: [String: String],
        onCompleted: @escaping @MainActor (BotMessageTurnOutcome) -> Void
    ) async -> BotMessageDispatchResult {
        let key = targetConversationId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else {
            return BotMessageDispatchResult(dispatched: false, status: "error", error: "无效的目标会话 ID")
        }
        let turn = QueuedTurn(
            targetConversationId: key,
            messageText: messageText,
            metadata: metadata,
            onCompleted: onCompleted
        )
        let alreadyActive = activeTargets.contains(key)
        pendingByTarget[key, default: []].append(turn)
        if alreadyActive {
            return BotMessageDispatchResult(dispatched: true, status: "queued")
        }
        activeTargets.insert(key)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainQueue(for: key)
        }
        activeTasksByTarget[key] = task
        return BotMessageDispatchResult(dispatched: true, status: "dispatched")
    }

    private func drainQueue(for key: String) async {
        defer {
            activeTargets.remove(key)
            activeTasksByTarget.removeValue(forKey: key)
        }
        while !Task.isCancelled {
            guard var queue = pendingByTarget[key], !queue.isEmpty else {
                pendingByTarget.removeValue(forKey: key)
                return
            }
            let next = queue.removeFirst()
            if queue.isEmpty {
                pendingByTarget.removeValue(forKey: key)
            } else {
                pendingByTarget[key] = queue
            }
            let outcome = await turnRunner(next.targetConversationId, next.messageText, next.metadata)
            next.onCompleted(outcome)
        }
    }
}

// MARK: - Bot Collaboration Coordinator

@MainActor
final class BotCollaborationCoordinator {
    static let shared = BotCollaborationCoordinator()

    private let specialistBotStore: SpecialistBotStore
    private let workspace: IOSWorkspaceStore
    private let agentSoulStore: AgentSoulStore
    private var mainConversationIdProvider: @MainActor () -> String?
    private var dispatcher: (any BotMessageDispatching)?

    init(
        specialistBotStore: SpecialistBotStore = .shared,
        workspace: IOSWorkspaceStore = .shared,
        agentSoulStore: AgentSoulStore = .shared,
        mainConversationIdProvider: (@MainActor () -> String?)? = nil,
        dispatcher: (any BotMessageDispatching)? = nil
    ) {
        self.specialistBotStore = specialistBotStore
        self.workspace = workspace
        self.agentSoulStore = agentSoulStore
        self.mainConversationIdProvider = mainConversationIdProvider ?? { [weak specialistBotStore] in
            specialistBotStore?.mainConversationId
        }
        self.dispatcher = dispatcher
    }

    func attach(
        mainConversationIdProvider: @escaping @MainActor () -> String?,
        dispatcher: any BotMessageDispatching
    ) {
        self.mainConversationIdProvider = mainConversationIdProvider
        self.dispatcher = dispatcher
    }

    func isConversationRunning(_ conversationId: String) -> Bool {
        dispatcher?.isRunning(conversationId: conversationId) == true
    }

    /// Extracts the relay hop depth of the current turn from the latest user message metadata.
    /// Ordinary direct human messages have hop = 0.
    nonisolated static func extractRelayHop(from messages: [UIMessage]) -> Int {
        guard let lastUser = messages.last(where: { $0.role == MessageRole.user }) else {
            return 0
        }
        var maxHop = 0
        for part in lastUser.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataString(
                    part: textPart,
                    key: BotCollaborationToolCatalog.relayHopMetadataKey
                  ),
                  let hop = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                continue
            }
            if hop > maxHop {
                maxHop = hop
            }
        }
        return max(0, maxHop)
    }

    nonisolated static func isRelayMessage(_ message: UIMessage) -> Bool {
        message.parts.contains { part in
            guard let text = part as? UIMessagePart.Text else { return false }
            return IosToolOutputJsonBridge.shared.metadataString(
                part: text, key: BotCollaborationToolCatalog.relayFromIdMetadataKey
            ) != nil
        }
    }

    func execute(
        toolName: String,
        arguments: String,
        conversationId: String?,
        messages: [UIMessage] = [],
        isOrchestratedChild: Bool = false,
        canReadWorkspace: Bool = true
    ) async -> String {
        guard !isOrchestratedChild else {
            return Self.json([
                "ok": false,
                "error": "subagent_not_allowed",
                "message": "子代理上下文不支持调用专职 Bot 协作工具。",
            ])
        }
        let senderConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let currentHop = Self.extractRelayHop(from: messages)
        let creation = currentHop == 0 ? ChatRuntimeContextBuilder.miniAppTurnContext(in: messages, delegating: true) : nil
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]

        switch toolName {
        case BotCollaborationToolCatalog.createToolName:
            if !canReadWorkspace, let path = args["avatar_path"] as? String, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return Self.json(["ok": false, "status": "denied", "error": "工作区读取能力已停用"])
            }
            return await executeBotCreate(args: args, senderConversationId: senderConvId, currentHop: currentHop, creation: creation)
        case BotCollaborationToolCatalog.listToolName:
            return executeBotList()
        case BotCollaborationToolCatalog.sendMessageToolName:
            return await executeBotSendMessage(args: args, senderConversationId: senderConvId, currentHop: currentHop, creation: creation)
        default:
            return Self.json([
                "ok": false,
                "error": "unknown_tool",
                "message": "未知的 Bot 协作工具：\(toolName)",
            ])
        }
    }

    // MARK: - Tool Implementations

    private func mainPersonaDisplayName() -> String {
        let trimmed = agentSoulStore.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AgentSoulStore.defaultDisplayName : trimmed
    }

    private func resolvedMainConversationId(fallbackSenderId: String?) -> String? {
        if let provided = mainConversationIdProvider()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !provided.isEmpty,
           specialistBotStore.findByConversationId(provided) == nil {
            return provided
        }
        if let remembered = specialistBotStore.mainConversationId?.lowercased(),
           specialistBotStore.findByConversationId(remembered) == nil {
            return remembered
        }
        if let fallback = fallbackSenderId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !fallback.isEmpty,
           specialistBotStore.findByConversationId(fallback) == nil {
            return fallback
        }
        return nil
    }

    private func senderDescriptor(conversationId: String) -> (id: String, name: String) {
        if let specialist = specialistBotStore.findByConversationId(conversationId) {
            return (specialist.id, specialist.name)
        }
        return ("main", mainPersonaDisplayName())
    }

    private func buildRelayPayload(
        senderId: String,
        senderName: String,
        targetBotId: String?,
        message: String,
        hop: Int,
        replyToSender: Bool
    ) -> (text: String, metadata: [String: String]) {
        var body = "来自「\(senderName)」的协作消息：\n\(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        if replyToSender {
            body += "\n\n（完成后请直接给出清晰简洁的结论，系统会自动转告「\(senderName)」。）"
        }
        var metadata: [String: String] = [
            BotCollaborationToolCatalog.relayHopMetadataKey: String(hop),
            BotCollaborationToolCatalog.relayFromIdMetadataKey: senderId,
            BotCollaborationToolCatalog.relayFromNameMetadataKey: senderName,
        ]
        metadata[BotCollaborationToolCatalog.relayTargetBotIdMetadataKey] = targetBotId
        return (body, metadata)
    }

    private func dispatchBetweenBots(
        senderConversationId: String,
        targetConversationId: String,
        targetBot: SpecialistBot?,
        message: String,
        hop: Int,
        replyToSender: Bool,
        creation: ChatRuntimeContextBuilder.MiniAppTurnContext?
    ) async -> BotMessageDispatchResult {
        guard let dispatcher else {
            return BotMessageDispatchResult(dispatched: false, status: "error", error: "协作调度器尚未就绪")
        }
        let sender = senderDescriptor(conversationId: senderConversationId)
        let senderBot = specialistBotStore.findByConversationId(senderConversationId)
        var relay = buildRelayPayload(
            senderId: sender.id,
            senderName: sender.name,
            targetBotId: targetBot?.id,
            message: message,
            hop: hop,
            replyToSender: replyToSender
        )
        if let creation, let targetBot, senderBot == nil, hop == 1,
           (try? specialistBotStore.miniAppBotId(senderConversationId) == nil) == true,
           creation.requestedBot(in: specialistBotStore).map({ $0.id == targetBot.id }) ?? true,
           ChatRuntimeContextBuilder.revisionAppId(in: creation.requestText) == nil {
            relay.metadata["miniapp_request"] = creation.requestText
            relay.metadata["miniapp_source"] = creation.sourceId
        }
        return await dispatcher.dispatchAsync(
            targetConversationId: targetConversationId,
            messageText: relay.text,
            metadata: relay.metadata,
            onCompleted: { [weak self] outcome in
                guard let self else { return }
                let cleanReply = outcome.replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // Only relay this turn's successful, non-empty reply.
                guard outcome.succeeded, !cleanReply.isEmpty else { return }
                guard replyToSender,
                      hop < BotCollaborationToolCatalog.maxRelayHops,
                      !senderConversationId.isEmpty else {
                    return
                }
                if let senderBot, self.specialistBotStore.findById(senderBot.id) == nil {
                    return
                }
                let responderId = targetBot?.id ?? "main"
                let responderName = targetBot?.name ?? self.mainPersonaDisplayName()
                let backRelay = self.buildRelayPayload(
                    senderId: responderId,
                    senderName: responderName,
                    targetBotId: senderBot?.id,
                    message: cleanReply,
                    hop: hop + 1,
                    replyToSender: false
                )
                Task { @MainActor [weak self] in
                    guard let self, let dispatcher = self.dispatcher else { return }
                    _ = await dispatcher.dispatchAsync(
                        targetConversationId: senderConversationId,
                        messageText: backRelay.text,
                        metadata: backRelay.metadata,
                        onCompleted: { _ in }
                    )
                }
            }
        )
    }

    private func executeBotCreate(
        args: [String: Any],
        senderConversationId: String,
        currentHop: Int,
        creation: ChatRuntimeContextBuilder.MiniAppTurnContext?
    ) async -> String {
        guard !senderConversationId.isEmpty else {
            return Self.json([
                "ok": false,
                "error": "main_session_only",
                "message": "只有主化身会话可以创建新的专职 Bot。",
            ])
        }
        // Any non-bot main-persona conversation may create a Specialist Bot,
        // even if the user switched foreground tabs, resumed headless in the background,
        // or previously ran a phone automation in that session.
        // Only Specialist Bot conversations and subagents are denied.
        if specialistBotStore.findByConversationId(senderConversationId) != nil {
            return Self.json([
                "ok": false,
                "error": "main_session_only",
                "message": "只有主化身会话可以创建新的专职 Bot，专职 Bot 无法再创建下级 Bot。",
            ])
        }
        guard BotCollaborationToolCatalog.canCreateBot(
            conversationId: senderConversationId,
            isOrchestratedChild: false,
            specialistBotStore: specialistBotStore
        ) else {
            return Self.json([
                "ok": false,
                "error": "main_session_only",
                "message": "只有主化身会话可以创建新的专职 Bot。",
            ])
        }

        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = (args["instructions"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let avatarEmoji = ((args["avatar_emoji"] as? String) ?? (args["avatarEmoji"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tagline = (args["tagline"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let initialMessage = ((args["initial_message"] as? String) ?? (args["initialMessage"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !name.isEmpty, !instructions.isEmpty else {
            return Self.json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "创建专职 Bot 需要提供非空的 name 和 instructions。",
            ])
        }

        let created: SpecialistBot
        do {
            let avatar = try await SpecialistBotAvatarChange.workspaceImage(args["avatar_path"], workspace: workspace)
            created = try await specialistBotStore.create(
                name: name,
                instructions: instructions,
                avatarEmoji: avatarEmoji.isEmpty ? SpecialistBotStore.defaultAvatarEmoji : avatarEmoji,
                tagline: tagline,
                avatar: avatar
            )
        } catch let error as SpecialistBotStoreError {
            switch error {
            case .storageWriteFailed:
                return Self.json([
                    "ok": false,
                    "error": "storage_error",
                    "message": error.localizedDescription,
                ])
            default:
                return Self.json([
                    "ok": false,
                    "error": "create_rejected",
                    "message": error.localizedDescription,
                ])
            }
        } catch {
            return Self.json([
                "ok": false,
                "error": "storage_error",
                "message": "无法保存该专职 Bot，请检查设备存储后重试。",
            ])
        }

        var initialDispatch: BotMessageDispatchResult?
        if !initialMessage.isEmpty {
            let nextHop = currentHop + 1
            if nextHop <= BotCollaborationToolCatalog.maxRelayHops {
                initialDispatch = await dispatchBetweenBots(
                    senderConversationId: senderConversationId,
                    targetConversationId: created.conversationId,
                    targetBot: created,
                    message: initialMessage,
                    hop: nextHop,
                    replyToSender: false,
                    creation: creation
                )
            } else {
                initialDispatch = BotMessageDispatchResult(
                    dispatched: false,
                    status: "error",
                    error: "max_hops_exceeded"
                )
            }
        }

        var payload: [String: Any] = [
            "ok": true,
            "status": "created",
            "bot": [
                "id": created.id,
                "name": created.name,
                "avatar_emoji": created.avatarEmoji,
                "has_custom_avatar": created.avatarFileName != nil,
                "tagline": created.tagline,
                "conversation_id": created.conversationId,
                "created_at_ms": created.createdAtMs,
            ],
            "initial_message_dispatched": initialDispatch?.dispatched == true,
        ]
        if let err = initialDispatch?.error {
            payload["initial_message_error"] = err
        }
        return Self.json(payload)
    }

    private func executeBotList() -> String {
        let mainConvId = resolvedMainConversationId(fallbackSenderId: nil) ?? ""
        let mainRunning = !mainConvId.isEmpty && (dispatcher?.isRunning(conversationId: mainConvId) == true)
        let bots = specialistBotStore.list()
        let botRows: [[String: Any]] = bots.map { bot in
            [
                "id": bot.id,
                "name": bot.name,
                "tagline": bot.tagline,
                "avatar_emoji": bot.avatarEmoji,
                "has_custom_avatar": bot.avatarFileName != nil,
                "is_main": false,
                "is_running": dispatcher?.isRunning(conversationId: bot.conversationId) == true,
                "unread_count": bot.unreadCount,
                "last_preview": bot.lastMessagePreview,
                "conversation_id": bot.conversationId,
            ]
        }
        let payload: [String: Any] = [
            "ok": true,
            "status": "ok",
            "main": [
                "id": "main",
                "name": mainPersonaDisplayName(),
                "tagline": agentSoulStore.tagline,
                "avatar_emoji": "✨",
                "is_main": true,
                "is_running": mainRunning,
                "unread_count": 0,
                "last_preview": "",
                "conversation_id": mainConvId,
            ],
            "specialist_bots": botRows,
            "total_specialist_bots": bots.count,
        ]
        return Self.json(payload)
    }

    private func executeBotSendMessage(
        args: [String: Any],
        senderConversationId: String,
        currentHop: Int,
        creation: ChatRuntimeContextBuilder.MiniAppTurnContext?
    ) async -> String {
        let targetRaw = (args["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (args["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let replyToSender: Bool = {
            if let value = args["reply_to_sender"] as? Bool { return value }
            if let value = args["replyToSender"] as? Bool { return value }
            if let value = args["reply_to_sender"] as? String { return value.lowercased() == "true" }
            if let value = args["replyToSender"] as? String { return value.lowercased() == "true" }
            return false
        }()

        guard !targetRaw.isEmpty, !message.isEmpty else {
            return Self.json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "需要提供非空的 target 和 message。",
            ])
        }

        let nextHop = currentHop + 1
        guard nextHop <= BotCollaborationToolCatalog.maxRelayHops else {
            return Self.json([
                "ok": false,
                "error": "max_hops_exceeded",
                "current_hop": currentHop,
                "max_hops": BotCollaborationToolCatalog.maxRelayHops,
                "message": "已达到 Bot 协作最大传递跳数（\(BotCollaborationToolCatalog.maxRelayHops) 跳），为防止循环已拒绝本次转发。",
            ])
        }

        let mainName = mainPersonaDisplayName()
        let targetBot = specialistBotStore.findByIdOrName(targetRaw)
        let targetIsMain = targetBot == nil && (
            SpecialistBotStore.isReservedMainName(targetRaw)
                || targetRaw.caseInsensitiveCompare(mainName) == .orderedSame
        )
        guard targetIsMain || targetBot != nil else {
            let available = ["main"] + specialistBotStore.list().map(\.name)
            return Self.json([
                "ok": false,
                "error": "target_not_found",
                "target": targetRaw,
                "available_targets": available,
                "message": "未找到名为「\(targetRaw)」的专职 Bot，请先调用 bot_list 确认目标。",
            ])
        }

        let resolvedTargetConvId: String?
        if let targetBot {
            resolvedTargetConvId = targetBot.conversationId.lowercased()
        } else {
            resolvedTargetConvId = resolvedMainConversationId(fallbackSenderId: nil)
        }
        guard let targetConvId = resolvedTargetConvId, !targetConvId.isEmpty else {
            return Self.json([
                "ok": false,
                "error": "target_not_found",
                "target": targetRaw,
                "message": "主化身会话尚未就绪，暂时无法投递协作消息。",
            ])
        }

        if !senderConversationId.isEmpty,
           targetConvId.caseInsensitiveCompare(senderConversationId) == .orderedSame {
            return Self.json([
                "ok": false,
                "error": "self_send_forbidden",
                "message": "不能向当前自身会话发送协作消息。",
            ])
        }

        let canReply = replyToSender && nextHop < BotCollaborationToolCatalog.maxRelayHops
        let dispatchResult = await dispatchBetweenBots(
            senderConversationId: senderConversationId,
            targetConversationId: targetConvId,
            targetBot: targetBot,
            message: message,
            hop: nextHop,
            replyToSender: canReply,
            creation: creation
        )

        var payload: [String: Any] = [
            "ok": dispatchResult.dispatched,
            "status": dispatchResult.status,
            "target_id": targetBot?.id ?? "main",
            "target_name": targetBot?.name ?? mainName,
            "target_conversation_id": targetConvId,
            "hop": nextHop,
            "max_hops": BotCollaborationToolCatalog.maxRelayHops,
            "reply_to_sender": canReply && dispatchResult.dispatched,
        ]
        if let err = dispatchResult.error {
            payload["error"] = err
        }
        return Self.json(payload)
    }

    private static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let encoded = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return encoded
    }
}

import Foundation

enum DesktopBotCollaborationConstants {
    static let botCreateToolName = "bot_create"
    static let botListToolName = "bot_list"
    static let botSendMessageToolName = "bot_send_message"
    static let allToolNames: Set<String> = [
        botCreateToolName,
        botListToolName,
        botSendMessageToolName
    ]
    static let maxRelayHops = 2
}

struct DesktopBotRelayMetadata: Codable, Equatable, Sendable {
    var hop: Int
    var fromID: String
    var fromName: String
}

struct DesktopBotDispatchResult: Equatable, Sendable {
    let dispatched: Bool
    let status: String
    let error: String?

    init(dispatched: Bool, status: String, error: String? = nil) {
        self.dispatched = dispatched
        self.status = status
        self.error = error
    }
}

/// Execution seam for launching asynchronous cross-bot turns on independent conversations.
@MainActor protocol DesktopBotMessageDispatcher: AnyObject {
    func isRunning(conversationID: UUID) -> Bool

    func dispatchAsync(
        targetConversationID: UUID,
        text: String,
        relay: DesktopBotRelayMetadata,
        onCompleted: @escaping @MainActor (String?, UUID?) async -> Void
    ) async -> DesktopBotDispatchResult
}

/// Coordinates the 3 resident approval-free bot collaboration tools (`bot_create`, `bot_list`,
/// `bot_send_message`) with strict main-only creation, self-send prevention, `max_hops = 2`,
/// and subagent exclusion.
@MainActor final class DesktopBotCollaborationCoordinator {
    private let specialistBotStore: DesktopSpecialistBotStore
    private let agentSoul: DesktopAgentSoulStore
    private let mainConversationIDProvider: @MainActor () -> UUID?
    private let ensureConversationForBot: (@MainActor (DesktopSpecialistBot) -> Void)?
    private let dispatcher: any DesktopBotMessageDispatcher
    private let clockMs: () -> Int64

    init(
        specialistBotStore: DesktopSpecialistBotStore,
        agentSoul: DesktopAgentSoulStore,
        mainConversationIDProvider: @escaping @MainActor () -> UUID?,
        ensureConversationForBot: (@MainActor (DesktopSpecialistBot) -> Void)? = nil,
        dispatcher: any DesktopBotMessageDispatcher,
        clockMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }
    ) {
        self.specialistBotStore = specialistBotStore
        self.agentSoul = agentSoul
        self.mainConversationIDProvider = mainConversationIDProvider
        self.ensureConversationForBot = ensureConversationForBot
        self.dispatcher = dispatcher
        self.clockMs = clockMs
    }

    static let mainSessionGuidance = """
    专职 Bot 协作说明：
    - 你是主化身。当用户希望创建一个长期负责某一垂直方向的专职小 Bot（如管钱助手、日程助手、英语陪练），或希望多个独立助手并行协作时，可直接调用 `bot_create` 并为其撰写清晰、可执行的 `instructions`（职责、边界与口吻）。
    - 可随时调用 `bot_list` 查看现有专职 Bot 的运行状态与未读数，并调用 `bot_send_message` 异步派发任务或跨 Bot 协作（最大传递跳数 max_hops=\(DesktopBotCollaborationConstants.maxRelayHops)）。
    """

    /// Extracts the relay hop depth of the current turn from the latest user message.
    /// Ordinary direct human messages have hop = 0.
    nonisolated static func extractRelayHop(from messages: [DesktopMessage]) -> Int {
        guard let lastUser = messages.last(where: { $0.role == .user }) else { return 0 }
        return max(0, lastUser.botRelay?.hop ?? 0)
    }

    func executeTool(
        name: String,
        arguments: [String: Any],
        senderConversationID: UUID,
        currentHop: Int = 0,
        isSubagent: Bool = false
    ) async -> String {
        if isSubagent {
            return Self.encodeJSON([
                "ok": false,
                "error": "subagent_forbidden",
                "message": "子代理不能调用专职 Bot 协作工具。"
            ])
        }
        switch name {
        case DesktopBotCollaborationConstants.botCreateToolName:
            return await executeBotCreate(
                arguments: arguments,
                senderConversationID: senderConversationID,
                currentHop: currentHop
            )
        case DesktopBotCollaborationConstants.botListToolName:
            return executeBotList()
        case DesktopBotCollaborationConstants.botSendMessageToolName:
            return await executeBotSendMessage(
                arguments: arguments,
                senderConversationID: senderConversationID,
                currentHop: currentHop
            )
        default:
            return Self.encodeJSON([
                "ok": false,
                "error": "unsupported_tool",
                "message": "不支持的 Bot 协作工具：\(name)"
            ])
        }
    }

    // MARK: - bot_create

    private func executeBotCreate(
        arguments: [String: Any],
        senderConversationID: UUID,
        currentHop: Int
    ) async -> String {
        if specialistBotStore.find(conversationID: senderConversationID) != nil {
            return Self.encodeJSON([
                "ok": false,
                "error": "main_session_only",
                "message": "只有主化身会话可以创建新的专职 Bot，专职 Bot 无法再创建下级 Bot。"
            ])
        }

        let name = Self.stringArg(arguments, keys: ["name"]) ?? ""
        let rolePrompt = Self.stringArg(arguments, keys: ["instructions", "role_prompt", "rolePrompt"]) ?? ""
        let avatarEmoji = Self.stringArg(arguments, keys: ["avatar_emoji", "avatarEmoji"]) ?? ""
        let tagline = Self.stringArg(arguments, keys: ["tagline"]) ?? ""
        let initialMessage = Self.stringArg(arguments, keys: ["initial_message", "initialMessage"]) ?? ""

        if name.isEmpty || rolePrompt.isEmpty {
            return Self.encodeJSON([
                "ok": false,
                "error": "invalid_arguments",
                "message": "创建专职 Bot 需要提供非空的 name 和 instructions。"
            ])
        }

        let created: DesktopSpecialistBot
        do {
            created = try specialistBotStore.create(
                name: name,
                rolePrompt: rolePrompt,
                avatarEmoji: avatarEmoji.isEmpty ? DesktopSpecialistBotStore.defaultAvatarEmoji : avatarEmoji,
                tagline: tagline
            )
        } catch let error as DesktopSpecialistBotError {
            let code: String
            switch error {
            case .storageFailure: code = "storage_error"
            default: code = "create_rejected"
            }
            return Self.encodeJSON([
                "ok": false,
                "error": code,
                "message": error.localizedDescription
            ])
        } catch {
            return Self.encodeJSON([
                "ok": false,
                "error": "create_rejected",
                "message": error.localizedDescription
            ])
        }

        ensureConversationForBot?(created)

        var initialDispatch: DesktopBotDispatchResult?
        if !initialMessage.isEmpty {
            let nextHop = currentHop + 1
            if nextHop <= DesktopBotCollaborationConstants.maxRelayHops {
                initialDispatch = await dispatchBetweenBots(
                    senderConversationID: senderConversationID,
                    targetConversationID: created.conversationID,
                    targetBot: created,
                    message: initialMessage,
                    hop: nextHop,
                    replyToSender: false
                )
            } else {
                initialDispatch = DesktopBotDispatchResult(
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
                "tagline": created.tagline,
                "conversation_id": created.conversationID.uuidString.lowercased(),
                "created_at_ms": created.createdAtMs
            ],
            "initial_message_dispatched": initialDispatch?.dispatched == true
        ]
        if let err = initialDispatch?.error {
            payload["initial_message_error"] = err
        }
        return Self.encodeJSON(payload)
    }

    // MARK: - bot_list

    private func executeBotList() -> String {
        let mainConvID = mainConversationIDProvider()
        let mainName = mainPersonaDisplayName()
        let bots = specialistBotStore.list()
        let mainEntry: [String: Any] = [
            "id": "main",
            "name": mainName,
            "tagline": agentSoul.tagline,
            "avatar_emoji": "✨",
            "is_main": true,
            "is_running": mainConvID.map { dispatcher.isRunning(conversationID: $0) } ?? false,
            "unread_count": 0,
            "last_preview": "",
            "conversation_id": mainConvID?.uuidString.lowercased() ?? ""
        ]
        let botEntries: [[String: Any]] = bots.map { bot in
            [
                "id": bot.id,
                "name": bot.name,
                "tagline": bot.tagline,
                "avatar_emoji": bot.avatarEmoji,
                "is_main": false,
                "is_running": dispatcher.isRunning(conversationID: bot.conversationID),
                "unread_count": bot.unreadCount,
                "last_preview": bot.lastMessagePreview,
                "conversation_id": bot.conversationID.uuidString.lowercased()
            ]
        }
        return Self.encodeJSON([
            "ok": true,
            "status": "ok",
            "main": mainEntry,
            "specialist_bots": botEntries,
            "total_specialist_bots": bots.count
        ])
    }

    // MARK: - bot_send_message

    private func executeBotSendMessage(
        arguments: [String: Any],
        senderConversationID: UUID,
        currentHop: Int
    ) async -> String {
        let targetRaw = Self.stringArg(arguments, keys: ["target"]) ?? ""
        let message = Self.stringArg(arguments, keys: ["message"]) ?? ""
        let replyToSender = Self.boolArg(arguments, keys: ["reply_to_sender", "replyToSender"]) ?? false

        if targetRaw.isEmpty || message.isEmpty {
            return Self.encodeJSON([
                "ok": false,
                "error": "invalid_arguments",
                "message": "需要提供非空的 target 和 message。"
            ])
        }

        let nextHop = currentHop + 1
        if nextHop > DesktopBotCollaborationConstants.maxRelayHops {
            return Self.encodeJSON([
                "ok": false,
                "error": "max_hops_exceeded",
                "current_hop": currentHop,
                "max_hops": DesktopBotCollaborationConstants.maxRelayHops,
                "message": "已达到 Bot 协作最大传递跳数（\(DesktopBotCollaborationConstants.maxRelayHops) 跳），为防止循环已拒绝本次转发。"
            ])
        }

        let mainName = mainPersonaDisplayName()
        let targetBot = specialistBotStore.find(idOrName: targetRaw)
        let targetIsMain = targetBot == nil && (
            DesktopSpecialistBotStore.isReservedMainName(targetRaw)
                || targetRaw.caseInsensitiveCompare(mainName) == .orderedSame
        )

        guard targetIsMain || targetBot != nil else {
            let available = ["main"] + specialistBotStore.list().map(\.name)
            return Self.encodeJSON([
                "ok": false,
                "error": "target_not_found",
                "target": targetRaw,
                "available_targets": available,
                "message": "未找到名为「\(targetRaw)」的专职 Bot，请先调用 bot_list 确认目标。"
            ])
        }

        let resolvedTargetConvID: UUID
        if let targetBot {
            resolvedTargetConvID = targetBot.conversationID
        } else if let mainConvID = mainConversationIDProvider() {
            resolvedTargetConvID = mainConvID
        } else {
            return Self.encodeJSON([
                "ok": false,
                "error": "main_session_unavailable",
                "message": "主化身会话当前不可用。"
            ])
        }

        if resolvedTargetConvID == senderConversationID {
            return Self.encodeJSON([
                "ok": false,
                "error": "self_send_forbidden",
                "message": "不能向当前自身会话发送协作消息。"
            ])
        }

        let canReply = replyToSender && nextHop < DesktopBotCollaborationConstants.maxRelayHops
        let dispatchResult = await dispatchBetweenBots(
            senderConversationID: senderConversationID,
            targetConversationID: resolvedTargetConvID,
            targetBot: targetBot,
            message: message,
            hop: nextHop,
            replyToSender: canReply
        )

        var payload: [String: Any] = [
            "ok": dispatchResult.dispatched,
            "status": dispatchResult.status,
            "target_id": targetBot?.id ?? "main",
            "target_name": targetBot?.name ?? mainName,
            "target_conversation_id": resolvedTargetConvID.uuidString.lowercased(),
            "hop": nextHop,
            "max_hops": DesktopBotCollaborationConstants.maxRelayHops,
            "reply_to_sender": canReply && dispatchResult.dispatched
        ]
        if let err = dispatchResult.error {
            payload["error"] = err
        }
        return Self.encodeJSON(payload)
    }

    // MARK: - Relay Dispatch

    private func mainPersonaDisplayName() -> String {
        let name = agentSoul.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? DesktopAgentSoulStore.defaultDisplayName : name
    }

    private func senderDescriptor(conversationID: UUID) -> (id: String, name: String) {
        if let specialist = specialistBotStore.find(conversationID: conversationID) {
            return (specialist.id, specialist.name)
        }
        return ("main", mainPersonaDisplayName())
    }

    private func formatRelayText(senderName: String, message: String, replyToSender: Bool) -> String {
        var text = "来自「\(senderName)」的协作消息：\n\(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        if replyToSender {
            text += "\n\n（完成后请直接给出清晰简洁的结论，系统会自动转告「\(senderName)」。）"
        }
        return text
    }

    private func dispatchBetweenBots(
        senderConversationID: UUID,
        targetConversationID: UUID,
        targetBot: DesktopSpecialistBot?,
        message: String,
        hop: Int,
        replyToSender: Bool
    ) async -> DesktopBotDispatchResult {
        let sender = senderDescriptor(conversationID: senderConversationID)
        let senderBot = specialistBotStore.find(conversationID: senderConversationID)
        let relayText = formatRelayText(senderName: sender.name, message: message, replyToSender: replyToSender)
        let relayMeta = DesktopBotRelayMetadata(hop: hop, fromID: sender.id, fromName: sender.name)

        return await dispatcher.dispatchAsync(
            targetConversationID: targetConversationID,
            text: relayText,
            relay: relayMeta
        ) { [weak self] replyText, assistantMessageID in
            guard let self else { return }
            let cleanReply = replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let targetBot, !cleanReply.isEmpty {
                self.specialistBotStore.recordIncomingReply(
                    conversationID: targetBot.conversationID,
                    preview: cleanReply,
                    timestampMs: self.clockMs(),
                    messageID: assistantMessageID?.uuidString.lowercased()
                )
            }
            if replyToSender,
               !cleanReply.isEmpty,
               hop < DesktopBotCollaborationConstants.maxRelayHops,
               (senderBot == nil || self.specialistBotStore.find(id: senderBot!.id) != nil) {
                let responderID = targetBot?.id ?? "main"
                let responderName = targetBot?.name ?? self.mainPersonaDisplayName()
                let backText = self.formatRelayText(senderName: responderName, message: cleanReply, replyToSender: false)
                let backRelay = DesktopBotRelayMetadata(hop: hop + 1, fromID: responderID, fromName: responderName)
                _ = await self.dispatcher.dispatchAsync(
                    targetConversationID: senderConversationID,
                    text: backText,
                    relay: backRelay
                ) { [weak self] backReply, backMessageID in
                    guard let self, let senderBot,
                          let trimmedBack = backReply?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !trimmedBack.isEmpty else { return }
                    self.specialistBotStore.recordIncomingReply(
                        conversationID: senderBot.conversationID,
                        preview: trimmedBack,
                        timestampMs: self.clockMs(),
                        messageID: backMessageID?.uuidString.lowercased()
                    )
                }
            }
        }
    }

    // MARK: - JSON Helpers

    private static func stringArg(_ args: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = args[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func boolArg(_ args: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let boolVal = args[key] as? Bool { return boolVal }
            if let strVal = args[key] as? String {
                if strVal.caseInsensitiveCompare("true") == .orderedSame { return true }
                if strVal.caseInsensitiveCompare("false") == .orderedSame { return false }
            }
        }
        return nil
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

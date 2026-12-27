import Foundation

enum DesktopBotCollaborationConstants {
    static let botCreateToolName = "bot_create"
    static let botSetAvatarToolName = "bot_set_avatar"
    static let botListToolName = "bot_list"
    static let botSendMessageToolName = "bot_send_message"
    static let allToolNames: Set<String> = [
        botCreateToolName,
        botSetAvatarToolName,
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

/// Main-only Bot management, cross-bot delivery and subagent exclusion.
@MainActor final class DesktopBotCollaborationCoordinator {
    private let specialistBotStore: DesktopSpecialistBotStore
    private let agentSoul: DesktopAgentSoulStore
    private let mainConversationIDProvider: @MainActor () -> UUID?
    private let ensureConversationForBot: (@MainActor (DesktopSpecialistBot) -> Void)?
    private let files: DesktopWorkspaceFiles?
    private let dispatcher: any DesktopBotMessageDispatcher

    init(
        specialistBotStore: DesktopSpecialistBotStore,
        agentSoul: DesktopAgentSoulStore,
        mainConversationIDProvider: @escaping @MainActor () -> UUID?,
        ensureConversationForBot: (@MainActor (DesktopSpecialistBot) -> Void)? = nil,
        dispatcher: any DesktopBotMessageDispatcher,
        files: DesktopWorkspaceFiles? = nil
    ) {
        self.specialistBotStore = specialistBotStore
        self.agentSoul = agentSoul
        self.mainConversationIDProvider = mainConversationIDProvider
        self.ensureConversationForBot = ensureConversationForBot
        self.dispatcher = dispatcher
        self.files = files
    }

    static let mainSessionGuidance = """
    专职 Bot 协作说明：
    - 你是主化身。当用户希望创建一个长期负责某一垂直方向的专职小 Bot（如管钱助手、日程助手、英语陪练），或希望多个独立助手并行协作时，可直接调用 `bot_create` 并为其撰写清晰、可执行的 `instructions`（职责、边界与口吻）。
    - 创建时可用 avatar_path 指定当前工作区图片。用 bot_set_avatar 为已有专职 Bot 更换头像，传空字符串恢复默认。
    - 可随时调用 `bot_list` 查看现有专职 Bot 的运行状态与未读数，并调用 `bot_send_message` 异步派发任务或跨 Bot 协作（最大传递跳数 max_hops=\(DesktopBotCollaborationConstants.maxRelayHops)）。
    """

    /// Reads the hop from the user message that actually triggered this run.
    /// Ordinary direct human messages have hop = 0.
    nonisolated static func extractRelayHop(from trigger: DesktopMessage?) -> Int {
        max(0, trigger?.botRelay?.hop ?? 0)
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
        case DesktopBotCollaborationConstants.botSetAvatarToolName:
            return await setAvatar(arguments: arguments, sender: senderConversationID)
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

    private func avatarChange(_ path: Any?, sender: UUID) async throws -> DesktopBotAvatarChange {
        guard let path = path as? String else { throw DesktopRuntimeError.message("请指定 avatar_path，空字符串可恢复默认头像。") }
        if path.isEmpty { return .clear }
        guard let files else { throw DesktopRuntimeError.message("当前会话工作区不可用。") }
        let image = try await files.readBotAvatar(conversationID: sender, path: path)
        try Task.checkCancellation()
        return .replace(image)
    }

    private func setAvatar(arguments: [String: Any], sender: UUID) async -> String {
        guard specialistBotStore.find(conversationID: sender) == nil else {
            return Self.encodeJSON(["ok": false, "error": "main_session_only", "message": "请在主对话中更换专职 Bot 头像。"])
        }
        let target = Self.stringArg(arguments, keys: ["target", "bot_id"])
        guard let bot = specialistBotStore.find(idOrName: target) else {
            return Self.encodeJSON(["ok": false, "error": "bot_not_found", "message": "未找到目标专职 Bot。"])
        }
        do {
            let avatar = try await avatarChange(arguments["avatar_path"], sender: sender)
            guard let updated = try specialistBotStore.update(id: bot.id, avatar: avatar) else {
                return Self.encodeJSON(["ok": false, "error": "bot_not_found"])
            }
            return Self.encodeJSON(["ok": true, "id": updated.id, "has_custom_avatar": updated.avatarAsset != nil])
        } catch {
            return Self.encodeJSON(["ok": false, "error": "avatar_failed", "message": error.localizedDescription])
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
            let avatar: DesktopBotAvatarChange
            if let path = arguments["avatar_path"] {
                avatar = try await avatarChange(path, sender: senderConversationID)
            } else {
                avatar = .unchanged
            }
            created = try specialistBotStore.create(
                name: name,
                rolePrompt: rolePrompt,
                avatarEmoji: avatarEmoji.isEmpty ? DesktopSpecialistBotStore.defaultAvatarEmoji : avatarEmoji,
                tagline: tagline,
                avatar: avatar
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
                "has_custom_avatar": created.avatarAsset != nil,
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
            "name": DesktopMacDialogueCoordinator.redact(mainName),
            "tagline": DesktopMacDialogueCoordinator.redact(agentSoul.tagline),
            "avatar_emoji": "✨",
            "is_main": true,
            "is_running": mainConvID.map { dispatcher.isRunning(conversationID: $0) } ?? false,
            "unread_count": 0,
            "last_preview": "",
            "conversation_id": mainConvID?.uuidString.lowercased() ?? ""
        ]
        let botEntries: [[String: Any]] = bots.map { bot in
            [
                "id": DesktopMacDialogueCoordinator.redact(bot.id),
                "name": DesktopMacDialogueCoordinator.redact(bot.name),
                "tagline": DesktopMacDialogueCoordinator.redact(bot.tagline),
                "avatar_emoji": DesktopMacDialogueCoordinator.redact(bot.avatarEmoji),
                "has_custom_avatar": bot.avatarAsset != nil,
                "is_main": false,
                "is_running": dispatcher.isRunning(conversationID: bot.conversationID),
                "unread_count": bot.unreadCount,
                "last_preview": DesktopMacDialogueCoordinator.redact(bot.lastMessagePreview),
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

        if resolvedTargetConvID == senderConversationID
            || (targetIsMain && specialistBotStore.find(conversationID: senderConversationID) == nil) {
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
        ) { [weak self] replyText, _ in
            guard let self else { return }
            let cleanReply = replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if replyToSender,
               !cleanReply.isEmpty,
               hop < DesktopBotCollaborationConstants.maxRelayHops,
               (senderBot.map { self.specialistBotStore.find(id: $0.id) != nil } ?? true) {
                let responderID = targetBot?.id ?? "main"
                let responderName = targetBot?.name ?? self.mainPersonaDisplayName()
                let backText = self.formatRelayText(senderName: responderName, message: cleanReply, replyToSender: false)
                let backRelay = DesktopBotRelayMetadata(hop: hop + 1, fromID: responderID, fromName: responderName)
                _ = await self.dispatcher.dispatchAsync(
                    targetConversationID: senderConversationID,
                    text: backText,
                    relay: backRelay
                ) { _, _ in }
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

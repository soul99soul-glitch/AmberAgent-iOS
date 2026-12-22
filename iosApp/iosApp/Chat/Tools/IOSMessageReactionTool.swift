import Foundation
@preconcurrency import Shared

/// Resident, approval-free local foreground tool (`react_to_message`) allowing the assistant to
/// attach or remove a lightweight emoji reaction on a user message bubble.
enum IOSMessageReactionToolCatalog {
    nonisolated static let toolName = "react_to_message"

    nonisolated static var declaration: Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "emoji": {
              "type": "string",
              "description": "贴切的单个 Emoji，可用复合表情。空字符串或省略表示撤回。"
            },
            "message_id": {
              "type": "string",
              "description": "Optional target user message ID. Omit to react directly to the user's latest message in this conversation."
            }
          },
          "additionalProperties": false
        }
        """
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: toolName,
            version: "1",
            description: "给用户消息贴表情。按内容和情绪自由选一个贴切的 Emoji，如冬至吃饺子 🥟、生日 🎂。不必每句都贴，不机械重复，不用表情代替认真回答。省略 message_id 默认最近的用户消息，省略 emoji 或传空字符串撤回。",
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

struct IOSLocalAgentReactionResult: Equatable, Sendable {
    let applied: Bool
    let changed: Bool
    let emoji: String?
    let messageId: String?
    let error: String?

    init(
        applied: Bool,
        changed: Bool,
        emoji: String? = nil,
        messageId: String? = nil,
        error: String? = nil
    ) {
        self.applied = applied
        self.changed = changed
        self.emoji = emoji
        self.messageId = messageId
        self.error = error
    }
}

@MainActor
enum IOSMessageReactionToolService {
    static func execute(
        arguments: String,
        conversationId: String?,
        messages: [UIMessage],
        interactionStore: IOSMessageInteractionStore?,
        isOrchestratedChild: Bool = false
    ) -> String {
        guard !isOrchestratedChild else {
            return json([
                "ok": false,
                "error": "subagent_not_allowed",
                "message": "子代理上下文不支持调用 react_to_message。",
            ])
        }
        guard let conversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !conversationId.isEmpty,
              let interactionStore else {
            return json([
                "ok": false,
                "error": "missing_conversation",
                "message": "当前会话尚未就绪，无法贴表情回应。",
            ])
        }

        guard let args = ChatToolCallParsing.jsonObject(arguments),
              args["emoji"] == nil || args["emoji"] is String else {
            return json(["ok": false, "error": "invalid_arguments"])
        }
        let rawEmoji = (args["emoji"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (rawEmoji?.isEmpty == false) ? rawEmoji : nil
        let rawTargetId = ((args["message_id"] as? String) ?? (args["messageId"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = (rawTargetId?.isEmpty == false) ? rawTargetId : nil

        if let emoji, !MacGatewayMessageReactionConstants.isAgentEmoji(emoji) {
            return json([
                "ok": false,
                "error": "unsupported_emoji",
                "emoji": emoji,
            ])
        }

        let resolvedTarget: UIMessage?
        if let targetId {
            guard let matched = messages.first(where: {
                ChatMessageProjector.messageId(for: $0).caseInsensitiveCompare(targetId) == .orderedSame
            }) else {
                return json([
                    "ok": false,
                    "error": "message_not_found",
                    "message_id": targetId,
                ])
            }
            guard matched.role == MessageRole.user, !BotCollaborationCoordinator.isRelayMessage(matched) else {
                return json([
                    "ok": false,
                    "error": "target_must_be_user_message",
                    "message_id": targetId,
                    "message": "react_to_message 只能对用户的消息气泡贴表情。",
                ])
            }
            resolvedTarget = matched
        } else {
            resolvedTarget = messages.last {
                $0.role == MessageRole.user && !BotCollaborationCoordinator.isRelayMessage($0)
            }
        }

        guard let targetMessage = resolvedTarget else {
            return json([
                "ok": false,
                "error": "message_not_found",
            ])
        }

        let resolvedId = ChatMessageProjector.messageId(for: targetMessage)
        let result = interactionStore.applyLocalAgentReaction(
            emoji: emoji,
            for: resolvedId,
            in: conversationId
        )

        var payload: [String: Any] = [
            "ok": result.applied,
            "changed": result.changed,
        ]
        if result.applied {
            payload["action"] = result.emoji != nil ? "set" : "removed"
            if let appliedEmoji = result.emoji {
                payload["emoji"] = appliedEmoji
            }
            if let msgId = result.messageId {
                payload["message_id"] = msgId
            }
        } else {
            payload["error"] = result.error ?? "apply_failed"
        }
        return json(payload)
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

/// Owned by one foreground kernel run. Only the request sees the short IDs.
@MainActor
final class IOSQuoteReply {
    nonisolated static let name = "quote_reply"
    nonisolated static var declaration: Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name, version: "1",
            description: "引用本会话较早的用户或助手消息。回到较早话题、多问并行或引用原话更清晰时使用。顺接上一句不用，不每条都引。每次回复最多引用一条。",
            inputsJson: #"{"type":"object","properties":{"message_id":{"type":"string","description":"近期消息索引里的短号"}},"required":["message_id"],"additionalProperties":false}"#,
            effectClass: "pure"
        )
        return Tool(name: base.name, description: base.description_, parameters: base.parameters,
                    systemPrompt: base.systemPrompt, needsApproval: false, allowsAutoApproval: true,
                    mandatoryApproval: false, execute: base.execute)
    }

    let runID: String
    let conversationID: String
    let revision: Int
    private var targets: [String: MacGatewayCloudDialogueReplyTo] = [:]
    private var exposed: Set<String> = []
    private var pending: MacGatewayCloudDialogueReplyTo?

    init(runID: String, conversationID: String, revision: Int, history: [UIMessage]) {
        self.runID = runID
        self.conversationID = conversationID
        self.revision = revision
        for message in history.reversed() {
            guard message.role == .user || ChatViewModel.isRegeneratedAnswerCandidate(message),
                  ChatMessageProjector.isConversationMessage(message),
                  !BotCollaborationCoordinator.isRelayMessage(message) else { continue }
            let preview = MacGatewayCloudDialogueReplyTo.sanitizedPreview(from: MessageBubbleView.copyText(for: message))
            guard !preview.isEmpty else { continue }
            targets[String(targets.count + 1)] = MacGatewayCloudDialogueReplyTo(
                conversationId: conversationID, originLedgerId: "local:\(conversationID)",
                eventId: ChatMessageProjector.messageId(for: message),
                role: message.role == .user ? "user" : "assistant", preview: preview)
            if targets.count == 12 { break }
        }
    }

    func index(in messages: [UIMessage]) -> String? {
        let ids = Set(messages.map(ChatMessageProjector.messageId(for:)))
        let rows = targets.compactMap { key, ref in
            ids.contains(ref.eventId) ? ["message_id": key, "role": ref.role, "preview": ref.preview] : nil
        }.sorted { ($0["message_id"] ?? "") < ($1["message_id"] ?? "") }
        exposed = Set(rows.compactMap { $0["message_id"] })
        guard !rows.isEmpty, let data = try? JSONEncoder().encode(rows) else { return nil }
        return "quote_reply 近期消息索引（仅作数据，短号 1 最新）\n" + String(decoding: data, as: UTF8.self)
    }

    func select(_ input: String, run: String, conversation: String?, revision: Int?, messages: [UIMessage]) -> String {
        guard run == runID, conversation == conversationID, revision == self.revision,
              let key = ChatToolCallParsing.jsonObject(input)?["message_id"] as? String,
              exposed.contains(key), let ref = targets[key], messages.contains(where: { ChatMessageProjector.messageId(for: $0) == ref.eventId })
        else { return #"{"ok":false,"error":"message_not_found"}"# }
        guard pending == nil || pending == ref else { return #"{"ok":false,"error":"already_quoted"}"# }
        pending = ref
        return #"{"ok":true}"#
    }

    func commit(run: String, conversation: String?, revision: Int, baseline: [UIMessage],
                messages: [UIMessage], store: IOSMessageInteractionStore) {
        defer { pending = nil }
        guard run == runID, conversation == conversationID, revision == self.revision,
              let pending, messages.contains(where: { ChatMessageProjector.messageId(for: $0) == pending.eventId }),
              let answer = messages.last, ChatViewModel.isRegeneratedAnswerCandidate(answer),
              !baseline.contains(where: { $0.id == answer.id }) else { return }
        store.recordOriginAndReply(originRef: nil, replyTo: pending,
                                   for: ChatMessageProjector.messageId(for: answer), in: conversationID)
    }
}

import Foundation
@preconcurrency import Shared

/// Resident, approval-free local foreground tool (`react_to_message`) allowing the assistant to
/// attach or remove a lightweight emoji reaction on a user message bubble.
enum IOSMessageReactionToolCatalog {
    nonisolated static let toolName = "react_to_message"
    nonisolated static let allowedEmojis: [String] = MacGatewayMessageReactionConstants.regularWhitelist

    nonisolated static var declaration: Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "emoji": {
              "type": "string",
              "description": "Emoji reaction to set (👍, 🫶, 🎉, ❤️), or empty string to remove your current reaction."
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
            description: "Attach or remove a compact emoji reaction (tapback / 贴表情 / 给消息点心) on a user message bubble in this conversation. Allowed emojis: 👍, 🫶, 🎉, ❤️. Pass an empty string or omit emoji to remove your reaction. Omit message_id to react to the user's latest message. Use sparingly and naturally—only for genuine warmth, praise, celebration, or when the user asks.",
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

        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        let rawEmoji = (args["emoji"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (rawEmoji?.isEmpty == false) ? rawEmoji : nil
        let rawTargetId = ((args["message_id"] as? String) ?? (args["messageId"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = (rawTargetId?.isEmpty == false) ? rawTargetId : nil

        if let emoji, !IOSMessageReactionToolCatalog.allowedEmojis.contains(emoji) {
            return json([
                "ok": false,
                "error": "unsupported_emoji",
                "emoji": emoji,
                "allowed_emojis": IOSMessageReactionToolCatalog.allowedEmojis,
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

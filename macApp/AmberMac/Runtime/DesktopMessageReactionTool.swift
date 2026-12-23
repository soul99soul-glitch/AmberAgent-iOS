import Foundation

struct DesktopLocalMessageReactionResult: Equatable, Sendable {
    let applied: Bool
    let messageID: String?
    let emoji: String?
    let changed: Bool
    let error: String?

    init(
        applied: Bool,
        messageID: String? = nil,
        emoji: String? = nil,
        changed: Bool = false,
        error: String? = nil
    ) {
        self.applied = applied
        self.messageID = messageID
        self.emoji = emoji
        self.changed = changed
        self.error = error
    }
}

/// Resident, approval-free local `react_to_message` tool execution helper.
/// Only allows reacting to user messages with one emoji,
/// or removing the agent's reaction when `emoji` is empty/omitted.
enum DesktopMessageReactionTool {
    static let toolName = "react_to_message"

    static func execute(
        arguments: [String: Any],
        applyReaction: @MainActor (String?, String?) async -> DesktopLocalMessageReactionResult
    ) async -> String {
        if let value = arguments["emoji"], !(value is String) && !(value is NSNull) {
            return encodeJSON(["ok": false, "error": "unsupported_emoji"])
        }
        let rawEmoji = (arguments["emoji"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (rawEmoji?.isEmpty == false) ? rawEmoji : nil
        let targetMessageID = [
            arguments["message_id"] as? String,
            arguments["messageId"] as? String
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        if let emoji, !DesktopMessageReactionConstants.isAgentEmoji(emoji) {
            return encodeJSON([
                "ok": false,
                "error": "unsupported_emoji",
                "emoji": emoji
            ])
        }

        let result = await applyReaction(targetMessageID, emoji)
        var payload: [String: Any] = ["ok": result.applied]
        if !result.applied {
            payload["error"] = result.error ?? "message_not_found"
        } else {
            payload["action"] = result.emoji != nil ? "set" : "removed"
            if let appliedEmoji = result.emoji {
                payload["emoji"] = appliedEmoji
            }
            if let messageID = result.messageID {
                payload["message_id"] = messageID
            }
            payload["changed"] = result.changed
        }
        return encodeJSON(payload)
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

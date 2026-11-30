import Foundation

struct DesktopNoteAuthorDescriptor: Equatable, Sendable {
    var botId: String? = nil
    var name: String = DesktopNotesWallBuilder.defaultMainPersonaName
    var avatarEmoji: String? = nil
    var isMainPersona: Bool = true
}

/// Resident, approval-free tool letting the main persona or a specialist bot post a warm,
/// human-readable sticky note onto the user's "动态" wall.
enum DesktopLeaveNoteTool {
    static let toolName = "leave_note"

    static let systemGuidance = """
    Notes wall (`leave_note`):
    - When you uncover a useful discovery, finish researching something worth revisiting, or spot an overlooked item, you may call `leave_note(title, body)` to post a crisp human-readable note on the user's "动态" wall.
    - Keep the tone natural and concise; never post raw logs, internal IDs, or routine chit-chat.
    """

    static let declaration = DesktopToolDeclaration(
        name: toolName,
        description: "Leave a warm, human-readable sticky note on the user's Notes wall (动态) when you finish a meaningful finding, spot an overlooked detail, or want to leave a concise briefing they can revisit later. Approval-free.",
        parametersJSON: #"{"type":"object","properties":{"title":{"type":"string","description":"Short, natural human-readable headline for the note (e.g. 本周餐饮预算超支提醒, GTA VI 发售信息已核对)."},"body":{"type":"string","description":"Concise, warm, plain-language note content (supports Markdown) with key takeaways. Avoid raw logs, JSON, or UUIDs."}},"required":["title","body"],"additionalProperties":false}"#,
        needsApproval: false
    )

    @MainActor
    static func execute(
        arguments: [String: Any],
        store: DesktopAgentNotesStore,
        conversationID: UUID? = nil,
        author: DesktopNoteAuthorDescriptor
    ) -> String {
        let title = (arguments["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = (arguments["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty && !body.isEmpty else {
            return encodeJSON([
                "ok": false,
                "error": "invalid_arguments",
                "message": "留便签需要提供非空的 title 和 body。"
            ])
        }
        do {
            let created = try store.add(
                title: title,
                body: body,
                authorName: author.name,
                authorBotId: author.botId,
                authorAvatarEmoji: author.avatarEmoji,
                isMainPersona: author.isMainPersona,
                conversationId: conversationID?.uuidString.lowercased(),
                sourceKind: .botNote
            )
            var notePayload: [String: Any] = [
                "id": created.id,
                "title": created.title,
                "body": created.body,
                "author_name": created.authorName,
                "is_main_persona": created.isMainPersona,
                "created_at_ms": created.createdAtMs
            ]
            if let botId = created.authorBotId { notePayload["author_bot_id"] = botId }
            return encodeJSON([
                "ok": true,
                "status": "posted",
                "note": notePayload
            ])
        } catch {
            return encodeJSON([
                "ok": false,
                "error": "storage_error",
                "message": error.localizedDescription
            ])
        }
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"ok":false,"error":"encoding_error"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

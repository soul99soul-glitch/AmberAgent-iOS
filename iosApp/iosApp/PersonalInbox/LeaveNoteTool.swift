import Foundation
@preconcurrency import Shared

struct NoteAuthorDescriptor: Equatable, Sendable {
    var botId: String? = nil
    var name: String = AgentSoulStore.defaultDisplayName
    var avatarEmoji: String? = nil
    var isMainPersona: Bool = true
}

/// Resident, approval-free tool (`leave_note`) letting the main persona or a specialist bot
/// post a warm, human-readable sticky note onto the user's "动态" wall.
enum LeaveNoteToolCatalog {
    nonisolated static let toolName = "leave_note"

    nonisolated static let guidancePrompt: String = """
    Notes wall (`leave_note`):
    - When you uncover a useful discovery, finish researching something worth revisiting, or spot an overlooked item, you may call `leave_note(title, body)` to post a crisp human-readable note on the user's "动态" wall.
    - Keep the tone natural and concise; never post raw logs, internal IDs, or routine chit-chat.
    """

    nonisolated static var declaration: Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "title": {
              "type": "string",
              "description": "Short, natural human-readable headline for the note (e.g. 本周餐饮预算超支提醒, GTA VI 发售信息已核对)."
            },
            "body": {
              "type": "string",
              "description": "Concise, warm, plain-language or Markdown note content with key takeaways. Avoid raw logs, JSON, or UUIDs."
            }
          },
          "required": ["title", "body"],
          "additionalProperties": false
        }
        """
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: toolName,
            version: "1",
            description: "Leave a warm, human-readable sticky note on the user's Notes wall (动态) when you finish a meaningful finding, spot an overlooked detail, or want to leave a concise briefing they can revisit later.",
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

@MainActor
enum LeaveNoteToolService {
    static func resolveAuthor(
        conversationId: String?,
        specialistBotStore: SpecialistBotStore = .shared,
        agentSoulStore: AgentSoulStore = .shared
    ) -> NoteAuthorDescriptor {
        if let bot = specialistBotStore.findByConversationId(conversationId) {
            return NoteAuthorDescriptor(
                botId: bot.id,
                name: bot.name,
                avatarEmoji: bot.avatarEmoji,
                isMainPersona: false
            )
        }
        let mainName = agentSoulStore.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return NoteAuthorDescriptor(
            botId: nil,
            name: mainName.isEmpty ? AgentSoulStore.defaultDisplayName : mainName,
            avatarEmoji: nil,
            isMainPersona: true
        )
    }

    static func execute(
        arguments: String,
        conversationId: String?,
        notesStore: AgentNotesStore = .shared,
        specialistBotStore: SpecialistBotStore = .shared,
        agentSoulStore: AgentSoulStore = .shared
    ) -> String {
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (args["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty && !body.isEmpty else {
            return json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "留便签需要提供非空的 title 和 body。",
            ])
        }

        let author = resolveAuthor(
            conversationId: conversationId,
            specialistBotStore: specialistBotStore,
            agentSoulStore: agentSoulStore
        )

        do {
            let created = try notesStore.add(
                title: title,
                body: body,
                authorName: author.name,
                authorBotId: author.botId,
                authorAvatarEmoji: author.avatarEmoji,
                isMainPersona: author.isMainPersona,
                conversationId: conversationId,
                sourceKind: .botNote
            )
            return json([
                "ok": true,
                "status": "posted",
                "note": [
                    "id": created.id,
                    "title": created.title,
                    "body": created.body,
                    "author_name": created.authorName,
                    "is_main_persona": created.isMainPersona,
                    "created_at_ms": created.createdAtMs,
                ],
            ])
        } catch {
            return json([
                "ok": false,
                "error": "storage_error",
                "message": error.localizedDescription,
            ])
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return encoded
    }
}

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
    - Only post a note when there is genuine new information value: a cross-source insight (`category="insight"`), an important open-loop follow-up (`category="followup"`), a key timely reminder (`category="reminder"`), or a concrete new discovery (`category="discovery"`).
    - STRICTLY FORBIDDEN: repetitive meeting prep notes for routine/recurring meetings, zero-delta status broadcasts, or generic boilerplate/template phrasing (never write "我注意到", "根据您的日程", "1. 明确目标 2. 梳理卡点 3. 会后出纪要", or "希望对你有帮助").
    - When tracking a recurring topic, event, or todo, pass a stable `dedup_key` (e.g. `event:<id>`, `todo:<id>`, `topic:<slug>`) so the same subject is never spammed within 72 hours.
    - Prefer silence over low-value filler; keep the tone natural, warm, and concise (short headline, direct takeaway first, no raw logs or internal IDs).
    """

    nonisolated static var declaration: Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "title": {
              "type": "string",
              "description": "Short, natural human-readable headline for the note (ideally <= 18 chars, e.g. 明晚体检前需禁食, 本周餐饮预算超支)."
            },
            "body": {
              "type": "string",
              "description": "Concise, warm, plain-language or Markdown note content leading directly with the key insight or takeaway. Never use generic templates, raw logs, JSON, or UUIDs."
            },
            "dedup_key": {
              "type": "string",
              "description": "Optional stable deduplication key (e.g. event:<id>, todo:<id>, topic:<slug>) to prevent posting duplicate notes on the same topic within 72 hours."
            },
            "category": {
              "type": "string",
              "enum": ["insight", "followup", "reminder", "discovery"],
              "description": "Optional note category: insight (cross-source connection), followup (open-loop check-in), reminder (timely key prep/reminder), or discovery (meaningful new finding)."
            },
            "user_requested": {
              "type": "boolean",
              "description": "Optional. Set true only when the user explicitly asked to leave this note right now; bypasses the daily automatic note cap. Defaults to false."
            }
          },
          "required": ["title", "body"],
          "additionalProperties": false
        }
        """
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: toolName,
            version: "1",
            description: "Leave a concise, high-value, human-readable note on the user's Notes wall (动态) only when you have a genuine insight, meaningful discovery, or timely follow-up. Never use for repetitive routine meeting prep or template filler.",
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
        let body = args["body"] as? String ?? ""
        guard !title.isEmpty, body.nilIfBlank != nil else {
            return json([
                "ok": false,
                "error": "invalid_arguments",
                "message": "留便签需要提供非空的 title 和 body。",
            ])
        }

        let dedupKey = ((args["dedup_key"] as? String) ?? (args["dedupKey"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
        let rawCategory = (args["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let category: AgentNoteCategory?
        if let rawCategory, !rawCategory.isEmpty {
            guard let parsed = AgentNoteCategory.parse(rawCategory) else {
                return json([
                    "ok": false,
                    "error": "invalid_category",
                    "message": "category 仅支持 insight、followup、reminder 或 discovery。",
                ])
            }
            category = parsed
        } else {
            category = nil
        }
        let isUserRequested: Bool = {
            let raw = args["user_requested"] ?? args["userRequested"]
            if let value = raw as? Bool { return value }
            if let str = raw as? String {
                return str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            }
            return false
        }()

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
                sourceKind: .botNote,
                dedupKey: dedupKey,
                category: category,
                isUserRequested: isUserRequested
            )
            var notePayload: [String: Any] = [
                "id": created.id,
                "title": created.title,
                "body": created.body,
                "author_name": created.authorName,
                "is_main_persona": created.isMainPersona,
                "created_at_ms": created.createdAtMs,
            ]
            if let dedupKey = created.dedupKey { notePayload["dedup_key"] = dedupKey }
            if let category = created.category { notePayload["category"] = category.wireValue }
            return json([
                "ok": true,
                "status": "posted",
                "note": notePayload,
            ])
        } catch AgentNotesStoreError.duplicateNote(let existingId, let reason) {
            return json([
                "ok": false,
                "status": "skipped_duplicate",
                "error": "duplicate_note",
                "reason": reason,
                "existing_note_id": existingId,
                "message": "72 小时内已有相同或高度相似的便签，已自动去重跳过。",
            ])
        } catch AgentNotesStoreError.dailyQuotaExceeded(let limit) {
            return json([
                "ok": false,
                "status": "quota_exceeded",
                "error": "daily_quota_exceeded",
                "limit": limit,
                "message": "今日自动主动留言已达上限（\(limit) 条/天），为避免打扰本次已跳过。",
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

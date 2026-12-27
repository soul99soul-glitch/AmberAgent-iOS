package app.amber.cloud.runtime

import app.amber.ai.core.InputSchema
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.security.CredentialRedactor
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*

/** The caller's authenticated scope is never taken from tool arguments. */
internal object CloudMemoryTool {
    private val parameters = InputSchema.Obj(
        properties = Json.parseToJsonElement(
            """{
              "action":{"type":"string","enum":["list","read","search","status","create","edit","archive","unarchive","pin","unpin","merge","delete"]},
              "id":{"type":"integer","minimum":1},"revision":{"type":"integer","minimum":0},
              "items":{"type":"array","minItems":1,"maxItems":50,"items":{"type":"object","additionalProperties":false,"required":["id"],
                "properties":{"id":{"type":"integer","minimum":1},"revision":{"type":"integer","minimum":0}}}},
              "state":{"type":"string","enum":["active","archived","all"]},
              "scope":{"type":"string","enum":["core","long_term","short_term","all"]},
              "query":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":50},
              "kind":{"type":"string","enum":["user","feedback","project","reference","routine","note"]},
              "content":{"type":"string","maxLength":8000},"pinned":{"type":"boolean"},
              "confidence":{"type":"number","minimum":0,"maximum":1},"expiresAt":{"type":"integer","minimum":0},
              "tags":{"type":"array","maxItems":20,"items":{"type":"string","maxLength":40}},
              "dry_run":{"type":"boolean"}
            }"""
        ).jsonObject,
        required = listOf("action"),
        additionalProperties = false,
    )

    fun definition(store: CloudMemoryStore) = CloudToolDefinition(
        name = "memory_tool",
        description = "管理当前身份的记忆。list/search 默认 active，查归档用 state=archived。archive/unarchive/pin/unpin 用 id 或 items（最多 50 条），revision 用于冲突检查。edit 可改层级、标签、置信度和到期毫秒（0 清除）。merge 用 items，首项写入合并正文 content 和指定的编辑字段，其余归档。read 返回来源 supersedesIds。delete 仅单条永删。",
        highRisk = false,
        effect = ToolEffect.SIDE_EFFECT,
        ownerOnly = true,
        requiredCapability = "memory_tools",
        parameters = parameters,
        handler = { args -> execute(store, args, GLOBAL_MEMORY_AGENT_ID) },
        taskHandler = { args, context -> execute(store, args, context.agentId) },
    )

    @Serializable
    private data class Target(val id: Int, val revision: Long? = null)

    @Serializable
    private data class Request(
        val action: String, val id: Int? = null, val revision: Long? = null, val items: List<Target>? = null,
        val scope: String? = null, val state: String = "active", val query: String = "",
        val offset: Int = 0, val limit: Int = 20, val content: String? = null, val kind: String? = null,
        val pinned: Boolean? = null, val expiresAt: Long? = null, val confidence: Float? = null,
        val tags: List<String>? = null, val dry_run: Boolean = false,
    )

    private val ScopedCloudMemory.version: Long get() = if (rev > 0L) rev else record.updatedAt

    private fun receipt(id: Int, row: ScopedCloudMemory?, status: String, details: Boolean = false) = buildJsonObject {
        put("id", id)
        put("status", status)
        put("archived", row?.record?.archived ?: false)
        put("revision", row?.version ?: 0L)
        put("sync", when {
            status == "conflict" -> "conflict"
            row == null || status == "skipped" -> "failed"
            row.rev > 0L -> "synced"
            else -> "local_only"
        })
        if (row != null) {
            put("uid", CredentialRedactor.redact(row.uid))
            put("pinned", row.record.pinned)
            put("scope", row.record.scope.wireName)
            put("kind", row.record.kind.wireName)
            put("confidence", row.record.confidence)
            put("expiresAt", row.record.expiresAt?.let(::JsonPrimitive) ?: JsonNull)
            if (details) {
                put("content", displayText(row.record.content))
                put("tags", JsonArray(row.tags.filter(::editableTag).map(::JsonPrimitive)))
                put("supersedesIds", JsonArray(row.record.supersedesIds.map(::JsonPrimitive)))
            }
        }
    }

    internal fun displayText(text: String): String =
        if (CloudMemoryStore.safeMemoryText(text)) CredentialRedactor.redact(text) else CredentialRedactor.MASK

    private fun editableTag(tag: String) = !tag.startsWith("cloud:") && CloudMemoryStore.safeMemoryText(tag)

    private fun results(rows: List<JsonObject>, ok: Boolean = true) = buildJsonObject {
        put("ok", ok)
        put("results", JsonArray(rows))
    }

    internal fun execute(store: CloudMemoryStore, args: JsonObject, agentId: String): JsonObject {
        if ("local_only" in args || (args["action"] as? JsonPrimitive)?.content?.startsWith("wiki_") == true) {
            return blockError("unsupported", false)
        }
        val request = runCatching { Json.decodeFromJsonElement<Request>(args) }.getOrNull()
            ?: return blockError("invalid_arguments", false)
        if (agentId.isBlank()) return blockError("invalid_identity")
        return synchronized(store) {
            try {
                runRequest(store, request, agentId)
            } catch (_: kotlinx.serialization.SerializationException) {
                blockError("memory_storage_failed", false)
            } catch (_: IllegalArgumentException) {
                blockError("invalid_arguments", false)
            } catch (_: java.io.IOException) {
                blockError("memory_storage_failed", false)
            }
        }
    }

    private fun runRequest(store: CloudMemoryStore, req: Request, agent: String): JsonObject {
        val scope = when (req.scope) {
            null, "all" -> null
            "short_term" -> MemoryScope.SHORT_TERM
            else -> requireNotNull(CloudMemoryStore.parseSyncScope(req.scope))
        }
        val now = store.memoryClockMs()
        val rows = store.toolSnapshot(agent)
        if (req.action in setOf("list", "search", "read", "status")) {
            require(req.state in setOf("active", "archived", "all") && req.limit in 1..50 && req.offset >= 0)
            require(req.action != "search" || req.query.isNotBlank())
            require(req.items == null && (req.action != "read" || req.id != null))
            val filtered = rows.filter { row ->
                val r = row.record
                (req.id == null || req.id == r.id) && (scope == null || r.scope == scope) &&
                    (req.action == "read" || when (req.state) {
                        "archived" -> r.archived
                        "all" -> true
                        else -> !r.archived && (r.expiresAt ?: Long.MAX_VALUE) > now
                    }) && (req.query.isBlank() || displayText(r.content).contains(req.query.trim(), ignoreCase = true))
            }
            if (req.action == "read" && filtered.size != 1) return blockError("not_found", false)
            return buildJsonObject {
                put("ok", true)
                put("total", filtered.size)
                if (req.action != "status") {
                    put("results", JsonArray(filtered.drop(req.offset).take(req.limit).map {
                        receipt(it.record.id, it, "ok", details = true)
                    }))
                }
            }
        }
        if (req.action !in setOf("archive", "unarchive", "pin", "unpin", "edit", "delete", "merge", "create")) {
            return blockError("unsupported", false)
        }
        val content = req.content?.trim()
        require(content == null || (content.length in 1..CloudMemoryStore.MAX_SYNC_CONTENT_LENGTH &&
            !DeviceToolInvokeExecutor.isSensitiveMemoryText(content)))
        val tags = req.tags?.map { it.trim() }?.distinct()
        require(tags == null || (tags.size <= 20 && tags.all { it.length in 1..40 && editableTag(it) }))
        require(req.confidence == null || req.confidence in 0f..1f)
        require(req.expiresAt == null || req.expiresAt >= 0)
        val kind = req.kind?.let { requireNotNull(CloudMemoryStore.parseSyncKind(it)) }
        val expiry = req.expiresAt?.takeIf { it > 0L }
        if (req.action == "create") {
            require(req.id == null && req.items == null && req.revision == null && req.scope != "all")
            requireNotNull(content)
            val targetScope = scope ?: MemoryScope.LONG_TERM
            val normalized = CloudMemoryStore.normalizeContent(content)
            val equivalent = rows.firstOrNull {
                (it.record.archived || it.record.scope == targetScope) &&
                    CloudMemoryStore.normalizeContent(it.record.content) == normalized
            }
            if (equivalent != null) return results(listOf(receipt(equivalent.record.id, equivalent, "unchanged")))
            if (req.dry_run) return buildJsonObject { put("ok", true); put("status", "would_create") }
            val record = store.upsertMemory(content, targetScope, kind ?: MemoryKind.NOTE, pinned = req.pinned ?: false,
                agentId = agent, tags = tags.orEmpty(), confidence = req.confidence ?: 1f, expiresAt = expiry)
            val added = store.toolSnapshot(agent).single { it.record.id == record.id }
            return results(listOf(receipt(record.id, added, "created")))
        }
        require((req.id == null) != (req.items == null) && (req.items == null || req.revision == null))
        val targets = req.items ?: listOf(Target(requireNotNull(req.id), req.revision))
        require(targets.size in 1..CloudMemoryStore.MAX_BATCH_OPS && targets.distinctBy { it.id }.size == targets.size)
        require(targets.all { it.id > 0 && (it.revision ?: 0) >= 0 })
        val merge = req.action == "merge"
        if (merge) require(targets.size >= 2 && content != null && req.scope != "all")
        if (req.action == "delete" || req.action == "edit") require(targets.size == 1)
        if (req.action == "edit") require(req.scope != "all" &&
            listOf(scope, content, kind, req.pinned, req.confidence, req.expiresAt, tags).any { it != null })
        // Ambiguous legacy IDs are never mutated. Merge is all-or-nothing, while a batch reports each row.
        val byId = rows.groupBy { it.record.id }.mapValues { it.value.singleOrNull() }
        val changes = mutableMapOf<Int, ScopedCloudMemory>()
        val statuses = targets.associate { target ->
            val row = byId[target.id]
            val status = when {
                row == null -> "not_found"
                target.revision != null && target.revision != row.version -> "conflict"
                merge && target == targets.first() && row.record.archived -> "conflict"
                else -> {
                    val r = row.record
                    val next = when (req.action) {
                        "archive" -> row.copy(record = r.copy(archived = true))
                        "unarchive" -> if (!r.archived) row else row.copy(record = r.copy(
                            archived = false, expiresAt = r.expiresAt?.takeIf { it > now }))
                        "pin", "unpin" -> row.copy(record = r.copy(pinned = req.action == "pin"))
                        "delete" -> row.copy(record = r.copy(content = ""), deleted = true)
                        else -> if (merge && target != targets.first()) {
                            row.copy(record = r.copy(archived = true))
                        } else {
                            // Apply exactly the same metadata patch to the retained row as edit.
                            row.copy(
                                record = r.copy(
                                    content = content ?: r.content, scope = scope ?: r.scope, kind = kind ?: r.kind,
                                    pinned = req.pinned ?: r.pinned, confidence = req.confidence ?: r.confidence,
                                    expiresAt = if (req.expiresAt == null) r.expiresAt else expiry,
                                    supersedesIds = if (merge) (r.supersedesIds + targets.drop(1).map { it.id }).distinct()
                                        else r.supersedesIds,
                                ),
                                tags = if (tags == null) row.tags else (tags + row.tags.filterNot(::editableTag)).distinct(),
                            )
                        }
                    }
                    if (row == next) "unchanged" else {
                        changes[target.id] = next
                        if (req.dry_run) "would_apply" else "applied"
                    }
                }
            }
            target.id to status
        }
        val ok = statuses.values.none { it == "conflict" || it == "not_found" }
        val abort = merge && !ok
        val saved = if (changes.isEmpty() || abort || req.dry_run) emptyMap()
            else store.commitToolChanges(agent, changes).associateBy { it.record.id }
        return results(targets.map {
            val status = if (abort && it.id in changes) "skipped" else statuses.getValue(it.id)
            receipt(it.id, saved[it.id] ?: byId[it.id], status)
        }, ok)
    }
}

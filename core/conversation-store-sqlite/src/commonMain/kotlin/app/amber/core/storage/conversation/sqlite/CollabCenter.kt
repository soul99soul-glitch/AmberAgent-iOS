package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteStatement
import kotlinx.serialization.json.*

private fun SQLiteStatement.time(index: Int) = if (isNull(index)) null else getLong(index)

internal fun CollabLedger.cursor(realm: String, actor: String, stream: String): Long {
    require(realm.isNotBlank() && actor.isNotBlank() && stream.isNotBlank())
    return query("""SELECT cursor_value FROM collab_sync_cursor
        WHERE realm=? AND participant_id=? AND stream_key=?""", realm, actor, stream) {
        if (it.step()) it.getLong(0) else 0L
    }
}

internal fun CollabLedger.advance(realm: String, actor: String, stream: String, value: Long): Long {
    require(value >= 0)
    val saved = cursor(realm, actor, stream)
    if (value <= saved) return saved
    write("""INSERT INTO collab_sync_cursor(realm,participant_id,stream_key,cursor_value,updated_at_ms)
        VALUES(?,?,?,?,?) ON CONFLICT(realm,participant_id,stream_key) DO UPDATE SET
        cursor_value=excluded.cursor_value,updated_at_ms=excluded.updated_at_ms
        WHERE excluded.cursor_value>cursor_value""", realm, actor, stream, value, now)
    return value
}

private const val conflict = """EXISTS(SELECT 1 FROM collab_task_alias a WHERE a.realm=p.realm
    AND a.task_id=p.task_id AND a.conflict_flag=1)"""
private const val pending = """(p.summary_failed=1 OR (p.missing_attachment=1 AND p.state!='acked') OR p.state='orphaned'
    OR p.phase IN ('failed','pending') OR (p.phase='waiting_approval' AND p.approval_status IS NULL)
    OR p.approval_status='pending' OR $conflict
    OR EXISTS(SELECT 1 FROM collab_event_receipt e WHERE e.delivery_id=p.delivery_id
        AND (e.status='rejected' OR e.error_code IN ('alias_conflict','target_conflict'))))"""
private const val latest = """NOT EXISTS(SELECT 1 FROM collab_delivery_projection newer
    WHERE newer.realm=p.realm AND newer.task_id=p.task_id AND newer.result_version>p.result_version)"""
private const val result = """(p.state IN ('ready','claimed','prepared','committed','projected','acked')
    OR EXISTS(SELECT 1 FROM collab_event_receipt r WHERE r.delivery_id=p.delivery_id
        AND r.message_kind IN ('raw_result','final','receipt')))"""
// Only display known text fields. Never serialize an attachment, recovery ref or arbitrary JSON.
private fun JsonElement.preview(depth: Int = 0): String? {
    if (depth > 6) return null
    return when (this) {
        is JsonArray -> firstNotNullOfOrNull { it.preview(depth + 1) }
        is JsonObject -> listOf("task", "text", "detailText", "result", "answer", "output", "summary",
            "message", "messages", "arguments", "args", "prompt", "content").firstNotNullOfOrNull { get(it)?.preview(depth + 1) }
        is JsonPrimitive -> {
            if (!isString) return null
            val line = buildString {
                for (ch in content) {
                    if (length == 160) break
                    if (ch.isWhitespace()) {
                        if (isNotEmpty() && last() != ' ') append(' ')
                    } else if (ch.isISOControl()) return null else append(ch)
                }
                if (lastOrNull()?.isHighSurrogate() == true) deleteAt(lastIndex)
            }.trimEnd()
            line.takeUnless { it.isEmpty() || it.startsWith("data:", ignoreCase = true) ||
                (it.length >= 128 && it.all { c -> c in 'A'..'Z' || c in 'a'..'z' || c in '0'..'9' || c in "+/=_-" }) }
        }
    }
}

private const val entries = """SELECT p.realm,p.task_id,p.delivery_id,p.result_version,p.delivery_mode,
    p.owner_device_id,p.origin_device_id,p.origin_ledger_id,p.target_conversation_id,p.anchor_message_id,
    p.state,p.phase,p.created_at_ms,p.updated_at_ms,p.approval_status,p.summary_failed,p.missing_attachment,
    p.pruned_at_ms,v.unread,v.archived_at_ms,v.last_viewed_at_ms,v.updated_at_ms,$conflict,$pending,$result,
    (SELECT r.source_device_id FROM collab_event_receipt r WHERE r.delivery_id=p.delivery_id ORDER BY r.rowid LIMIT 1),
    p.claim_epoch,p.lease_until_ms,p.visible_message_id,p.card_message_id,
    (p.history_only=1 OR EXISTS(SELECT 1 FROM collab_event_receipt r WHERE r.delivery_id=p.delivery_id
        AND r.event_id='history:' || p.visible_message_id)),
    CASE WHEN p.pruned_at_ms IS NULL THEN (SELECT r.detail_json -> '$.request' FROM collab_event_receipt r
        WHERE r.delivery_id=p.delivery_id AND json_type(r.detail_json,'$.request') <> 'null' ORDER BY r.rowid LIMIT 1) END,
    CASE WHEN p.pruned_at_ms IS NULL THEN (SELECT r.detail_json -> '$.result' FROM collab_event_receipt r
        WHERE r.delivery_id=p.delivery_id AND json_type(r.detail_json,'$.result') <> 'null' ORDER BY r.rowid DESC LIMIT 1) END
    FROM collab_delivery_projection p LEFT JOIN collab_participant_view_state v
    ON v.realm=p.realm AND v.task_id=p.task_id AND v.participant_id=?
    WHERE p.realm=? AND (p.owner_device_id=? OR EXISTS(SELECT 1 FROM collab_event_receipt r
        WHERE r.delivery_id=p.delivery_id AND r.source_device_id=?))"""

private fun SQLiteStatement.item(actor: String): JsonObject {
    val owner = actor == getText(5)
    val state = getText(10)
    val hasResult = getLong(24) == 1L
    val phase = optional(11) ?: if (hasResult) "completed" else "queued"
    val failed = getLong(15) == 1L
    val historyOnly = getLong(30) == 1L
    val buckets = buildJsonArray {
        if (!isNull(19)) add("archive") else {
            if (!owner || hasResult) add("inbox")
            if (owner) add("sent")
            if (getLong(23) == 1L) add("pending")
            if (!historyOnly && state in listOf("waiting","ready","claimed","prepared") && !failed && phase != "failed" && phase != "cancelled") add("running")
        }
    }
    val defaultUnread = !historyOnly && (getLong(23) == 1L || (owner && hasResult && getText(4) == "silent") ||
        (!owner && JsonPrimitive("running") in buckets))
    return buildJsonObject {
        put("realm", getText(0))
        put("requestPreview", optional(31)?.let { collabJson.parseToJsonElement(it).preview() })
        put("resultPreview", optional(32)?.let { collabJson.parseToJsonElement(it).preview() })
        put("participantId", actor)
        put("taskId", getText(1))
        put("deliveryId", getText(2))
        put("resultVersion", getLong(3))
        put("deliveryMode", getText(4))
        put("owner", getText(5))
        put("executor", optional(25))
        put("origin", buildJsonObject {
            put("deviceId", getText(6))
            put("originLedgerId", optional(7))
            put("conversationId", getText(8))
            put("anchorMessageId", optional(9))
        })
        put("state", state)
        put("phase", phase)
        put("createdAtMs", getLong(12))
        put("updatedAtMs", maxOf(getLong(13), time(21) ?: 0L))
        put("approvalStatus", optional(14))
        put("summaryFailed", failed)
        put("missingAttachment", state != "acked" && getLong(16) == 1L)
        put("prunedAtMs", time(17))
        put("unread", if (isNull(18)) defaultUnread else getLong(18) == 1L)
        put("archivedAtMs", time(19))
        put("lastViewedAtMs", time(20))
        put("aliasConflict", getLong(22) == 1L)
        put("historyOnly", historyOnly)
        put("retryable", !historyOnly && owner && (failed || phase == "failed" && !hasResult))
        put("buckets", buckets)
        put("claimEpoch", getLong(26))
        put("leaseUntilMs", time(27))
        put("visibleMessageId", optional(28))
        put("cardMessageId", optional(29))
    }
}

internal fun CollabLedger.center(realm: String, actor: String, limit: Int, offset: Int): String {
    require(limit in 1..200 && offset >= 0)
    val rows = query("""$entries AND $latest
        ORDER BY MAX(p.updated_at_ms,COALESCE(v.updated_at_ms,0)) DESC,p.task_id LIMIT ? OFFSET ?""",
        actor, realm, actor, actor, limit + 1, offset) { row ->
        buildList { while (row.step()) add(row.item(actor)) }
    }
    val items = rows.take(limit)
    return buildJsonObject {
        put("items", JsonArray(items))
        put("hasMore", rows.size > limit)
        put("buckets", buildJsonObject {
            for (key in listOf("inbox","sent","running","pending","archive")) put(key, buildJsonArray {
                for (item in items) if (JsonPrimitive(key) in item.getValue("buckets").jsonArray) add(item.getValue("taskId"))
            })
        })
    }.toString()
}

internal fun CollabLedger.view(realm: String, actor: String, task: String, version: Int = 0): JsonObject? {
    require(version >= 0)
    return query("""$entries AND p.task_id=? AND (?=0 OR p.result_version=?)
        ORDER BY p.result_version DESC LIMIT 1""", actor, realm, actor, actor, task, version, version) {
        if (it.step()) it.item(actor) else null
    }
}

internal fun CollabLedger.updateView(realm: String, actor: String, task: String, json: String): String? {
    val old = view(realm, actor, task) ?: return null
    val patch = collabJson.parseToJsonElement(json).jsonObject
    require(patch.keys.any { it in listOf("unread","archived","archivedAtMs","lastViewedAtMs") })
    val unread = patch["unread"]?.takeUnless { it == JsonNull }?.jsonPrimitive?.boolean
    fun time(key: String): Long? = when (val v = patch[key] ?: old.getValue(key)) {
        JsonNull -> null
        else -> v.jsonPrimitive.long.also { require(it >= 0) }
    }
    val archived = when (patch["archived"]?.takeUnless { it == JsonNull }?.jsonPrimitive?.boolean) {
        true -> time("archivedAtMs") ?: now
        false -> null
        null -> time("archivedAtMs")
    }
    val viewed = if (unread == false && "lastViewedAtMs" !in patch) now else time("lastViewedAtMs")
    write("""INSERT INTO collab_participant_view_state
        (realm,participant_id,task_id,unread,archived_at_ms,last_viewed_at_ms,updated_at_ms) VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(realm,participant_id,task_id) DO UPDATE SET unread=excluded.unread,
        archived_at_ms=excluded.archived_at_ms,last_viewed_at_ms=excluded.last_viewed_at_ms,updated_at_ms=excluded.updated_at_ms""",
        realm, actor, task, if (unread ?: old.getValue("unread").jsonPrimitive.boolean) 1 else 0, archived, viewed, now)
    return view(realm, actor, task).toString()
}

private data class Branch(val work: String?, val call: String?)
private data class Event(
    val branch: Branch, val executor: String, val kind: String, val revision: Long, val ref: String?,
    val detail: JsonObject?, val refs: List<String>, val error: String?, val eventId: String,
)

internal fun CollabLedger.detail(realm: String, actor: String, task: String, version: Int): String? {
    val item = view(realm, actor, task, version) ?: return null
    val aliases = query("""SELECT alias_type,alias_value FROM collab_task_alias
        WHERE realm=? AND task_id=? AND conflict_flag=0 ORDER BY rowid""", realm, task) { row ->
        buildList { while (row.step()) add(row.getText(0) to row.getText(1)) }.groupBy({ it.first }, { it.second })
    }
    val events = query("""SELECT work_item_id,call_id,source_device_id,message_kind,revision,payload_ref,
        detail_json,attachment_refs,error_code,event_id FROM collab_event_receipt WHERE delivery_id=?
        ORDER BY revision,rowid""", item.getValue("deliveryId").jsonPrimitive.content) { row ->
        buildList {
            while (row.step()) add(Event(Branch(row.optional(0),row.optional(1)), row.getText(2), row.getText(3),
                row.getLong(4), row.optional(5), row.optional(6)?.let { collabJson.parseToJsonElement(it).jsonObject },
                row.optional(7)?.let { collabJson.decodeFromString<List<String>>(it) }.orEmpty(),
                row.optional(8), row.getText(9)))
        }
    }
    val works = aliases["work_item_id"].orEmpty()
    val calls = aliases["call_id"].orEmpty()
    val paired = events.map { it.branch }.filter { it.work != null && it.call != null }.distinct()
    fun Branch.resolved() = when {
        work != null && call == null -> paired.singleOrNull { it.work == work } ?: this
        call != null && work == null -> paired.singleOrNull { it.call == call } ?: this
        else -> this
    }
    val branches = events.map { it.branch.resolved() }.filter { it.work != null || it.call != null }.toMutableSet()
    for (work in works) if (branches.none { it.work == work }) branches.add(Branch(work, calls.singleOrNull()))
    for (call in calls) if (branches.none { it.call == call } && (calls.size > 1 || branches.isEmpty())) {
        branches.add(Branch(works.singleOrNull(), call))
    }
    val common = Branch(null,null)
    if (branches.isEmpty() || branches.size > 1 && events.any {
            it.branch == common && it.kind in listOf("raw_result","final","receipt")
        }) branches.add(common)
    return JsonObject(item + ("branches" to buildJsonArray {
        for (branch in branches) {
            val own = events.filter { it.branch.resolved() == branch || it.branch == common &&
                (branches.size == 1 || it.kind in listOf("execute","progress","approval")) }
            val raw = own.lastOrNull { it.kind == "raw_result" }
                ?: own.lastOrNull { it.kind in listOf("receipt","final") }
            add(buildJsonObject {
                put("workItemId", branch.work)
                put("callId", branch.call ?: calls.singleOrNull())
                put("roundtripId", aliases["roundtrip_id"]?.singleOrNull())
                put("sourceDeviceId", item.getValue("origin").jsonObject.getValue("deviceId"))
                put("executor", raw?.executor ?: own.lastOrNull()?.executor)
                put("request", own.firstNotNullOfOrNull { it.detail?.get("request") }
                    ?: JsonPrimitive(own.firstOrNull { it.kind == "execute" }?.ref))
                put("timeline", buildJsonArray {
                    for (event in own) if (event.kind in listOf("progress","approval")) {
                        add(event.detail?.get("snapshot") ?: buildJsonObject {
                            put("eventId", event.eventId)
                            put("revision", event.revision)
                            put("messageKind", event.kind)
                            put("payloadRef", event.ref)
                        })
                    }
                })
                for (key in listOf("approvalStatus","deliveryMode","resultVersion","summaryFailed","retryable")) {
                    put(key, item.getValue(key))
                }
                put("errorCode", own.asReversed().firstNotNullOfOrNull { it.error })
                put("result", raw?.detail?.get("result") ?: JsonPrimitive(raw?.ref))
                put("resultRef", raw?.ref)
                put("attachmentRefs", collabJson.encodeToJsonElement(own.flatMap { it.refs }.distinct()))
            })
        }
    })).toString()
}

internal const val DAY_MS = 86_400_000L
internal fun CollabLedger.historyDays(realm: String) =
    ConversationSqlSchema.getMeta(db, "collab.historyDays.$realm")?.toInt() ?: 90

// Preserve delivery, event and alias identities indefinitely. Only the attachment owner can
// certify that a reference has expired and has no remaining external citations.
internal fun CollabLedger.prune(realm: String, bodyDays: Int, historyDays: Int, expiredJson: String): Int {
    require(realm.isNotBlank() && bodyDays in 1..36500 && historyDays in 90..36501 && historyDays > bodyDays)
    val expired = collabJson.decodeFromString<List<String>>(expiredJson).toMutableSet()
    ConversationSqlSchema.setMeta(db, "collab.historyDays.$realm", historyDays.toString())
    // Only a local projection can own an unresolved local file. An executor mirrors
    // the remote ACK without projected_at_ms and must not retain an expired relay body.
    val ids = query("""SELECT delivery_id FROM collab_delivery_projection p WHERE p.realm=? AND state='acked'
        AND acked_at_ms<? AND pruned_at_ms IS NULL AND NOT COALESCE($pending,0)
        AND (p.projected_at_ms IS NULL OR p.missing_attachment=0)
        ORDER BY acked_at_ms LIMIT 256""", realm, now - bodyDays * DAY_MS) { row ->
        buildList { while (row.step()) add(row.getText(0)) }
    }
    for (id in ids) {
        write("""UPDATE collab_event_receipt SET payload_ref=NULL,detail_json=NULL WHERE delivery_id=?""", id)
        write("""UPDATE collab_delivery_projection SET raw_result_ref=NULL,answer_ref=NULL,pruned_at_ms=?
            WHERE delivery_id=?""", now, id)
    }
    if (expired.isNotEmpty()) {
        // A reference can expire later than the body. Keep every live edge, even across tasks.
        val refs = query("""SELECT r.event_id,r.attachment_refs,
            p.state='acked' AND p.pruned_at_ms IS NOT NULL AND NOT COALESCE($pending,0)
            FROM collab_event_receipt r JOIN collab_delivery_projection p ON p.delivery_id=r.delivery_id
            WHERE p.realm=? AND r.attachment_refs IS NOT NULL""", realm) { row ->
            buildMap {
                while (row.step()) {
                    val held = collabJson.decodeFromString<List<String>>(row.getText(1))
                    if (row.getLong(2) == 0L) expired.removeAll(held.toSet())
                    else if (held.any { it in expired }) put(row.getText(0), held)
                }
            }
        }
        for ((event, before) in refs) {
            val kept = before.filterNot { it in expired }
            if (kept.size < before.size) write("""UPDATE collab_event_receipt SET attachment_refs=?
                WHERE realm=? AND event_id=?""", kept.takeIf { it.isNotEmpty() }?.let { collabJson.encodeToString(it) }, realm, event)
        }
    }
    return ids.size
}

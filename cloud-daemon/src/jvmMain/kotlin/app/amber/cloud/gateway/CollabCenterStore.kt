package app.amber.cloud.gateway

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import androidx.sqlite.execSQL
import kotlinx.serialization.json.*

internal val centerBuckets = listOf("inbox", "sent", "running", "pending", "archive")

// A feed row holds only the latest change number, never a second copy of the task.
// AUTOINCREMENT also orders simultaneous writes from the dialogue and gateway connections.
private const val bump = """ON CONFLICT(realm,participant_id,task_id) DO UPDATE SET seq=excluded.seq"""

internal fun ReportDeliveryStore.initCenter(db: SQLiteConnection) {
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_participant_view_state(
        realm TEXT NOT NULL, participant_id TEXT NOT NULL, task_id TEXT NOT NULL,
        unread INTEGER NOT NULL, archived_at_ms INTEGER, last_viewed_at_ms INTEGER, updated_at_ms INTEGER NOT NULL,
        PRIMARY KEY(realm,participant_id,task_id))""")
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_sync_cursor(
        realm TEXT NOT NULL, participant_id TEXT NOT NULL, stream_key TEXT NOT NULL,
        cursor_value INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
        PRIMARY KEY(realm,participant_id,stream_key))""")
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_sync_issued(
        realm TEXT NOT NULL, participant_id TEXT NOT NULL, stream_key TEXT NOT NULL, seq INTEGER NOT NULL,
        PRIMARY KEY(realm,participant_id,stream_key,seq))""")
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_feed(
        seq INTEGER PRIMARY KEY AUTOINCREMENT, realm TEXT NOT NULL, participant_id TEXT NOT NULL, task_id TEXT NOT NULL,
        UNIQUE(realm,participant_id,task_id))""")
    db.execSQL("CREATE INDEX IF NOT EXISTS collab_feed_order ON collab_feed(realm,participant_id,seq)")
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_progress(
        delivery_id TEXT NOT NULL, revision INTEGER NOT NULL, snapshot TEXT NOT NULL,
        PRIMARY KEY(delivery_id,revision))""")
    db.execSQL("""CREATE TABLE IF NOT EXISTS collab_attachment(
        relay_id TEXT NOT NULL, delivery_id TEXT NOT NULL, PRIMARY KEY(relay_id,delivery_id))""")
    db.execSQL("CREATE INDEX IF NOT EXISTS collab_attachment_delivery ON collab_attachment(delivery_id)")
    db.execSQL("CREATE INDEX IF NOT EXISTS report_alias_task ON report_alias(realm,task_id)")
    val columns = query("PRAGMA table_info(report_delivery)") { s -> buildSet { while (s.step()) add(s.getText(1)) } }
    for ((name, type) in mapOf("request_json" to "TEXT", "phase" to "TEXT", "summary_failed" to "INTEGER DEFAULT 0",
            "pruned_at_ms" to "INTEGER", "missing_attachment" to "INTEGER DEFAULT 0")) {
        if (name !in columns) db.execSQL("ALTER TABLE report_delivery ADD COLUMN $name $type")
    }
    db.execSQL("""CREATE INDEX IF NOT EXISTS collab_expiry ON report_delivery(acked_at_ms)
        WHERE state='acked' AND pruned_at_ms IS NULL""")
    if ("request_json" !in columns) {
        // Index already sealed Wave 2A receipts without re-running the handoff or rewriting chat.
        db.execSQL("""INSERT INTO collab_attachment(relay_id,delivery_id)
            SELECT DISTINCT j.value,d.delivery_id FROM report_delivery d,json_tree(d.result_json) j
            WHERE d.negotiated=1 AND j.key='relayId' AND j.type='text' AND length(j.value) BETWEEN 1 AND 128
            ON CONFLICT DO NOTHING""")
    }
    for (participant in listOf("owner_device_id", "json_extract(start_json,'$.executor')")) {
        db.execSQL("""INSERT INTO collab_feed(realm,participant_id,task_id)
            SELECT realm,$participant,task_id FROM report_delivery d WHERE negotiated=1
              AND NOT EXISTS(SELECT 1 FROM collab_feed f WHERE f.realm=d.realm AND f.participant_id=$participant
                AND f.task_id=d.task_id)
            ON CONFLICT DO NOTHING""")
    }
    for (op in listOf("INSERT", "UPDATE")) {
        db.execSQL("""CREATE TRIGGER IF NOT EXISTS collab_change_$op AFTER $op ON report_delivery
            WHEN NEW.negotiated=1 BEGIN
            INSERT INTO collab_feed(realm,participant_id,task_id)
              VALUES(NEW.realm,NEW.owner_device_id,NEW.task_id),
                    (NEW.realm,json_extract(NEW.start_json,'$.executor'),NEW.task_id) $bump;
            END""")
    }
    db.execSQL("""CREATE TRIGGER IF NOT EXISTS collab_unread AFTER UPDATE OF result_ref ON report_delivery
        WHEN NEW.negotiated=1 AND OLD.result_ref IS NULL AND NEW.result_ref IS NOT NULL BEGIN
        UPDATE collab_participant_view_state SET unread=1,updated_at_ms=NEW.updated_at_ms
          WHERE realm=NEW.realm AND participant_id=NEW.owner_device_id AND task_id=NEW.task_id;
        END""")
    db.execSQL("""CREATE TRIGGER IF NOT EXISTS collab_conflict AFTER UPDATE OF conflict_flag ON report_alias
        WHEN NEW.conflict_flag=1 AND OLD.conflict_flag=0 BEGIN
        INSERT INTO collab_feed(realm,participant_id,task_id)
          SELECT realm,participant_id,task_id FROM collab_feed WHERE realm=NEW.realm AND task_id=NEW.task_id $bump;
        END""")
    if (query("SELECT 1 FROM sqlite_master WHERE name='device_approvals'") { it.step() }) {
        db.execSQL("""INSERT INTO collab_progress(delivery_id,revision,snapshot)
            SELECT d.delivery_id,COALESCE(json_extract(t.task_json,'$.snapshot.revision'),0),json_extract(t.task_json,'$.snapshot')
            FROM cross_device_tasks t JOIN report_delivery d ON t.task_id=d.task_id AND d.realm='cloud'
            WHERE d.negotiated=1 AND d.pruned_at_ms IS NULL AND d.phase IS NULL ON CONFLICT DO NOTHING""")
        db.execSQL("""UPDATE report_delivery AS d SET phase=json_extract(p.snapshot,'$.phase')
            FROM collab_progress p WHERE d.phase IS NULL AND d.delivery_id=p.delivery_id""")
        db.execSQL("CREATE INDEX IF NOT EXISTS collab_approval ON device_approvals(origin_device_id,owner_device_id)")
        db.execSQL("""CREATE TRIGGER IF NOT EXISTS collab_approval_change AFTER UPDATE OF status ON device_approvals
            WHEN NEW.origin_device_id IS NOT NULL BEGIN
            INSERT INTO collab_feed(realm,participant_id,task_id)
              SELECT realm,participant_id,task_id FROM collab_feed WHERE realm='cloud'
              AND task_id=COALESCE(NEW.call_id,NEW.roundtrip_id) $bump;
            END""")
    }
}

internal fun ReportDeliveryStore.recordProgress(row: ReportRecord, snap: TaskSnapshot, request: JsonElement?) {
    if (write("""INSERT INTO collab_progress VALUES(?,?,?) ON CONFLICT DO NOTHING""",
            row.deliveryId, snap.revision, taskJson.encodeToJsonElement(snap).toString())) {
        write("""UPDATE report_delivery SET phase=?,updated_at_ms=?,request_json=COALESCE(request_json,?)
            WHERE delivery_id=?""", snap.phase, snap.serverTimeMs, request?.toString(), row.deliveryId)
        if (request != null) recordAttachments(row.deliveryId, request)
    }
}

internal fun ReportDeliveryStore.recordAttachments(deliveryId: String, payload: JsonElement) {
    query("""INSERT INTO collab_attachment(relay_id,delivery_id)
        SELECT DISTINCT value,? FROM json_tree(?) WHERE key='relayId' AND type='text' AND length(value) BETWEEN 1 AND 128
        ON CONFLICT DO NOTHING""", deliveryId, payload.toString()) { it.step() }
}

// Relay bytes are process-local. Keep the durable reference on restart or explicit removal.
internal fun ReportDeliveryStore.markMissingAttachments(relayId: String? = null) = transaction {
    query("""UPDATE report_delivery SET missing_attachment=1 WHERE missing_attachment=0 AND state!='acked'
        AND delivery_id IN (SELECT delivery_id FROM collab_attachment WHERE ? IS NULL OR relay_id=?)""",
        relayId, relayId) { it.step() }
}

private const val approvals = """FROM device_approvals a WHERE a.origin_device_id=d.owner_device_id
    AND a.owner_device_id=json_extract(d.start_json,'$.executor')
    AND (a.call_id=d.task_id OR a.roundtrip_id=d.task_id)"""
private const val conflict = """EXISTS(SELECT 1 FROM report_alias a WHERE a.realm=d.realm
    AND a.task_id=d.task_id AND a.conflict_flag=1)"""
private const val pending = """(d.summary_failed=1 OR (d.missing_attachment=1 AND d.state!='acked') OR d.phase IN ('failed','waiting_approval')
    OR EXISTS(SELECT 1 $approvals AND a.status='pending') OR $conflict)"""

/** Keep identity and alias mappings indefinitely. No scan of old results may enqueue execution. */
internal fun ReportDeliveryStore.pruneCenter(now: Long, retentionMs: Long = bodyMs) = transaction {
    require(retentionMs > 0 && retentionMs < historyMs)
    val ids = query("""SELECT delivery_id FROM report_delivery d WHERE state='acked' AND pruned_at_ms IS NULL
        AND acked_at_ms<? AND NOT COALESCE($pending,0) ORDER BY acked_at_ms LIMIT 256""", now - retentionMs) { s ->
        buildList { while (s.step()) add(s.getText(0)) }
    }
    for (id in ids) {
        write("DELETE FROM collab_progress WHERE delivery_id=?", id)
        // Only release this expired detail's edges. Other holders keep their own references.
        write("DELETE FROM collab_attachment WHERE delivery_id=?", id)
        write("""UPDATE report_delivery SET result_json=NULL,request_json=NULL,pruned_at_ms=?,updated_at_ms=?
            WHERE delivery_id=?""", now, now, id)
    }
    ids.size
}

private fun SQLiteStatement.time(i: Int) = if (isNull(i)) null else getLong(i)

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

private const val dialogueSource = """FROM dialogue_events e JOIN dialogue_inputs i ON i.id=json_extract(e.payload,'$.causedByInputId')
            WHERE e.id=? AND i.device_id=? AND i.id=? AND (COALESCE(json_extract(e.payload,'$.privateAudienceOnly'),0)=0
                OR json_extract(e.payload,'$.audienceOwnerId')=?)"""

private const val entries = """SELECT f.seq,d.start_json,d.delivery_id,d.state,d.phase,d.created_at_ms,
    d.updated_at_ms,d.result_ref IS NOT NULL,v.unread,
    v.archived_at_ms,v.last_viewed_at_ms,d.summary_failed,COALESCE($pending,0),$conflict,d.pruned_at_ms,
    (SELECT status $approvals ORDER BY created_at_ms DESC LIMIT 1), v.updated_at_ms,d.missing_attachment,
    CASE WHEN d.pruned_at_ms IS NULL THEN d.request_json END,
    CASE WHEN d.pruned_at_ms IS NULL THEN d.result_json END,d.result_ref
    FROM collab_feed f JOIN report_delivery d ON d.realm=f.realm AND d.task_id=f.task_id AND d.result_version=1
    LEFT JOIN collab_participant_view_state v USING(realm,participant_id,task_id)
    WHERE f.realm='cloud' AND f.participant_id=? AND d.negotiated=1"""

private fun SQLiteStatement.entry(actor: String, store: ReportDeliveryStore): JsonObject {
    val start = gatewayJson.decodeFromString<ReportStart>(getText(1))
    val hasResult = getLong(7) != 0L
    val state = getText(3)
    val phase = if (isNull(4)) (if (hasResult) "completed" else "queued") else getText(4)
    val failed = getLong(11) == 1L
    val pending = getLong(12) == 1L
    val buckets = buildList {
        if (!isNull(9)) add("archive") else {
            if (actor == start.executor || hasResult) add("inbox")
            if (actor == start.owner) add("sent")
            if (pending) add("pending")
            if (state in listOf("waiting", "ready", "claimed", "prepared") && phase != "failed" && phase != "cancelled" && !failed) add("running")
        }
    }
    val defaultUnread = pending || (actor == start.owner && hasResult && start.deliveryMode == "silent") ||
        (actor != start.owner && "running" in buckets)
    fun text(index: Int) = if (isNull(index)) null else gatewayJson.parseToJsonElement(getText(index)).preview()
    var requestPreview = text(18)
    var resultPreview = text(19)
    if (isNull(14) && start.executor == "cloud" && actor == start.owner &&
        !isNull(20) && getText(20).startsWith("dialogue:")) {
        store.query("""SELECT json_extract(i.payload,'$.text'),json_extract(e.payload,'$.text') $dialogueSource""",
            getText(20).removePrefix("dialogue:"), actor, start.origin.anchorMessageId, actor) { row ->
            if (row.step()) {
                if (!row.isNull(0)) requestPreview = JsonPrimitive(row.getText(0)).preview()
                if (!row.isNull(1)) resultPreview = JsonPrimitive(row.getText(1)).preview()
            }
        }
    }
    return buildJsonObject {
        put("realm", start.realm)
        put("requestPreview", requestPreview)
        put("resultPreview", resultPreview)
        put("taskId", start.taskId)
        put("deliveryId", getText(2))
        put("resultVersion", start.resultVersion)
        put("deliveryMode", start.deliveryMode)
        put("owner", start.owner)
        put("executor", start.executor)
        put("origin", gatewayJson.encodeToJsonElement(start.origin))
        put("state", state)
        put("phase", phase)
        put("createdAtMs", getLong(5))
        put("updatedAtMs", maxOf(getLong(6), time(16) ?: 0L))
        put("unread", if (isNull(8)) defaultUnread else getLong(8) == 1L)
        put("archivedAtMs", time(9))
        put("lastViewedAtMs", time(10))
        put("prunedAtMs", time(14))
        put("approvalStatus", if (isNull(15)) null else getText(15))
        put("summaryFailed", failed)
        put("aliasConflict", getLong(13) == 1L)
        put("missingAttachment", state != "acked" && getLong(17) == 1L)
        put("retryable", actor == start.owner && (failed || phase == "failed" && !hasResult))
        put("buckets", gatewayJson.encodeToJsonElement(buckets))
        put("cursor", getLong(0))
    }
}

private fun ReportDeliveryStore.lookup(actor: String, task: String) =
    query("$entries AND f.task_id=?", actor, task) { if (it.step()) it.entry(actor, this) else null }

internal fun ReportDeliveryStore.updateView(
    actor: String, task: String, unread: Boolean?, archived: Boolean?, now: Long,
) = transaction {
    val old = lookup(actor, task) ?: return@transaction null
    val archivedAt = when (archived) {
        true -> old.getValue("archivedAtMs").jsonPrimitive.longOrNull ?: now
        false -> null
        null -> old.getValue("archivedAtMs").jsonPrimitive.longOrNull
    }
    val viewed = if (unread == false) now else old.getValue("lastViewedAtMs").jsonPrimitive.longOrNull
    write("""INSERT INTO collab_participant_view_state
        (realm,participant_id,task_id,unread,archived_at_ms,last_viewed_at_ms,updated_at_ms) VALUES('cloud',?,?,?,?,?,?)
        ON CONFLICT(realm,participant_id,task_id) DO UPDATE SET unread=excluded.unread,
        archived_at_ms=excluded.archived_at_ms,last_viewed_at_ms=excluded.last_viewed_at_ms,updated_at_ms=excluded.updated_at_ms""",
        actor, task, if (unread ?: old.getValue("unread").jsonPrimitive.boolean) 1 else 0, archivedAt, viewed, now)
    write("INSERT INTO collab_feed(realm,participant_id,task_id) VALUES('cloud',?,?) $bump", actor, task)
    lookup(actor, task)
}

private fun ReportDeliveryStore.cursor(actor: String, stream: String) =
    query("SELECT cursor_value FROM collab_sync_cursor WHERE realm='cloud' AND participant_id=? AND stream_key=?",
        actor, stream) { if (it.step()) it.getLong(0) else 0L }

internal fun ReportDeliveryStore.advanceCursor(actor: String, stream: String, value: Long, now: Long) = transaction {
    val old = cursor(actor, stream)
    if (value <= old) return@transaction old
    if (!query("""SELECT 1 FROM collab_feed WHERE realm='cloud' AND participant_id=? AND seq=?
        UNION ALL SELECT 1 FROM collab_sync_issued WHERE realm='cloud' AND participant_id=? AND stream_key=? AND seq=?""",
            actor, value, actor, stream, value) { it.step() })
        throw ReportConflict()
    write("""INSERT INTO collab_sync_cursor(realm,participant_id,stream_key,cursor_value,updated_at_ms) VALUES('cloud',?,?,?,?)
        ON CONFLICT(realm,participant_id,stream_key) DO UPDATE SET cursor_value=excluded.cursor_value,
        updated_at_ms=excluded.updated_at_ms""", actor, stream, value, now)
    write("DELETE FROM collab_sync_issued WHERE realm='cloud' AND participant_id=? AND stream_key=? AND seq<=?",
        actor, stream, value)
    value
}

internal fun ReportDeliveryStore.page(actor: String, stream: String?, after: Long?, limit: Int) = transaction {
    val saved = stream?.let { cursor(actor, it) } ?: 0L
    val start = after ?: saved
    val rows = query("$entries AND f.seq>? ORDER BY f.seq LIMIT ?", actor, start, limit + 1) { s ->
        buildList { while (s.step()) add(s.entry(actor, this@page)) }
    }
    val items = rows.take(limit)
    val boundary = items.lastOrNull()?.getValue("cursor")?.jsonPrimitive?.long
    if (stream != null && boundary != null && boundary > saved) {
        write("INSERT OR IGNORE INTO collab_sync_issued VALUES('cloud',?,?,?)", actor, stream, boundary)
    }
    buildJsonObject {
        put("items", JsonArray(items))
        put("cursor", saved)
        put("nextCursor", items.lastOrNull()?.getValue("cursor") ?: JsonPrimitive(start))
        put("hasMore", rows.size > limit)
        if (stream != null) put("streamKey", stream)
        else put("buckets", buildJsonObject {
            for (key in centerBuckets) put(key, JsonArray(items.filter {
                JsonPrimitive(key) in it.getValue("buckets").jsonArray
            }.map { it.getValue("taskId") }))
        })
    }
}

internal fun ReportDeliveryStore.detail(actor: String, task: String): JsonObject? = snapshot {
    val item = lookup(actor, task) ?: return@snapshot null
    val row = read(task) ?: return@snapshot null
    val id = row.deliveryId
    val timeline = query("SELECT snapshot FROM collab_progress WHERE delivery_id=? ORDER BY revision", id) { s ->
        buildList { while (s.step()) add(gatewayJson.parseToJsonElement(s.getText(0)).jsonObject) }
    }
    val refs = query("SELECT relay_id FROM collab_attachment WHERE delivery_id=?", id) { s ->
        buildJsonArray { while (s.step()) add(s.getText(0)) }
    }
    val aliases = row.start.aliases
    val workIds = query("""SELECT alias_value FROM report_alias WHERE realm='cloud' AND task_id=?
        AND alias_type='work_item_id' AND conflict_flag=0""", task) { s ->
        buildList { while (s.step()) add(s.getText(0)) }
    }
    var request = query("SELECT request_json FROM report_delivery WHERE delivery_id=?", id) {
        if (it.step() && !it.isNull(0)) gatewayJson.parseToJsonElement(it.getText(0)) else null
    }
    var raw = result(row)
    // Native settlements retain their canonical dialogue rows. Project only the permitted fields.
    if (row.resultRef?.startsWith("dialogue:") == true && item["prunedAtMs"] == JsonNull &&
        row.start.executor == "cloud" && actor == row.start.owner) {
        query("""SELECT json_extract(i.payload,'$.text'),json_extract(e.payload,'$.text'),
            json_extract(e.payload,'$.attachments'),json_extract(e.payload,'$.outcome'),json_extract(i.payload,'$.attachments')
            $dialogueSource""",
            row.resultRef.removePrefix("dialogue:"), actor, row.start.origin.anchorMessageId, actor) { s ->
            if (s.step()) {
                request = if (s.isNull(4)) JsonPrimitive(s.getText(0)) else buildJsonObject {
                    put("text", s.getText(0))
                    put("attachments", gatewayJson.parseToJsonElement(s.getText(4)))
                }
                raw = buildJsonObject {
                    put("text", s.getText(1))
                    if (!s.isNull(2)) put("attachments", gatewayJson.parseToJsonElement(s.getText(2)))
                    if (!s.isNull(3)) put("outcome", s.getText(3))
                }
            }
        }
    }
    val branches = workIds.ifEmpty { listOf<String?>(aliases.workItemId) }.map { work ->
        val branchTimeline = timeline.filter {
            it["workItemId"]?.jsonPrimitive?.contentOrNull.let { key -> key == null || key == work }
        }
        buildJsonObject {
            put("workItemId", work)
            put("callId", aliases.callId)
            put("roundtripId", aliases.roundtripId)
            put("sourceDeviceId", row.start.origin.deviceId)
            put("executor", row.start.executor)
            put("request", request ?: JsonNull)
            put("timeline", JsonArray(branchTimeline))
            put("approvalStatus", item.getValue("approvalStatus"))
            put("resultVersion", row.start.resultVersion)
            put("deliveryMode", row.start.deliveryMode)
            if (work == timeline.lastOrNull()?.get("workItemId")?.jsonPrimitive?.contentOrNull || workIds.size <= 1) {
                put("result", raw ?: JsonNull)
                put("attachmentRefs", refs)
            }
        }
    }
    JsonObject(item + ("branches" to JsonArray(branches)))
}

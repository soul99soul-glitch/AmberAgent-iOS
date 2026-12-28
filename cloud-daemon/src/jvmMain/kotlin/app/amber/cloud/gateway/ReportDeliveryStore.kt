package app.amber.cloud.gateway

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import androidx.sqlite.execSQL
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong

internal const val COLLAB_DELIVERY = "collab_delivery_v1"

internal object DeliveryCounts {
    private val counts = listOf("execute_start", "report_start", "delivery_commit", "final_visible_insert",
        "duplicate_suppressed", "stale_claim_rejected", "sync_export", "memory_source", "speak")
        .associateWith { AtomicLong() }
    fun add(name: String, count: Long = 1) { counts.getValue(name).addAndGet(count) }
    fun snapshot() = counts.mapValues { it.value.get() }
}

@Serializable
data class ReportOrigin(
    val deviceId: String, val conversationId: String, val anchorMessageId: String? = null,
    val runId: String? = null, val originLedgerId: String? = null,
)

@Serializable
data class ReportAliases(
    val requestId: String? = null, val workItemId: String? = null, val callId: String? = null,
    val roundtripId: String? = null, val runId: String? = null, val handoffId: String? = null,
    val originLedgerId: String? = null,
)

@Serializable
data class ReportStart(
    val taskId: String, val eventId: String, val origin: ReportOrigin, val executor: String,
    val deliveryMode: String = "raw", val aliases: ReportAliases = ReportAliases(),
    val realm: String = "cloud", val owner: String = origin.deviceId, val scope: String = "collaboration",
    val messageKind: String = "execute", val resultVersion: Int = 1, val revision: Long = 0,
    val createdAtMs: Long? = null,
) {
    fun valid(actor: String, target: String?, conversation: String?) =
        realm == "cloud" && owner == actor && origin.deviceId == actor && origin.conversationId == conversation &&
            taskId == taskId.trim() && executor == target && actor != target && scope == "collaboration" && messageKind == "execute" &&
            resultVersion == 1 && revision in 0..9_007_199_254_740_991L && deliveryMode in setOf("raw", "silent", "summary") &&
            listOfNotNull(taskId, eventId, conversation, target, origin.anchorMessageId, origin.runId,
                origin.originLedgerId, aliases.requestId).all { it.isNotBlank() && it.length <= 256 && it.none(Char::isISOControl) }
}

@Serializable
internal data class ReportCommand(
    val taskId: String, val resultVersion: Int, val deliveryId: String, val claimEpoch: Long,
    val claimRequestId: String? = null, val answerRef: String? = null, val realm: String = "cloud",
    val deliveryMode: String? = null,
)

internal data class ReportRecord(
    val start: ReportStart, val negotiated: Boolean, val deliveryId: String, val state: String,
    val claimEpoch: Long, val claimRequestId: String?, val leaseUntilMs: Long?, val resultRef: String?,
    val answerRef: String?, val resultEventId: String?, val committedAtMs: Long?, val ackedAtMs: Long?,
    val resultRevision: Long?, val createdAtMs: Long, val summaryFailed: Boolean = false,
) {
    val detailOnly get() = negotiated && start.deliveryMode != "raw"

    fun envelope(kind: String = when {
        resultRef == null -> "execute"
        start.deliveryMode == "silent" -> "receipt"
        committedAtMs != null && start.deliveryMode == "summary" -> "final"
        else -> "raw_result"
    }): JsonObject = buildJsonObject {
        gatewayJson.encodeToJsonElement(start).jsonObject.forEach { (key, value) -> put(key, value) }
        put("messageKind", kind)
        if (kind != "execute") resultRevision?.let { put("revision", it) }
        if (kind == "raw_result") resultEventId?.let { put("eventId", it) }
        if (kind == "final") put("eventId", "final:$deliveryId")
        if (kind == "receipt") put("eventId", "receipt:$deliveryId")
        put("deliveryId", deliveryId)
        put("state", state)
        if (start.deliveryMode == "summary") put("summaryFailed", summaryFailed)
        put("claimEpoch", claimEpoch)
        claimRequestId?.let { put("claimRequestId", it) }
        leaseUntilMs?.let { put("leaseUntilMs", it) }
        resultRef?.let { put("resultRef", it) }
        answerRef?.let { put("answerRef", it) }
        committedAtMs?.let { put("committedAtMs", it) }
        ackedAtMs?.let { put("ackedAtMs", it) }
    }
}

internal class ReportConflict : IllegalArgumentException("delivery_conflict")

/** Uses the owning store's connection and lock. Admission and sealing run inside the task/event write. */
internal class ReportDeliveryStore(private val db: SQLiteConnection, private val lock: Any) {
    private val bodyDays = System.getenv("AMBER_COLLAB_BODY_DAYS")?.toLongOrNull()?.coerceIn(1, 36500) ?: 30L
    val historyMs = maxOf(90L, bodyDays + 1, System.getenv("AMBER_COLLAB_HISTORY_DAYS")?.toLongOrNull()
        ?.coerceIn(1, 36501) ?: 90L) * 86_400_000L
    val bodyMs = bodyDays * 86_400_000L

    init {
        db.execSQL("""CREATE TABLE IF NOT EXISTS report_delivery(
            realm TEXT NOT NULL, task_id TEXT NOT NULL, result_version INTEGER NOT NULL,
            delivery_id TEXT NOT NULL UNIQUE, owner_device_id TEXT NOT NULL, target_conversation_id TEXT NOT NULL,
            anchor_message_id TEXT, origin_ledger_id TEXT, delivery_mode TEXT NOT NULL,
            claim_epoch INTEGER NOT NULL DEFAULT 0, claim_request_id TEXT, lease_until_ms INTEGER,
            state TEXT NOT NULL, result_ref TEXT, answer_ref TEXT, committed_at_ms INTEGER, acked_at_ms INTEGER,
            created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, start_json TEXT NOT NULL,
            negotiated INTEGER NOT NULL, result_event_id TEXT, result_json TEXT, result_revision INTEGER,
            PRIMARY KEY(realm,task_id,result_version))""")
        val columns = db.prepare("PRAGMA table_info(report_delivery)").use { row ->
            buildSet { while (row.step()) add(row.getText(1)) }
        }
        if ("result_revision" !in columns) db.execSQL("ALTER TABLE report_delivery ADD COLUMN result_revision INTEGER")
        db.execSQL("CREATE INDEX IF NOT EXISTS report_result_ref ON report_delivery(result_ref)")
        db.execSQL("""CREATE TABLE IF NOT EXISTS report_event(
            realm TEXT NOT NULL, event_id TEXT NOT NULL, delivery_id TEXT NOT NULL, kind TEXT NOT NULL,
            PRIMARY KEY(realm,event_id))""")
        db.execSQL("""CREATE TABLE IF NOT EXISTS report_alias(
            realm TEXT NOT NULL, alias_type TEXT NOT NULL, alias_value TEXT NOT NULL, task_id TEXT NOT NULL,
            conflict_flag INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(realm,alias_type,alias_value))""")
        db.execSQL("""CREATE TABLE IF NOT EXISTS report_claim(
            delivery_id TEXT NOT NULL, request_id TEXT NOT NULL, epoch INTEGER NOT NULL,
            PRIMARY KEY(delivery_id,request_id))""")
        db.execSQL("""CREATE TABLE IF NOT EXISTS report_rejection(
            actor TEXT NOT NULL, operation TEXT NOT NULL, task_id TEXT NOT NULL, reason TEXT NOT NULL,
            PRIMARY KEY(actor,operation,task_id))""")
        transaction { initCenter(db) }
    }

    internal fun <T> query(sql: String, vararg args: Any?, block: (SQLiteStatement) -> T): T =
        db.prepare(sql).use { stmt ->
            args.forEachIndexed { index, arg ->
                when (arg) {
                    null -> stmt.bindNull(index + 1)
                    is Number -> stmt.bindLong(index + 1, arg.toLong())
                    is String -> stmt.bindText(index + 1, arg)
                    else -> error("unsupported binding")
                }
            }
            block(stmt)
        }

    internal fun write(sql: String, vararg args: Any?): Boolean {
        query(sql, *args) { it.step() }
        return query("SELECT changes()") { it.step() && it.getLong(0) == 1L }
    }

    // A retry without the unsupported fields cannot silently turn into a legacy execution.
    fun rejection(actor: String, operation: String, task: String, reason: String?): String? = synchronized(lock) {
        if (reason != null) write("INSERT OR IGNORE INTO report_rejection VALUES(?,?,?,?)", actor, operation, task, reason)
        reason ?: query("SELECT reason FROM report_rejection WHERE actor=? AND operation=? AND task_id=?",
            actor, operation, task) { if (it.step()) it.getText(0) else null }
    }

    fun protectsRelay(meta: RelayItemMetadata): Boolean = synchronized(lock) {
        query("""SELECT 1 FROM collab_attachment a JOIN report_delivery d USING(delivery_id)
            WHERE a.relay_id=? AND ? IN (d.owner_device_id,json_extract(d.start_json,'$.executor')) LIMIT 1""",
            meta.id, meta.sourceDeviceId) { it.step() }
    }

    fun <T> transaction(block: () -> T): T = transact("BEGIN IMMEDIATE", block)

    fun <T> snapshot(block: () -> T): T = transact("BEGIN", block)

    private fun <T> transact(begin: String, block: () -> T): T = synchronized(lock) {
        db.execSQL(begin)
        try {
            val result = block()
            db.execSQL("COMMIT")
            result
        } catch (t: Throwable) {
            db.execSQL("ROLLBACK")
            throw t
        }
    }

    fun read(taskId: String, version: Int = 1): ReportRecord? = synchronized(lock) {
        query("""SELECT start_json,negotiated,delivery_id,state,claim_epoch,claim_request_id,lease_until_ms,
            result_ref,answer_ref,result_event_id,committed_at_ms,acked_at_ms,result_revision,created_at_ms,summary_failed FROM report_delivery
            WHERE realm='cloud' AND task_id=? AND result_version=?""", taskId, version) { row ->
            fun text(i: Int) = if (row.isNull(i)) null else row.getText(i)
            fun time(i: Int) = if (row.isNull(i)) null else row.getLong(i)
            if (!row.step()) null else ReportRecord(gatewayJson.decodeFromString(row.getText(0)), row.getLong(1) == 1L,
                row.getText(2), row.getText(3), row.getLong(4), text(5), time(6), text(7), text(8), text(9), time(10), time(11), time(12),
                row.getLong(13), row.getLong(14) == 1L)
        }
    }

    fun nativeResult(eventId: String): ReportRecord? = synchronized(lock) {
        query("""SELECT delivery_id FROM report_delivery WHERE realm='cloud' AND result_ref=?
            AND json_extract(start_json,'$.executor')='cloud'""", "dialogue:$eventId") {
            if (it.step()) readById(it.getText(0)) else null
        }
    }

    // Only for server-generated IDs, under the admission/sealing write transaction.
    // Explicit executor event IDs still conflict if they belong to another delivery.
    fun generatedEventId(preferred: String): String =
        if (query("SELECT 1 FROM report_event WHERE realm='cloud' AND event_id=?", preferred) { it.step() })
            "event:${UUID.randomUUID()}" else preferred

    fun readById(id: String): ReportRecord? = synchronized(lock) {
        query("SELECT task_id,result_version FROM report_delivery WHERE realm='cloud' AND delivery_id=?", id) {
            if (it.step()) read(it.getText(0), it.getLong(1).toInt()) else null
        }
    }

    fun result(record: ReportRecord): JsonElement? = synchronized(lock) {
        if (record.resultRef == null) return null
        query("SELECT result_json FROM report_delivery WHERE delivery_id=?", record.deliveryId) {
            if (it.step() && !it.isNull(0)) gatewayJson.parseToJsonElement(it.getText(0)) else null
        }
    }

    private fun event(id: String, delivery: String, kind: String) {
        if (!write("INSERT INTO report_event VALUES('cloud',?,?,?) ON CONFLICT DO NOTHING", id, delivery, kind) &&
            !query("SELECT 1 FROM report_event WHERE realm='cloud' AND event_id=? AND delivery_id=? AND kind=?",
                id, delivery, kind) { it.step() }) throw ReportConflict()
    }

    fun alias(type: String, value: String?, taskId: String) {
        if (value.isNullOrBlank()) return
        write("""INSERT INTO report_alias(realm,alias_type,alias_value,task_id) VALUES('cloud',?,?,?)
            ON CONFLICT(realm,alias_type,alias_value) DO UPDATE SET conflict_flag=1
            WHERE task_id<>excluded.task_id""", type, value, taskId)
    }

    fun resolve(type: String, value: String): String? = synchronized(lock) {
        query("""SELECT task_id FROM report_alias WHERE realm='cloud' AND alias_type=? AND alias_value=?
            AND conflict_flag=0""", type, value) { if (it.step()) it.getText(0) else null }
    }

    fun register(start: ReportStart, negotiated: Boolean, now: Long): ReportRecord {
        if (start.deliveryMode !in setOf("raw", "summary", "silent") || start.resultVersion != 1 ||
            !negotiated && start.deliveryMode != "raw") throw ReportConflict()
        val previous = read(start.taskId, start.resultVersion)
        if (previous != null) {
            if (negotiated && previous.start != start) throw ReportConflict()
            if (previous.start.origin != start.origin || previous.start.executor != start.executor ||
                previous.start.deliveryMode != start.deliveryMode || previous.negotiated != negotiated) throw ReportConflict()
            return previous
        }
        if (start.createdAtMs != null && start.createdAtMs < now - historyMs) throw ReportConflict()
        val id = UUID.randomUUID().toString()
        write("""INSERT INTO report_delivery(realm,task_id,result_version,delivery_id,owner_device_id,
            target_conversation_id,anchor_message_id,origin_ledger_id,delivery_mode,state,created_at_ms,
            updated_at_ms,start_json,negotiated) VALUES('cloud',?,?,?,?,?,?,?,?,'waiting',?,?,?,?)""",
            start.taskId, start.resultVersion, id, start.owner, start.origin.conversationId, start.origin.anchorMessageId,
            start.origin.originLedgerId, start.deliveryMode, now, now, gatewayJson.encodeToString(start), if (negotiated) 1 else 0)
        event(start.eventId, id, "execute")
        with(start.aliases) {
            alias("roundtrip_id", roundtripId, start.taskId)
            alias("call_id", callId, start.taskId)
            alias("work_item_id", workItemId, start.taskId)
            alias("handoff_id", handoffId, start.taskId)
            if (start.executor != "cloud") alias("request_id", requestId, start.taskId)
        }
        return checkNotNull(read(start.taskId, start.resultVersion))
    }

    /** Only a complete, validated result can move waiting to ready. Progress and transport ACKs cannot. */
    fun seal(
        record: ReportRecord, eventId: String, ref: String, payload: JsonElement?, now: Long,
        revision: Long = record.start.revision,
    ): Boolean {
        if (record.state != "waiting") {
            DeliveryCounts.add("duplicate_suppressed")
            return false
        }
        event(eventId, record.deliveryId, "raw_result")
        if (!write("""UPDATE report_delivery SET state='ready', result_ref=?, result_json=?, result_event_id=?,
            result_revision=?, updated_at_ms=? WHERE delivery_id=? AND state='waiting'""", ref,
            if (record.negotiated) payload?.toString() else null, eventId, revision, now, record.deliveryId)) {
            DeliveryCounts.add("duplicate_suppressed")
            return false
        }
        if (record.negotiated && payload != null) recordAttachments(record.deliveryId, payload)
        if (record.start.deliveryMode != "summary") {
            check(write("""UPDATE report_delivery SET state='committed',committed_at_ms=?,
                answer_ref=CASE WHEN delivery_mode='raw' THEN result_ref END WHERE delivery_id=? AND state='ready'""",
                now, record.deliveryId))
            DeliveryCounts.add("delivery_commit")
        }
        return true
    }

    fun transition(actor: String, action: String, command: ReportCommand, clock: () -> Long): ReportRecord = transaction {
        val now = clock()
        val row = read(command.taskId, command.resultVersion) ?: throw ReportConflict()
        if (!row.negotiated || actor != row.start.owner || command.realm != "cloud" ||
            command.deliveryId != row.deliveryId || command.claimEpoch < 0 ||
            command.deliveryMode != null && command.deliveryMode != row.start.deliveryMode) throw ReportConflict()
        val request = command.claimRequestId
        val epoch = command.claimEpoch
        val id = row.deliveryId
        val terminal = row.state in setOf("committed", "projected", "acked")
        fun reject(): Nothing {
            DeliveryCounts.add("stale_claim_rejected")
            throw ReportConflict()
        }
        if (action == "project" || action == "ack") {
            if (!terminal || epoch != row.claimEpoch || action == "ack" && row.state == "committed") reject()
            if (action == "project") write("""UPDATE report_delivery SET state='projected',updated_at_ms=?
                WHERE delivery_id=? AND state='committed'""", now, id)
            else write("""UPDATE report_delivery SET state='acked',updated_at_ms=?,acked_at_ms=?
                WHERE delivery_id=? AND state='projected'""", now, now, id)
        } else {
            if (request.isNullOrBlank() || request.length > 256 || row.start.deliveryMode != "summary") reject()
            if (action == "claim") {
                if (request == row.claimRequestId) {
                    if (epoch != row.claimEpoch - 1) reject()
                    return@transaction row
                }
                if (query("SELECT 1 FROM report_claim WHERE delivery_id=? AND request_id=?", id, request) { it.step() }) reject()
                if (!write("""UPDATE report_delivery SET claim_epoch=claim_epoch+1,claim_request_id=?,
                    lease_until_ms=?,state='claimed',summary_failed=0,updated_at_ms=? WHERE realm=? AND task_id=? AND result_version=?
                    AND owner_device_id=? AND claim_epoch=? AND state!='committed'
                    AND (state='ready' OR (state IN ('claimed','prepared') AND lease_until_ms<=?))""",
                    request, now + LEASE_MS, now, command.realm, command.taskId, command.resultVersion, actor, epoch, now)) reject()
                write("INSERT INTO report_claim VALUES(?,?,?)", id, request, epoch + 1)
                if (row.answerRef == null) DeliveryCounts.add("report_start")
            } else {
                if (action == "fail" && row.state == "ready" && row.summaryFailed && epoch == row.claimEpoch &&
                    query("SELECT 1 FROM report_claim WHERE delivery_id=? AND request_id=? AND epoch=?",
                        id, request, epoch) { it.step() }) return@transaction row
                if (request != row.claimRequestId || epoch != row.claimEpoch) reject()
                if (action == "prepare" && row.answerRef != null && row.answerRef != command.answerRef) reject()
                if (action == "commit" && command.answerRef != null && row.answerRef != command.answerRef) reject()
                if (terminal && action in setOf("prepare", "commit")) return@transaction row
                if ((row.leaseUntilMs ?: 0) <= now) reject()
                when (action) {
                    "fail" -> {
                        if (row.state != "claimed") reject()
                        write("""UPDATE report_delivery SET state='ready',summary_failed=1,lease_until_ms=NULL,
                            claim_request_id=NULL,updated_at_ms=? WHERE delivery_id=?""", now, id)
                    }
                    "renew" -> write("UPDATE report_delivery SET lease_until_ms=?,updated_at_ms=? WHERE delivery_id=?",
                        now + LEASE_MS, now, id)
                    "prepare" -> {
                        val answer = command.answerRef
                        if (answer.isNullOrBlank() || answer.length > 512 || row.answerRef != null && row.answerRef != answer) reject()
                        write("UPDATE report_delivery SET state='prepared',answer_ref=?,updated_at_ms=? WHERE delivery_id=?",
                            answer, now, id)
                    }
                    "commit" -> {
                        if (!write("""UPDATE report_delivery SET state='committed',committed_at_ms=?,updated_at_ms=?,
                            lease_until_ms=NULL WHERE delivery_id=? AND state='prepared' AND answer_ref IS NOT NULL""", now, now, id)) reject()
                        DeliveryCounts.add("delivery_commit")
                    }
                    else -> reject()
                }
            }
        }
        checkNotNull(read(command.taskId, command.resultVersion))
    }

    companion object { const val LEASE_MS = 60_000L }
}

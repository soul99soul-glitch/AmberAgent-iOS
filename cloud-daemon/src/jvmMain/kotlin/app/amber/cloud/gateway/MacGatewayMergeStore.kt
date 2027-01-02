package app.amber.cloud.gateway

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import java.io.Closeable
import java.io.File
import java.util.UUID

@Serializable
data class DeviceApprovalReportRequest(
    val id: String = "",
    val kind: String = "tool_approval",
    val conversationId: String? = null,
    val workItemId: String? = null,
    val toolCallId: String = "",
    val toolName: String = "",
    val detail: String = "",
    val riskLevel: String = "L2",
    val highRisk: Boolean = false,
    val requiresLocalApproval: Boolean = false,
    val targetSummary: String? = null,
    val diffPreview: String? = null,
    val question: String? = null,
    val options: List<String>? = null,
    val callId: String? = null,
    val roundtripId: String? = null,
    val originConversationId: String? = null,
    val runId: String? = null,
)

@Serializable
data class DeviceApprovalReportResponse(
    val id: String,
    val status: String,
    val createdAtMs: Long,
)

data class StoredDeviceApproval(
    val id: String,
    val ownerDeviceId: String,
    val ownerPlatform: String,
    val kind: String,
    val conversationId: String?,
    val workItemId: String?,
    val toolCallId: String,
    val toolName: String,
    val detail: String,
    val riskLevel: String,
    val highRisk: Boolean,
    val requiresLocalApproval: Boolean,
    val targetSummary: String?,
    val diffPreview: String?,
    val question: String?,
    val options: List<String>?,
    val status: String,
    val actorDeviceId: String?,
    val answer: String?,
    val reason: String?,
    val createdAtMs: Long,
    val resolvedAtMs: Long?,
    val callId: String? = null,
    val roundtripId: String? = null,
    val originDeviceId: String? = null,
    val originConversationId: String? = null,
    val runId: String? = null,
    val actorPlatform: String? = null,
    val remoteDecision: Boolean = false,
    val foregroundVerified: Boolean = false,
) {
    fun toPendingApprovalItem(): PendingApprovalItem = PendingApprovalItem(
        id = id,
        kind = kind,
        sessionId = "device:$ownerDeviceId:$id",
        conversationId = conversationId,
        workItemId = workItemId,
        toolCallId = toolCallId,
        toolName = toolName,
        detail = detail,
        highRisk = highRisk,
        riskLevel = riskLevel,
        requiresLocalApproval = requiresLocalApproval,
        sourceDeviceId = ownerDeviceId,
        sourcePlatform = ownerPlatform,
        callId = callId,
        roundtripId = roundtripId,
        originDeviceId = originDeviceId,
        originConversationId = originConversationId,
        runId = runId,
        question = question,
        options = options,
        createdAtMs = createdAtMs,
        expiresAtMs = null,
    )
}

@Serializable
data class DeviceTasksSnapshotRequest(
    val schedules: List<ScheduleSummaryDto> = emptyList(),
    val runs: List<BoardItemDto> = emptyList(),
    val sampledAtMs: Long = 0L,
)

@Serializable
data class DeviceTasksSnapshotResponse(
    val accepted: Boolean = true,
    val updatedAtMs: Long,
)

@Serializable
data class DeviceExternalSessionsRequest(
    val sessions: List<SessionDto> = emptyList(),
)

@Serializable
data class DeviceExternalSessionsResponse(
    val accepted: Boolean = true,
    val count: Int,
)

/**
 * Persistent SQLite store in `$AMBER_DATA_DIR/orchestration.db` for Phase 2 Section C (Mac Gateway Merge):
 * - `device_approvals`
 * - `device_task_snapshots`
 * - `device_external_sessions`
 *
 * Strictly incremental DDL (`CREATE TABLE IF NOT EXISTS`), safe to roll back by reverting the JAR.
 */
class MacGatewayMergeStore(
    dataDir: File,
) : Closeable {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val lock = Any()
    private val dbFile = File(dataDir, "orchestration.db")
    private val connection: SQLiteConnection
    internal val reports: ReportDeliveryStore

    init {
        dataDir.mkdirs()
        connection = BundledSQLiteDriver().open(dbFile.absolutePath)
        initSchema()
        reports = ReportDeliveryStore(connection, lock)
        // Transport ACKs remain independent from visible delivery acknowledgements.
        reports.transaction {
            connection.prepare("""SELECT task_json,result_json FROM cross_device_tasks t
                WHERE json_extract(task_json,'$.snapshot.conversationId') IS NOT NULL
                AND (json_extract(task_json,'$.tool') IS NULL OR json_extract(task_json,'$.tool')='mac_run_task')
                AND NOT EXISTS (SELECT 1 FROM report_delivery d WHERE d.realm='cloud'
                AND d.task_id=t.task_id AND d.result_version=1)""").use { row ->
                while (row.step()) {
                    val task = json.decodeFromString<StoredTask>(row.getText(0))
                    recordReport(task, if (row.isNull(1)) null else json.parseToJsonElement(row.getText(1)))
                }
            }
        }
    }

    private fun initSchema() = synchronized(lock) {
        connection.execSQL("PRAGMA journal_mode = WAL")
        connection.execSQL("PRAGMA synchronous = NORMAL")
        connection.execSQL("PRAGMA busy_timeout = 5000")
        // A timed-out silent RPC may have run. Never recycle its key when receipts expire.
        connection.execSQL("""CREATE TABLE IF NOT EXISTS autonomy_claim(
            work_key TEXT PRIMARY KEY, call_id TEXT NOT NULL UNIQUE)""")
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS device_approvals (
                id TEXT PRIMARY KEY,
                owner_device_id TEXT NOT NULL,
                owner_platform TEXT NOT NULL,
                kind TEXT NOT NULL,
                conversation_id TEXT NULL,
                work_item_id TEXT NULL,
                tool_call_id TEXT NOT NULL,
                tool_name TEXT NOT NULL,
                detail TEXT NOT NULL,
                risk_level TEXT NOT NULL,
                high_risk INTEGER NOT NULL,
                requires_local_approval INTEGER NOT NULL,
                target_summary TEXT NULL,
                diff_preview TEXT NULL,
                question TEXT NULL,
                options_json TEXT NULL,
                status TEXT NOT NULL,
                actor_device_id TEXT NULL,
                answer TEXT NULL,
                reason TEXT NULL,
                created_at_ms INTEGER NOT NULL,
                resolved_at_ms INTEGER NULL
            )
            """.trimIndent(),
        )
        val columns = connection.prepare("PRAGMA table_info(device_approvals)").use { stmt ->
            buildSet { while (stmt.step()) add(stmt.getText(1)) }
        }
        for (name in listOf("call_id", "roundtrip_id", "origin_device_id", "origin_conversation_id", "run_id", "actor_platform",
            "remote_decision", "foreground_verified")) {
            val type = if (name == "remote_decision" || name == "foreground_verified") "INTEGER NOT NULL DEFAULT 0" else "TEXT"
            if (name !in columns) connection.execSQL("ALTER TABLE device_approvals ADD COLUMN $name $type")
        }
        connection.execSQL("""
            CREATE TABLE IF NOT EXISTS cross_device_tasks (
                task_id TEXT PRIMARY KEY, origin_id TEXT NOT NULL, task_json TEXT NOT NULL,
                settled_ms INTEGER, result_json TEXT, return_acked INTEGER NOT NULL DEFAULT 0
            )
        """.trimIndent())
        if (!connection.prepare("SELECT 1 FROM pragma_table_info('cross_device_tasks') WHERE name='request_acked'")
                .use { it.step() }) {
            connection.execSQL("ALTER TABLE cross_device_tasks ADD COLUMN request_acked INTEGER NOT NULL DEFAULT 0")
        }
        connection.execSQL("CREATE INDEX IF NOT EXISTS idx_cross_device_settled ON cross_device_tasks(settled_ms)")
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_device_approvals_status ON device_approvals(status, created_at_ms)",
        )
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_device_approvals_owner ON device_approvals(owner_device_id, status)",
        )
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS device_task_snapshots (
                device_id TEXT PRIMARY KEY,
                device_name TEXT NOT NULL,
                platform TEXT NOT NULL,
                schedules_json TEXT NOT NULL,
                runs_json TEXT NOT NULL,
                sampled_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS device_external_sessions (
                device_id TEXT NOT NULL,
                session_key TEXT NOT NULL,
                agent TEXT NOT NULL,
                subject TEXT NOT NULL,
                summary TEXT NULL,
                state TEXT NOT NULL,
                wait_reason TEXT NULL,
                abnormal INTEGER NOT NULL,
                monitored INTEGER NOT NULL,
                updated_at REAL NOT NULL,
                recorded_at_ms INTEGER NOT NULL,
                PRIMARY KEY (device_id, session_key)
            )
            """.trimIndent(),
        )
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_device_external_sessions_state ON device_external_sessions(state, updated_at)",
        )
    }

    internal fun reportDeviceApproval(
        device: PairedDevice,
        request: DeviceApprovalReportRequest,
        nowMs: Long,
        task: TaskSnapshot? = null,
    ): Result<StoredDeviceApproval> {
        val kind = request.kind.trim().lowercase().ifEmpty { "tool_approval" }
        if (kind != "tool_approval" && kind != "ask_user") {
            return Result.failure(IllegalArgumentException("invalid_approval_kind"))
        }
        val cleanId = request.id.trim().takeIf { it.isNotEmpty() }
            ?: "dev_apr_${UUID.randomUUID().toString().lowercase().take(16)}"
        if (cleanId.length > 256 || cleanId.any(Char::isISOControl)) {
            return Result.failure(IllegalArgumentException("invalid_approval_id"))
        }
        val toolCallId = request.toolCallId.trim().takeIf { it.isNotEmpty() }
            ?: if (kind == "ask_user") cleanId else return Result.failure(IllegalArgumentException("missing_tool_call_id"))
        if (toolCallId.length > 128 || toolCallId.any(Char::isISOControl)) {
            return Result.failure(IllegalArgumentException("invalid_tool_call_id"))
        }
        val toolName = request.toolName.trim().takeIf { it.isNotEmpty() }
            ?: if (kind == "ask_user") "ask_user" else return Result.failure(IllegalArgumentException("missing_tool_name"))
        val riskLevel = request.riskLevel.trim().uppercase().takeIf { it in VALID_RISK_LEVELS }
            ?: if (request.highRisk) "L3" else "L2"
        val highRisk = request.highRisk || riskLevel == "L3"
        val detail = CredentialRedactor.redact(request.detail).trim().take(600)
        val question = request.question?.let { CredentialRedactor.redact(it).trim().take(600) }?.takeIf { it.isNotEmpty() }
        if (kind == "ask_user" && question == null && detail.isEmpty()) {
            return Result.failure(IllegalArgumentException("empty_question"))
        }
        val effectiveDetail = detail.ifEmpty { question ?: toolName }
        val targetSummary = request.targetSummary?.let { CredentialRedactor.redact(it).trim().take(240) }?.takeIf { it.isNotEmpty() }
        val diffPreview = request.diffPreview?.let { CredentialRedactor.redact(it).trim().take(1_000) }?.takeIf { it.isNotEmpty() }
        val options = request.options?.map { CredentialRedactor.redact(it).trim().take(120) }?.filter { it.isNotEmpty() }?.take(8)
        val conversationId = task?.conversationId ?: request.conversationId?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
        val runId = request.runId?.trim()?.takeIf { it.isNotEmpty() && it.length <= 256 && it.none(Char::isISOControl) }
        if (request.runId != null && runId == null) return Result.failure(IllegalArgumentException("invalid_run_id"))
        val originConversationId = if (task != null) task.conversationId else request.originConversationId
            ?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
        val workItemId = task?.workItemId ?: request.workItemId?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
        val ownerPlatform = device.platform.trim().lowercase().ifEmpty { "macos" }

        val stored = synchronized(lock) {
            val existing = getDeviceApprovalLocked(cleanId)
            if (existing != null && (existing.ownerDeviceId != device.id || existing.toolCallId != toolCallId ||
                    existing.runId != runId || existing.callId != task?.callId || existing.roundtripId != task?.roundtripId)) {
                return Result.failure(IllegalStateException("approval_id_conflict"))
            }
            if (existing != null && existing.status != STATUS_PENDING) {
                return Result.success(existing)
            }
            val createdAt = existing?.createdAtMs ?: nowMs
            val optionsJson = options?.let { json.encodeToString(ListSerializer(String.serializer()), it) }
            connection.prepare(
                """
                INSERT OR REPLACE INTO device_approvals (
                    id, owner_device_id, owner_platform, kind, conversation_id, work_item_id,
                    tool_call_id, tool_name, detail, risk_level, high_risk, requires_local_approval,
                    target_summary, diff_preview, question, options_json, status,
                    actor_device_id, answer, reason, created_at_ms, resolved_at_ms,
                   call_id, roundtrip_id, origin_device_id, origin_conversation_id, run_id, actor_platform, remote_decision, foreground_verified
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, NULL, ?, ?, ?, ?, ?, NULL, 0, 0)
                """.trimIndent(),
            ).use { stmt ->
                stmt.bindText(1, cleanId)
                stmt.bindText(2, device.id)
                stmt.bindText(3, ownerPlatform)
                stmt.bindText(4, kind)
                if (conversationId != null) stmt.bindText(5, conversationId) else stmt.bindNull(5)
                if (workItemId != null) stmt.bindText(6, workItemId) else stmt.bindNull(6)
                stmt.bindText(7, toolCallId)
                stmt.bindText(8, toolName.take(128))
                stmt.bindText(9, effectiveDetail)
                stmt.bindText(10, riskLevel)
                stmt.bindLong(11, if (highRisk) 1L else 0L)
                stmt.bindLong(12, if (request.requiresLocalApproval) 1L else 0L)
                if (targetSummary != null) stmt.bindText(13, targetSummary) else stmt.bindNull(13)
                if (diffPreview != null) stmt.bindText(14, diffPreview) else stmt.bindNull(14)
                if (question != null) stmt.bindText(15, question) else stmt.bindNull(15)
                if (optionsJson != null) stmt.bindText(16, optionsJson) else stmt.bindNull(16)
                stmt.bindText(17, STATUS_PENDING)
                stmt.bindLong(18, createdAt)
                listOf(task?.callId, task?.roundtripId, task?.originDeviceId, originConversationId, runId).forEachIndexed { i, value ->
                    if (value != null) stmt.bindText(19 + i, value) else stmt.bindNull(19 + i)
                }
                stmt.step()
            }
            requireNotNull(getDeviceApprovalLocked(cleanId))
        }
        return Result.success(stored)
    }

    fun getDeviceApproval(id: String): StoredDeviceApproval? = synchronized(lock) {
        getDeviceApprovalLocked(id.trim())
    }

    fun listPendingDeviceApprovals(pairedDeviceIds: Set<String>? = null): List<PendingApprovalItem> = synchronized(lock) {
        val out = ArrayList<PendingApprovalItem>()
        connection.prepare(
            """
            SELECT id, owner_device_id, owner_platform, kind, conversation_id, work_item_id,
                   tool_call_id, tool_name, detail, risk_level, high_risk, requires_local_approval,
                   target_summary, diff_preview, question, options_json, status,
                   actor_device_id, answer, reason, created_at_ms, resolved_at_ms,
                   call_id, roundtrip_id, origin_device_id, origin_conversation_id, run_id, actor_platform, remote_decision, foreground_verified
            FROM device_approvals
            WHERE status = ?
            ORDER BY created_at_ms DESC
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, STATUS_PENDING)
            while (stmt.step()) {
                val rec = readApprovalRow(stmt)
                if (pairedDeviceIds != null && rec.ownerDeviceId !in pairedDeviceIds) continue
                out.add(rec.toPendingApprovalItem())
            }
        }
        out
    }

    /**
     * Atomically resolves a pending device approval.
     * Returns Pair(record, alreadyResolved), or null if the approval does not exist.
     */
    fun resolveDeviceApproval(
        id: String,
        status: String,
        actorDeviceId: String,
        answer: String?,
        reason: String?,
        nowMs: Long,
        actorPlatform: String? = null,
        remoteDecision: Boolean = false,
        foregroundVerified: Boolean = false,
    ): Pair<StoredDeviceApproval, Boolean>? = synchronized(lock) {
        val existing = getDeviceApprovalLocked(id.trim()) ?: return@synchronized null
        if (existing.status != STATUS_PENDING) {
            return@synchronized existing to true
        }
        val cleanAnswer = answer?.let { CredentialRedactor.redact(it).trim().take(4_000) }?.takeIf { it.isNotEmpty() }
        val cleanReason = reason?.let { CredentialRedactor.redact(it).trim().take(500) }?.takeIf { it.isNotEmpty() }
        connection.prepare(
            """
            UPDATE device_approvals
            SET status = ?, actor_device_id = ?, answer = ?, reason = ?, resolved_at_ms = ?,
                actor_platform = ?, remote_decision = ?, foreground_verified = ?
            WHERE id = ? AND status = ?
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, status)
            stmt.bindText(2, actorDeviceId)
            if (cleanAnswer != null) stmt.bindText(3, cleanAnswer) else stmt.bindNull(3)
            if (cleanReason != null) stmt.bindText(4, cleanReason) else stmt.bindNull(4)
            stmt.bindLong(5, nowMs)
            if (actorPlatform != null) stmt.bindText(6, actorPlatform) else stmt.bindNull(6)
            stmt.bindLong(7, if (remoteDecision) 1 else 0)
            stmt.bindLong(8, if (foregroundVerified) 1 else 0)
            stmt.bindText(9, existing.id)
            stmt.bindText(10, STATUS_PENDING)
            stmt.step()
        }
        val updated = existing.copy(
            status = status,
            actorDeviceId = actorDeviceId,
            answer = cleanAnswer,
            reason = cleanReason,
            resolvedAtMs = nowMs,
            actorPlatform = actorPlatform, remoteDecision = remoteDecision, foregroundVerified = foregroundVerified,
        )
        updated to false
    }

    private fun recordReport(task: StoredTask, result: JsonElement?, request: JsonElement? = null) {
        val snap = task.snapshot
        val conversation = snap.conversationId ?: return
        if (task.tool != null && task.tool != "mac_run_task") return
        val start = task.report ?: ReportStart(snap.taskId, "execute:${snap.taskId}",
            ReportOrigin(snap.originDeviceId, conversation), snap.targetDeviceId,
            aliases = ReportAliases(callId = snap.callId, roundtripId = snap.roundtripId,
                handoffId = task.handoffId, workItemId = snap.workItemId))
        val record = reports.register(start, task.report != null, snap.startedAtMs)
        reports.alias("work_item_id", snap.workItemId, start.taskId)
        if (record.negotiated && record.state == "waiting") reports.recordProgress(record, snap, request)
        if (result == null) return
        val packetId = if (snap.roundtripId != null) json.decodeFromString<HandoffItem>(result.toString()).id else null
        reports.alias("handoff_id", packetId, start.taskId)
        reports.seal(record, task.resultEventId ?: packetId?.let { "handoff_created:$it" } ?: reports.generatedEventId("result:${snap.taskId}"),
            "task:${snap.taskId}", result, snap.serverTimeMs, snap.revision)
    }

    internal fun writeTask(task: StoredTask, result: JsonElement? = null, expired: Boolean = false,
        request: JsonElement? = null): List<StoredDeviceApproval> =
        reports.transaction {
            val snap = task.snapshot
            // Recheck admission under SQLite's write lock, including across gateway instances.
            if (task.report != null && snap.revision == task.report.revision && result == null && reports.read(snap.taskId) != null) {
                throw ReportConflict()
            }
            recordReport(task, result, request)
            connection.prepare("""
                INSERT INTO cross_device_tasks(task_id, origin_id, task_json, settled_ms, result_json)
                VALUES (?, ?, ?, ?, ?) ON CONFLICT(task_id) DO UPDATE SET task_json=excluded.task_json,
                    settled_ms=excluded.settled_ms, result_json=COALESCE(result_json,excluded.result_json)
                WHERE origin_id=excluded.origin_id AND settled_ms IS NULL
            """.trimIndent()).use { stmt ->
                stmt.bindText(1, snap.taskId)
                stmt.bindText(2, snap.originDeviceId)
                stmt.bindText(3, json.encodeToString(task))
                if (snap.status != "pending") stmt.bindLong(4, snap.serverTimeMs) else stmt.bindNull(4)
                if (result != null) stmt.bindText(5, result.toString()) else stmt.bindNull(5)
                stmt.step()
            }
            if (snap.finishedAtMs == null) return@transaction emptyList()
            val ids = connection.prepare("""
                SELECT id FROM device_approvals WHERE status = 'pending' AND owner_device_id = ?
                AND (call_id = ? OR roundtrip_id = ?)
            """.trimIndent()).use { stmt ->
                stmt.bindText(1, snap.targetDeviceId)
                stmt.bindText(2, snap.taskId)
                stmt.bindText(3, snap.taskId)
                buildList { while (stmt.step()) add(stmt.getText(0)) }
            }
            ids.mapNotNull { id ->
                resolveDeviceApproval(id, if (expired) "expired" else "cancelled", "cloud-daemon",
                    null, null, snap.serverTimeMs)?.first
            }
        }

    internal fun readTask(id: String, now: Long): StoredTask? = synchronized(lock) {
        connection.prepare("SELECT task_json FROM cross_device_tasks WHERE task_id = ? AND (settled_ms IS NULL OR settled_ms >= ?)").use {
            it.bindText(1, id)
            it.bindLong(2, now - TASK_RETENTION_MS)
            if (it.step()) json.decodeFromString<StoredTask>(it.getText(0)) else null
        }
    }

    internal fun readTasks(origin: String? = null, activeOnly: Boolean = false): List<StoredTask> = synchronized(lock) {
        val filter = if (activeOnly) "settled_ms IS NULL" else "origin_id = ?"
        connection.prepare("SELECT task_json FROM cross_device_tasks WHERE $filter ORDER BY settled_ms DESC").use { stmt ->
            if (!activeOnly) stmt.bindText(1, requireNotNull(origin))
            buildList { while (stmt.step()) add(json.decodeFromString<StoredTask>(stmt.getText(0))) }
        }
    }

    internal fun taskResult(id: String): JsonElement? = synchronized(lock) {
        connection.prepare("SELECT result_json FROM cross_device_tasks WHERE task_id = ?").use {
            it.bindText(1, id)
            if (it.step() && !it.isNull(0)) json.parseToJsonElement(it.getText(0)) else null
        }
    }

    /** A terminal progress frame or local timeout can precede the authoritative return body. */
    internal fun attachLateReturn(item: HandoffItem, eventId: String?): TaskSnapshot? = reports.transaction {
        val id = requireNotNull(item.roundtripId)
        val record = reports.read(id) ?: return@transaction null // Untracked legacy return.
        val start = record.start
        if (start.aliases.roundtripId != id || start.executor != item.sourceDeviceId ||
            start.owner != item.targetDeviceId || start.origin.conversationId != item.targetConversationId) throw ReportConflict()
        val task = readTask(id, item.createdAtMs)
        val previous = reports.query("""SELECT snapshot FROM collab_progress WHERE delivery_id=?
            ORDER BY revision DESC LIMIT 1""", record.deliveryId) {
            if (it.step()) taskJson.decodeFromString<TaskSnapshot>(it.getText(0)) else null
        } ?: task?.snapshot ?: TaskSnapshot(taskId = id, roundtripId = id, conversationId = start.origin.conversationId,
            originDeviceId = start.owner, targetDeviceId = start.executor, targetDeviceName = item.sourceDeviceName,
            startedAtMs = record.createdAtMs, revision = start.revision)
        val next = previous.advance(TaskProgress(item.phase ?: "completed"), item.createdAtMs)
        val result = json.parseToJsonElement(json.encodeToString(item))
        if (!reports.seal(record, eventId ?: "handoff_created:${item.id}", "task:$id",
                result, item.createdAtMs, next.revision)) return@transaction null
        reports.alias("handoff_id", item.id, id)
        if (record.negotiated) reports.recordProgress(record, next, null)
        if (task != null) reports.write("""UPDATE cross_device_tasks SET result_json=?,task_json=?
            WHERE task_id=? AND result_json IS NULL""", result.toString(), json.encodeToString(task.copy(snapshot = next)), id)
        next.takeIf { record.negotiated }
    }

    internal fun pendingRequests(now: Long): List<HandoffItem> = synchronized(lock) {
        reports.query("""SELECT d.request_json FROM cross_device_tasks t JOIN report_delivery d USING(task_id)
            WHERE d.realm='cloud' AND d.negotiated=1 AND t.settled_ms IS NULL AND t.request_acked=0
              AND d.phase='queued' AND d.state='waiting' AND json_extract(t.task_json,'$.deadlineMs')>?
              AND json_extract(t.task_json,'$.snapshot.roundtripId')=t.task_id
              AND json_extract(d.request_json,'$.kind')='continue' AND json_extract(d.request_json,'$.expiresAtMs')>?
            ORDER BY d.created_at_ms DESC LIMIT ?""", now, now, HandoffStore.MAX_ITEMS) { row ->
            buildList { while (row.step()) add(taskJson.decodeFromString<HandoffItem>(row.getText(0))) }
        }
    }

    internal fun acknowledgeRequest(roundtripId: String, handoffId: String) = synchronized(lock) {
        reports.write("""UPDATE cross_device_tasks SET request_acked=1 WHERE task_id=?
            AND json_extract(task_json,'$.handoffId')=?""", roundtripId, handoffId)
    }

    internal fun pendingReturns(now: Long): List<HandoffItem> = synchronized(lock) {
        connection.prepare("""
            SELECT result_json FROM cross_device_tasks WHERE settled_ms >= ? AND return_acked = 0
                AND result_json IS NOT NULL AND json_extract(task_json, '$.snapshot.roundtripId') IS NOT NULL
                AND COALESCE(json_extract(task_json,'$.report.deliveryMode'),'raw')='raw'
            ORDER BY settled_ms DESC LIMIT ?
        """.trimIndent()).use { stmt ->
            stmt.bindLong(1, now - TASK_RETENTION_MS)
            stmt.bindLong(2, HandoffStore.MAX_ITEMS.toLong())
            buildList { while (stmt.step()) add(json.decodeFromString<HandoffItem>(stmt.getText(0))) }
        }
    }

    internal fun acknowledgeReturn(roundtripId: String, handoffId: String) = synchronized(lock) {
        connection.prepare("""
            UPDATE cross_device_tasks SET return_acked = 1 WHERE task_id = ? AND json_extract(result_json, '$.id') = ?
        """.trimIndent()).use {
            it.bindText(1, roundtripId)
            it.bindText(2, handoffId)
            it.step()
        }
    }

    internal fun receipts(origin: String, since: Long, now: Long): List<ClientDeviceCallResponse> = synchronized(lock) {
        connection.prepare("""
            SELECT result_json FROM cross_device_tasks WHERE origin_id = ? AND settled_ms > ?
                AND result_json IS NOT NULL AND json_extract(task_json, '$.snapshot.callId') IS NOT NULL
                AND (settled_ms > ? OR json_extract(task_json, '$.tool') NOT IN (?, ?, ?))
            ORDER BY settled_ms DESC
        """.trimIndent()).use { stmt ->
            stmt.bindText(1, origin)
            stmt.bindLong(2, since)
            stmt.bindLong(3, now - DeviceToolMailbox.TERMINAL_RETENTION_MS)
            stmt.bindText(4, DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL)
            stmt.bindText(5, DeviceToolMailbox.SCREEN_RECORD_TOOL)
            stmt.bindText(6, DeviceToolMailbox.LEGACY_SCREEN_SNAPSHOT_TOOL)
            buildList { while (stmt.step()) add(json.decodeFromString<ClientDeviceCallResponse>(stmt.getText(0))) }
        }
    }

    private var nextCenterPrune = 0L

    internal fun pruneTasks(now: Long) = synchronized(lock) {
        if (now >= nextCenterPrune) {
            reports.pruneCenter(now)
            nextCenterPrune = now + TASK_RETENTION_MS
        }
        connection.prepare("DELETE FROM cross_device_tasks WHERE settled_ms < ?").use {
            it.bindLong(1, now - TASK_RETENTION_MS)
            it.step()
        }
    }

    fun saveTasksSnapshot(
        device: PairedDevice,
        request: DeviceTasksSnapshotRequest,
        nowMs: Long,
    ): Long = synchronized(lock) {
        val platform = device.platform.trim().lowercase().ifEmpty { "macos" }
        val defaultHost = if (platform == "macos") "mac" else platform
        val cleanSchedules = request.schedules.take(MAX_SNAPSHOT_SCHEDULES).map { sched ->
            sched.summary().copy(
                name = CredentialRedactor.redact(sched.name).take(160),
                prompt = CredentialRedactor.redact(sched.prompt).take(4_000),
                ownerDeviceId = sched.ownerDeviceId?.takeIf { it.isNotBlank() } ?: device.id,
                executionHost = sched.executionHost?.takeIf { it.isNotBlank() } ?: defaultHost,
            )
        }
        val cleanRuns = request.runs.take(MAX_SNAPSHOT_RUNS).map { run ->
            run.copy(
                title = CredentialRedactor.redact(run.title).take(200),
                detail = CredentialRedactor.redact(run.detail).take(600),
                executionHost = run.executionHost?.takeIf { it.isNotBlank() } ?: defaultHost,
            )
        }
        val schedulesJson = json.encodeToString(ListSerializer(ScheduleSummaryDto.serializer()), cleanSchedules)
        val runsJson = json.encodeToString(ListSerializer(BoardItemDto.serializer()), cleanRuns)
        val sampledAt = if (request.sampledAtMs > 0L) request.sampledAtMs else nowMs
        connection.prepare(
            """
            INSERT OR REPLACE INTO device_task_snapshots (
                device_id, device_name, platform, schedules_json, runs_json, sampled_at_ms, updated_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, device.id)
            stmt.bindText(2, device.name)
            stmt.bindText(3, platform)
            stmt.bindText(4, schedulesJson)
            stmt.bindText(5, runsJson)
            stmt.bindLong(6, sampledAt)
            stmt.bindLong(7, nowMs)
            stmt.step()
        }
        nowMs
    }

    fun listSnapshotSchedules(pairedDeviceIds: Set<String>? = null): List<ScheduleSummaryDto> = synchronized(lock) {
        val out = ArrayList<ScheduleSummaryDto>()
        connection.prepare(
            "SELECT device_id, platform, schedules_json FROM device_task_snapshots ORDER BY updated_at_ms DESC",
        ).use { stmt ->
            while (stmt.step()) {
                val deviceId = stmt.getText(0)
                val platform = stmt.getText(1)
                if (pairedDeviceIds != null && deviceId !in pairedDeviceIds) continue
                val schedulesRaw = stmt.getText(2)
                val list = runCatching {
                    json.decodeFromString(ListSerializer(ScheduleSummaryDto.serializer()), schedulesRaw)
                }.getOrDefault(emptyList())
                val defaultHost = if (platform == "macos") "mac" else platform
                out.addAll(
                    list.map {
                        it.copy(
                            ownerDeviceId = it.ownerDeviceId ?: deviceId,
                            executionHost = it.executionHost ?: defaultHost,
                        )
                    },
                )
            }
        }
        out
    }

    fun findSnapshotScheduleOwner(
        scheduleId: String,
        pairedDeviceIds: Set<String>? = null,
    ): Pair<String, ScheduleSummaryDto>? = synchronized(lock) {
        connection.prepare(
            "SELECT device_id, platform, schedules_json FROM device_task_snapshots ORDER BY updated_at_ms DESC",
        ).use { stmt ->
            while (stmt.step()) {
                val deviceId = stmt.getText(0)
                val platform = stmt.getText(1)
                if (pairedDeviceIds != null && deviceId !in pairedDeviceIds) continue
                val schedulesRaw = stmt.getText(2)
                val list = runCatching {
                    json.decodeFromString(ListSerializer(ScheduleSummaryDto.serializer()), schedulesRaw)
                }.getOrDefault(emptyList())
                val matched = list.firstOrNull { it.id == scheduleId } ?: continue
                val defaultHost = if (platform == "macos") "mac" else platform
                return@synchronized deviceId to matched.copy(
                    ownerDeviceId = matched.ownerDeviceId ?: deviceId,
                    executionHost = matched.executionHost ?: defaultHost,
                )
            }
        }
        null
    }

    fun listSnapshotRuns(pairedDeviceIds: Set<String>? = null): List<BoardItemDto> = synchronized(lock) {
        val out = ArrayList<BoardItemDto>()
        connection.prepare(
            "SELECT device_id, platform, runs_json FROM device_task_snapshots ORDER BY updated_at_ms DESC",
        ).use { stmt ->
            while (stmt.step()) {
                val deviceId = stmt.getText(0)
                val platform = stmt.getText(1)
                if (pairedDeviceIds != null && deviceId !in pairedDeviceIds) continue
                val runsRaw = stmt.getText(2)
                val list = runCatching {
                    json.decodeFromString(ListSerializer(BoardItemDto.serializer()), runsRaw)
                }.getOrDefault(emptyList())
                val defaultHost = if (platform == "macos") "mac" else platform
                out.addAll(list.map { it.copy(executionHost = it.executionHost ?: defaultHost) })
            }
        }
        out
    }

    fun replaceExternalSessions(
        device: PairedDevice,
        sessions: List<SessionDto>,
        nowMs: Long,
    ): Int = synchronized(lock) {
        val cleanSessions = sessions
            .filter { it.key.isNotBlank() }
            .take(MAX_EXTERNAL_SESSIONS_PER_DEVICE)
            .map { s ->
                val agent = s.agent.trim().lowercase().ifEmpty { "claude" }.take(32)
                val state = s.state.trim().lowercase().ifEmpty { "running" }.take(32)
                s.copy(
                    key = s.key.trim().take(256),
                    agent = agent,
                    subject = CredentialRedactor.redact(s.subject).trim().take(200),
                    summary = s.summary?.let { CredentialRedactor.redact(it).trim().take(400) },
                    state = state,
                    waitReason = s.waitReason?.trim()?.take(64),
                )
            }

        connection.execSQL("BEGIN IMMEDIATE")
        try {
            connection.prepare("DELETE FROM device_external_sessions WHERE device_id = ?").use { stmt ->
                stmt.bindText(1, device.id)
                stmt.step()
            }
            for (s in cleanSessions) {
                connection.prepare(
                    """
                    INSERT OR REPLACE INTO device_external_sessions (
                        device_id, session_key, agent, subject, summary, state,
                        wait_reason, abnormal, monitored, updated_at, recorded_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """.trimIndent(),
                ).use { stmt ->
                    stmt.bindText(1, device.id)
                    stmt.bindText(2, s.key)
                    stmt.bindText(3, s.agent)
                    stmt.bindText(4, s.subject)
                    if (s.summary != null) stmt.bindText(5, s.summary) else stmt.bindNull(5)
                    stmt.bindText(6, s.state)
                    if (s.waitReason != null) stmt.bindText(7, s.waitReason) else stmt.bindNull(7)
                    stmt.bindLong(8, if (s.abnormal) 1L else 0L)
                    stmt.bindLong(9, if (s.monitored) 1L else 0L)
                    stmt.bindDouble(10, s.updatedAt)
                    stmt.bindLong(11, nowMs)
                    stmt.step()
                }
            }
            connection.execSQL("COMMIT")
        } catch (t: Throwable) {
            connection.execSQL("ROLLBACK")
            throw t
        }
        cleanSessions.size
    }

    fun listExternalSessions(pairedDeviceIds: Set<String>? = null): List<SessionDto> = synchronized(lock) {
        val out = ArrayList<SessionDto>()
        connection.prepare(
            """
            SELECT device_id, session_key, agent, subject, summary, state,
                   wait_reason, abnormal, monitored, updated_at
            FROM device_external_sessions
            ORDER BY updated_at DESC
            """.trimIndent(),
        ).use { stmt ->
            while (stmt.step()) {
                val deviceId = stmt.getText(0)
                if (pairedDeviceIds != null && deviceId !in pairedDeviceIds) continue
                out.add(
                    SessionDto(
                        key = stmt.getText(1),
                        agent = stmt.getText(2),
                        subject = stmt.getText(3),
                        summary = if (stmt.isNull(4)) null else stmt.getText(4),
                        origin = "hook",
                        host = "mac",
                        state = stmt.getText(5),
                        waitReason = if (stmt.isNull(6)) null else stmt.getText(6),
                        abnormal = stmt.getLong(7) != 0L,
                        monitored = stmt.getLong(8) != 0L,
                        updatedAt = stmt.getDouble(9),
                    ),
                )
            }
        }
        out
    }

    fun setExternalSessionMonitored(sessionKey: String, monitored: Boolean): Boolean = synchronized(lock) {
        val exists = connection.prepare(
            "SELECT 1 FROM device_external_sessions WHERE session_key = ? LIMIT 1",
        ).use { stmt ->
            stmt.bindText(1, sessionKey)
            stmt.step()
        }
        if (!exists) return@synchronized false
        connection.prepare(
            "UPDATE device_external_sessions SET monitored = ? WHERE session_key = ?",
        ).use { stmt ->
            stmt.bindLong(1, if (monitored) 1L else 0L)
            stmt.bindText(2, sessionKey)
            stmt.step()
        }
        true
    }

    fun removeDevice(deviceId: String) = synchronized(lock) {
        connection.prepare("DELETE FROM device_approvals WHERE owner_device_id = ?").use { stmt ->
            stmt.bindText(1, deviceId)
            stmt.step()
        }
        connection.prepare("DELETE FROM device_task_snapshots WHERE device_id = ?").use { stmt ->
            stmt.bindText(1, deviceId)
            stmt.step()
        }
        connection.prepare("DELETE FROM device_external_sessions WHERE device_id = ?").use { stmt ->
            stmt.bindText(1, deviceId)
            stmt.step()
        }
    }

    private fun getDeviceApprovalLocked(id: String): StoredDeviceApproval? {
        return connection.prepare(
            """
            SELECT id, owner_device_id, owner_platform, kind, conversation_id, work_item_id,
                   tool_call_id, tool_name, detail, risk_level, high_risk, requires_local_approval,
                   target_summary, diff_preview, question, options_json, status,
                   actor_device_id, answer, reason, created_at_ms, resolved_at_ms,
                   call_id, roundtrip_id, origin_device_id, origin_conversation_id, run_id, actor_platform, remote_decision, foreground_verified
            FROM device_approvals
            WHERE id = ?
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, id)
            if (stmt.step()) readApprovalRow(stmt) else null
        }
    }

    private fun readApprovalRow(stmt: androidx.sqlite.SQLiteStatement): StoredDeviceApproval {
        val optionsJson = if (stmt.isNull(15)) null else stmt.getText(15)
        val options = optionsJson?.let { raw ->
            runCatching { json.decodeFromString(ListSerializer(String.serializer()), raw) }.getOrNull()
        }
        return StoredDeviceApproval(
            id = stmt.getText(0),
            ownerDeviceId = stmt.getText(1),
            ownerPlatform = stmt.getText(2),
            kind = stmt.getText(3),
            conversationId = if (stmt.isNull(4)) null else stmt.getText(4),
            workItemId = if (stmt.isNull(5)) null else stmt.getText(5),
            toolCallId = stmt.getText(6),
            toolName = stmt.getText(7),
            detail = stmt.getText(8),
            riskLevel = stmt.getText(9),
            highRisk = stmt.getLong(10) != 0L,
            requiresLocalApproval = stmt.getLong(11) != 0L,
            targetSummary = if (stmt.isNull(12)) null else stmt.getText(12),
            diffPreview = if (stmt.isNull(13)) null else stmt.getText(13),
            question = if (stmt.isNull(14)) null else stmt.getText(14),
            options = options,
            status = stmt.getText(16),
            actorDeviceId = if (stmt.isNull(17)) null else stmt.getText(17),
            answer = if (stmt.isNull(18)) null else stmt.getText(18),
            reason = if (stmt.isNull(19)) null else stmt.getText(19),
            createdAtMs = stmt.getLong(20),
            resolvedAtMs = if (stmt.isNull(21)) null else stmt.getLong(21),
            callId = if (stmt.isNull(22)) null else stmt.getText(22),
            roundtripId = if (stmt.isNull(23)) null else stmt.getText(23),
            originDeviceId = if (stmt.isNull(24)) null else stmt.getText(24),
            originConversationId = if (stmt.isNull(25)) null else stmt.getText(25),
            runId = if (stmt.isNull(26)) null else stmt.getText(26),
            actorPlatform = if (stmt.isNull(27)) null else stmt.getText(27),
            remoteDecision = stmt.getLong(28) != 0L,
            foregroundVerified = stmt.getLong(29) != 0L,
        )
    }

    override fun close() {
        synchronized(lock) {
            runCatching { connection.close() }
        }
    }

    companion object {
        const val STATUS_PENDING = "pending"
        const val MAX_APPROVAL_BODY_BYTES = 32 * 1024
        const val MAX_TASKS_SNAPSHOT_BODY_BYTES = 128 * 1024
        const val MAX_EXTERNAL_SESSIONS_BODY_BYTES = 64 * 1024
        private const val MAX_SNAPSHOT_SCHEDULES = 100
        private const val MAX_SNAPSHOT_RUNS = 200
        private const val MAX_EXTERNAL_SESSIONS_PER_DEVICE = 100
        private val VALID_RISK_LEVELS = setOf("L1", "L2", "L3")
    }
}

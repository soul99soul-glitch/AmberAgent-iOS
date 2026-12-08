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

    init {
        dataDir.mkdirs()
        connection = BundledSQLiteDriver().open(dbFile.absolutePath)
        initSchema()
    }

    private fun initSchema() = synchronized(lock) {
        connection.execSQL("PRAGMA journal_mode = WAL")
        connection.execSQL("PRAGMA synchronous = NORMAL")
        connection.execSQL("PRAGMA busy_timeout = 5000")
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

    fun reportDeviceApproval(
        device: PairedDevice,
        request: DeviceApprovalReportRequest,
        nowMs: Long,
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
        val conversationId = request.conversationId?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
        val workItemId = request.workItemId?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
        val ownerPlatform = device.platform.trim().lowercase().ifEmpty { "macos" }

        val stored = synchronized(lock) {
            val existing = getDeviceApprovalLocked(cleanId)
            if (existing != null && existing.ownerDeviceId != device.id) {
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
                    actor_device_id, answer, reason, created_at_ms, resolved_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, NULL)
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
                stmt.step()
            }
            StoredDeviceApproval(
                id = cleanId,
                ownerDeviceId = device.id,
                ownerPlatform = ownerPlatform,
                kind = kind,
                conversationId = conversationId,
                workItemId = workItemId,
                toolCallId = toolCallId,
                toolName = toolName.take(128),
                detail = effectiveDetail,
                riskLevel = riskLevel,
                highRisk = highRisk,
                requiresLocalApproval = request.requiresLocalApproval,
                targetSummary = targetSummary,
                diffPreview = diffPreview,
                question = question,
                options = options,
                status = STATUS_PENDING,
                actorDeviceId = null,
                answer = null,
                reason = null,
                createdAtMs = createdAt,
                resolvedAtMs = null,
            )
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
                   actor_device_id, answer, reason, created_at_ms, resolved_at_ms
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
            SET status = ?, actor_device_id = ?, answer = ?, reason = ?, resolved_at_ms = ?
            WHERE id = ? AND status = ?
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, status)
            stmt.bindText(2, actorDeviceId)
            if (cleanAnswer != null) stmt.bindText(3, cleanAnswer) else stmt.bindNull(3)
            if (cleanReason != null) stmt.bindText(4, cleanReason) else stmt.bindNull(4)
            stmt.bindLong(5, nowMs)
            stmt.bindText(6, existing.id)
            stmt.bindText(7, STATUS_PENDING)
            stmt.step()
        }
        val updated = existing.copy(
            status = status,
            actorDeviceId = actorDeviceId,
            answer = cleanAnswer,
            reason = cleanReason,
            resolvedAtMs = nowMs,
        )
        updated to false
    }

    fun saveTasksSnapshot(
        device: PairedDevice,
        request: DeviceTasksSnapshotRequest,
        nowMs: Long,
    ): Long = synchronized(lock) {
        val platform = device.platform.trim().lowercase().ifEmpty { "macos" }
        val defaultHost = if (platform == "macos") "mac" else platform
        val cleanSchedules = request.schedules.take(MAX_SNAPSHOT_SCHEDULES).map { sched ->
            sched.copy(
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
                   actor_device_id, answer, reason, created_at_ms, resolved_at_ms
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

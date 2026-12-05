package app.amber.cloud.gateway

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put
import java.io.Closeable
import java.io.File
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap

@Serializable
data class CrossDeviceEventEnvelope(
    val eventSeq: Long,
    val eventId: String,
    val type: String,
    val occurredAtMs: Long,
    val conversationId: String? = null,
    val payload: JsonElement,
)

data class StoredCrossDeviceEvent(
    val envelope: CrossDeviceEventEnvelope,
    val targetDeviceId: String? = null,
)

sealed interface EventReplayResult {
    data class Events(
        val events: List<StoredCrossDeviceEvent>,
        val latestSeq: Long,
    ) : EventReplayResult

    data class Reset(
        val reason: String,
        val latestEventSeq: Long,
    ) : EventReplayResult
}

/**
 * Durable + in-memory fanout event bus for Phase 2 real-time SSE (`GET /v2/events/stream`).
 *
 * Persists a bounded 24h / 20,000-row ledger in `orchestration.db` (`cross_device_events`) for
 * `Last-Event-ID` / `after` resumability without storing full local conversation history.
 */
class CrossDeviceEventBus(
    dataDir: File,
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val retentionMs: Long = DEFAULT_RETENTION_MS,
    private val maxRows: Int = DEFAULT_MAX_ROWS,
    private val maxReplayEvents: Int = DEFAULT_MAX_REPLAY_EVENTS,
    val heartbeatIntervalMs: Long = DEFAULT_HEARTBEAT_INTERVAL_MS,
) : Closeable {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val dbFile = File(dataDir, "orchestration.db")
    private val connection: SQLiteConnection

    private var maxPrunedSeq: Long = 0L
    private var latestKnownSeq: Long = 0L

    // The signal can be coalesced. Subscribers always read the ordered ledger.
    private val _changes = MutableSharedFlow<Unit>(replay = 1, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val changes: SharedFlow<Unit> = _changes.asSharedFlow()

    private val activeForegroundSseByDevice = ConcurrentHashMap<String, Int>()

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
            CREATE TABLE IF NOT EXISTS cross_device_events (
                event_seq INTEGER PRIMARY KEY AUTOINCREMENT,
                event_id TEXT UNIQUE NOT NULL,
                type TEXT NOT NULL,
                target_device_id TEXT NULL,
                conversation_id TEXT NULL,
                payload_json TEXT NOT NULL,
                occurred_at_ms INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_cross_device_events_occurred ON cross_device_events(occurred_at_ms)",
        )
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_cross_device_events_target ON cross_device_events(target_device_id, event_seq)",
        )
        latestKnownSeq = readLatestSeqLocked()
        maxPrunedSeq = readMinSeqLocked()?.minus(1L) ?: latestKnownSeq
        pruneLocked(clockMs())
        pruneOverflowLocked()
    }

    fun registerForegroundSse(deviceId: String) {
        activeForegroundSseByDevice.merge(deviceId, 1, Int::plus)
    }

    fun unregisterForegroundSse(deviceId: String) {
        activeForegroundSseByDevice.computeIfPresent(deviceId) { _, count -> (count - 1).takeIf { it > 0 } }
    }

    fun hasActiveForegroundSse(deviceId: String): Boolean {
        return activeForegroundSseByDevice.containsKey(deviceId)
    }

    internal fun signalChange() {
        _changes.tryEmit(Unit)
    }

    fun latestEventSeq(): Long = synchronized(lock) {
        pruneLocked(clockMs())
        latestKnownSeq = maxOf(latestKnownSeq, readLatestSeqLocked())
        latestKnownSeq
    }

    fun publish(
        type: String,
        payload: JsonElement,
        targetDeviceId: String? = null,
        conversationId: String? = null,
        eventId: String? = null,
        occurredAtMs: Long = clockMs(),
    ): StoredCrossDeviceEvent {
        val cleanType = type.trim()
        require(cleanType.isNotEmpty()) { "event type must not be empty" }
        val cleanEventId = eventId?.trim()?.takeIf { it.isNotEmpty() } ?: generateEventId()
        val cleanTarget = targetDeviceId?.trim()?.takeIf { it.isNotEmpty() }
        val cleanConv = conversationId?.trim()?.takeIf { it.isNotEmpty() }
        val payloadJson = json.encodeToString(JsonElement.serializer(), payload)

        val stored = synchronized(lock) {
            pruneLocked(clockMs())
            connection.prepare(
                """
                SELECT event_seq, event_id, type, target_device_id, conversation_id, payload_json, occurred_at_ms
                FROM cross_device_events WHERE event_id = ?
                """.trimIndent(),
            ).use { stmt ->
                stmt.bindText(1, cleanEventId)
                if (stmt.step()) return readEvent(stmt)
            }
            val seq = connection.prepare(
                """
                INSERT INTO cross_device_events (
                    event_id, type, target_device_id, conversation_id, payload_json, occurred_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?)
                RETURNING event_seq
                """.trimIndent(),
            ).use { stmt ->
                stmt.bindText(1, cleanEventId)
                stmt.bindText(2, cleanType)
                if (cleanTarget != null) stmt.bindText(3, cleanTarget) else stmt.bindNull(3)
                if (cleanConv != null) stmt.bindText(4, cleanConv) else stmt.bindNull(4)
                stmt.bindText(5, payloadJson)
                stmt.bindLong(6, occurredAtMs)
                check(stmt.step())
                stmt.getLong(0)
            }
            if (seq > latestKnownSeq) {
                latestKnownSeq = seq
            }
            pruneOverflowLocked()
            StoredCrossDeviceEvent(
                envelope = CrossDeviceEventEnvelope(
                    eventSeq = seq,
                    eventId = cleanEventId,
                    type = cleanType,
                    occurredAtMs = occurredAtMs,
                    conversationId = cleanConv,
                    payload = payload,
                ),
                targetDeviceId = cleanTarget,
            )
        }
        signalChange()
        return stored
    }

    fun replayAfter(
        device: PairedDevice,
        afterSeq: Long,
        topics: Set<String> = emptySet(),
    ): EventReplayResult = synchronized(lock) {
        val now = clockMs()
        pruneLocked(now)
        val latestSeq = maxOf(latestKnownSeq, readLatestSeqLocked())
        latestKnownSeq = latestSeq
        if (afterSeq > latestSeq || (afterSeq > 0L && afterSeq < maxPrunedSeq)) {
            return@synchronized EventReplayResult.Reset("cursor_expired", latestSeq)
        }

        val rows = ArrayList<StoredCrossDeviceEvent>()
        var backlogExceeded = false
        connection.prepare(
            """
            SELECT event_seq, event_id, type, target_device_id, conversation_id, payload_json, occurred_at_ms
            FROM cross_device_events
            WHERE event_seq > ?
              AND (target_device_id IS NULL OR target_device_id = ?)
            ORDER BY event_seq ASC
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindLong(1, afterSeq)
            stmt.bindText(2, device.id)
            while (stmt.step()) {
                if (!matchesTopics(stmt.getText(2), topics)) continue
                val stored = readEvent(stmt)
                if (!isVisibleTo(stored, device)) continue
                if (rows.size >= maxReplayEvents) {
                    backlogExceeded = true
                    break
                }
                rows.add(stored)
            }
        }

        if (backlogExceeded) {
            EventReplayResult.Reset(
                reason = "cursor_expired",
                latestEventSeq = latestSeq,
            )
        } else {
            EventReplayResult.Events(
                events = rows,
                latestSeq = latestSeq,
            )
        }
    }

    private fun readEvent(stmt: androidx.sqlite.SQLiteStatement): StoredCrossDeviceEvent =
        StoredCrossDeviceEvent(
            envelope = CrossDeviceEventEnvelope(
                eventSeq = stmt.getLong(0),
                eventId = stmt.getText(1),
                type = stmt.getText(2),
                occurredAtMs = stmt.getLong(6),
                conversationId = if (stmt.isNull(4)) null else stmt.getText(4),
                payload = json.parseToJsonElement(stmt.getText(5)),
            ),
            targetDeviceId = if (stmt.isNull(3)) null else stmt.getText(3),
        )

    fun pruneNow(nowMs: Long = clockMs()) = synchronized(lock) {
        pruneLocked(nowMs)
    }

    fun isVisibleTo(stored: StoredCrossDeviceEvent, device: PairedDevice): Boolean {
        val explicitTarget = stored.targetDeviceId
        if (explicitTarget != null) {
            return explicitTarget == device.id
        }
        val payloadObj = stored.envelope.payload as? JsonObject ?: return true
        return when (stored.envelope.type) {
            EVENT_HANDOFF_CREATED, EVENT_RELAY_CREATED -> {
                val targetDeviceId = (payloadObj["targetDeviceId"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
                val targetPlatform = (payloadObj["targetPlatform"] as? JsonPrimitive)?.contentOrNull?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                val sourceDeviceId = (payloadObj["sourceDeviceId"] as? JsonPrimitive)?.contentOrNull
                when {
                    targetDeviceId != null -> targetDeviceId == device.id
                    targetPlatform != null -> targetPlatform == device.platform.trim().lowercase() && sourceDeviceId != device.id
                    else -> sourceDeviceId != device.id
                }
            }
            EVENT_DEVICE_PRESENCE -> {
                val sourceId = (payloadObj["deviceId"] as? JsonPrimitive)?.contentOrNull
                sourceId == null || sourceId != device.id
            }
            EVENT_HANDOFF_DELETED, EVENT_RELAY_DELETED -> {
                val platform = (payloadObj["targetPlatform"] as? JsonPrimitive)?.contentOrNull
                val sourceId = (payloadObj["sourceDeviceId"] as? JsonPrimitive)?.contentOrNull
                platform == null || platform.equals(device.platform, ignoreCase = true) || sourceId == device.id
            }
            EVENT_APPROVAL_RESOLVED -> {
                // H-03: Never echo an executable approval.resolved back to its own actor device
                // (including legacy events already persisted without statusOnly/ownerDeviceId),
                // and never deliver owner-local-sync status echoes as executable resolutions to the owner.
                val actorDeviceId = (payloadObj["actorDeviceId"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val ownerDeviceId = (payloadObj["ownerDeviceId"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val statusOnly = (payloadObj["statusOnly"] as? JsonPrimitive)?.booleanOrNull == true
                val localSync = (payloadObj["localSync"] as? JsonPrimitive)?.booleanOrNull == true
                val origin = (payloadObj["origin"] as? JsonPrimitive)?.contentOrNull?.trim()?.lowercase()
                val isOwnerLocalSync = statusOnly || localSync || origin == "owner_local_sync" || origin == "status_only" ||
                    (ownerDeviceId != null && actorDeviceId != null && ownerDeviceId.equals(actorDeviceId, ignoreCase = true))
                when {
                    actorDeviceId != null && actorDeviceId.equals(device.id, ignoreCase = true) -> false
                    isOwnerLocalSync && (ownerDeviceId == null || ownerDeviceId.equals(device.id, ignoreCase = true)) -> false
                    else -> true
                }
            }
            else -> true
        }
    }

    fun matchesTopics(eventType: String, topics: Set<String>): Boolean {
        if (topics.isEmpty() || eventType == EVENT_STREAM_RESET) return true
        val prefix = eventType.substringBefore('.')
        return eventType in topics || prefix in topics
    }

    fun formatSseFrame(envelope: CrossDeviceEventEnvelope): String {
        val data = json.encodeToString(CrossDeviceEventEnvelope.serializer(), envelope)
        return "id: ${envelope.eventSeq}\nevent: ${envelope.type}\ndata: $data\n\n"
    }

    fun formatStreamResetFrame(reason: String, latestEventSeq: Long): String {
        val resetPayload = buildJsonObject {
            put("reason", reason)
            put("latestEventSeq", latestEventSeq)
        }
        val envelope = CrossDeviceEventEnvelope(
            eventSeq = latestEventSeq,
            eventId = generateEventId(),
            type = EVENT_STREAM_RESET,
            occurredAtMs = clockMs(),
            conversationId = null,
            payload = resetPayload,
        )
        return formatSseFrame(envelope)
    }

    private fun pruneLocked(nowMs: Long) {
        val cutoff = nowMs - retentionMs
        val maxExpired = connection.prepare(
            "SELECT MAX(event_seq) FROM cross_device_events WHERE occurred_at_ms < ?",
        ).use { stmt ->
            stmt.bindLong(1, cutoff)
            if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else null
        }
        if (maxExpired != null) {
            connection.prepare("DELETE FROM cross_device_events WHERE event_seq <= ?").use { stmt ->
                stmt.bindLong(1, maxExpired)
                stmt.step()
            }
            if (maxExpired > maxPrunedSeq) {
                maxPrunedSeq = maxExpired
            }
        }
    }

    private fun pruneOverflowLocked() {
        val cutoffSeq = connection.prepare(
            "SELECT event_seq FROM cross_device_events ORDER BY event_seq DESC LIMIT 1 OFFSET ?",
        ).use { stmt ->
            stmt.bindLong(1, maxRows.toLong())
            if (stmt.step()) stmt.getLong(0) else null
        }
        if (cutoffSeq != null) {
            connection.prepare("DELETE FROM cross_device_events WHERE event_seq <= ?").use { stmt ->
                stmt.bindLong(1, cutoffSeq)
                stmt.step()
            }
            if (cutoffSeq > maxPrunedSeq) {
                maxPrunedSeq = cutoffSeq
            }
        }
    }

    private fun readLatestSeqLocked(): Long {
        val fromTable = connection.prepare("SELECT MAX(event_seq) FROM cross_device_events").use { stmt ->
            if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else 0L
        }
        val fromSequence = runCatching {
            connection.prepare("SELECT seq FROM sqlite_sequence WHERE name = 'cross_device_events'").use { stmt ->
                if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else 0L
            }
        }.getOrDefault(0L)
        return maxOf(fromTable, fromSequence, latestKnownSeq)
    }

    private fun readMinSeqLocked(): Long? {
        return connection.prepare("SELECT MIN(event_seq) FROM cross_device_events").use { stmt ->
            if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else null
        }
    }

    private fun generateEventId(): String {
        val bytes = ByteArray(12)
        secureRandom.nextBytes(bytes)
        return "evt_" + bytes.joinToString("") { "%02x".format(it) }
    }

    override fun close() {
        synchronized(lock) {
            runCatching { connection.close() }
        }
    }

    companion object {
        const val DEFAULT_RETENTION_MS: Long = 24L * 60L * 60L * 1_000L
        const val DEFAULT_MAX_ROWS: Int = 20_000
        const val DEFAULT_MAX_REPLAY_EVENTS: Int = 500
        const val DEFAULT_HEARTBEAT_INTERVAL_MS: Long = 20_000L

        const val EVENT_APPROVAL_CREATED = "approval.created"
        const val EVENT_APPROVAL_RESOLVED = "approval.resolved"
        const val EVENT_APPROVAL_STATUS_SYNCED = "approval.status_synced"
        const val EVENT_HANDOFF_CREATED = "handoff.created"
        const val EVENT_HANDOFF_DELETED = "handoff.deleted"
        const val EVENT_RELAY_CREATED = "relay.created"
        const val EVENT_RELAY_DELETED = "relay.deleted"
        const val EVENT_DEVICE_CALL_QUEUED = "device_call.queued"
        const val EVENT_DEVICE_CALL_COMPLETED = "device_call.completed"
        const val EVENT_LAN_TICKET_ISSUED = "lan_ticket.issued"
        const val EVENT_DIALOGUE_EVENT = "dialogue.event"
        const val EVENT_DIALOGUE_PROCESS = "dialogue.process"
        const val EVENT_DEVICE_PRESENCE = "device.presence"
        const val EVENT_SYNC_HINT = "sync.hint"
        const val EVENT_STREAM_RESET = "stream.reset"
        const val EVENT_ORCHESTRATION_STEP_UPDATED = "orchestration.step_updated"
    }
}

package app.amber.cloud.gateway

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

object DeviceEventTypes {
    const val HANDOFF_CREATED = "handoff.created"
    const val HANDOFF_CHECKPOINT = "handoff.checkpoint"
    const val RELAY_CREATED = "relay.created"
    const val APPROVAL_PENDING = "approval.pending"
    const val APPROVAL_RESOLVED = "approval.resolved"
    const val PROACTIVE_WHISPER = "proactive.whisper"
}

@Serializable
data class DeviceEvent(
    val seq: Long,
    val type: String,
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val sourcePlatform: String,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val entityId: String? = null,
    val createdAtMs: Long,
    val payload: JsonObject? = null,
)

@Serializable
data class DeviceEventsResponse(
    val events: List<DeviceEvent>,
    val latestSeq: Long,
    val serverTimeMs: Long,
    val needsSnapshot: Boolean = false,
    val streamId: String? = null,
)

/**
 * Device-scoped real-time event bus backing `GET /v2/devices/self/events` (JSON long-poll + SSE).
 *
 * - Bounded in-memory ring buffer (default 256 events, TTL 10 minutes).
 * - Coroutine `CompletableDeferred` wakeups matching [DeviceToolMailbox] for millisecond delivery.
 * - Strict paired-device target filtering without echoing to the source.
 */
class DeviceEventBus(
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val capacity: Int = DEFAULT_CAPACITY,
    private val ttlMs: Long = DEFAULT_TTL_MS,
) {
    private data class Waiter(
        val deviceId: String,
        val platform: String,
        val signal: CompletableDeferred<Unit>,
    )

    private val lock = Any()
    private val ring = ArrayDeque<DeviceEvent>(capacity)
    private val waiters = LinkedHashSet<Waiter>()
    private var nextSeq: Long = 0L
    private val streamId = UUID.randomUUID().toString()

    private val foregroundStreams = ConcurrentHashMap<String, Int>()

    fun hasForegroundStream(deviceId: String): Boolean = foregroundStreams.containsKey(deviceId)

    suspend fun <T> withForegroundStream(deviceId: String, block: suspend () -> T): T {
        foregroundStreams.merge(deviceId, 1, Int::plus)
        try {
            return block()
        } finally {
            foregroundStreams.computeIfPresent(deviceId) { _, count -> (count - 1).takeIf { it > 0 } }
        }
    }

    fun latestSeq(): Long = synchronized(lock) { nextSeq }

    fun publish(
        type: String,
        sourceDeviceId: String,
        sourceDeviceName: String,
        sourcePlatform: String,
        targetDeviceId: String? = null,
        targetPlatform: String? = null,
        entityId: String? = null,
        payload: JsonObject? = null,
        createdAtMs: Long? = null,
    ): DeviceEvent {
        val cleanTargetDevice = targetDeviceId?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val cleanTargetPlatform = targetPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }?.take(32)
        val cleanSourcePlatform = sourcePlatform.trim().lowercase().ifEmpty { "cloud" }
        val cleanSourceName = redactContinuityText(sourceDeviceName).trim().ifEmpty { sourceDeviceId }.take(64)
        val cleanEntityId = entityId?.trim()?.takeIf { it.isNotEmpty() }?.take(160)

        val toWake = mutableListOf<CompletableDeferred<Unit>>()
        val event: DeviceEvent = synchronized(lock) {
            val now = clockMs()
            pruneExpiredLocked(now)
            if (type == DeviceEventTypes.HANDOFF_CHECKPOINT) {
                ring.removeIf { it.type == type && it.sourceDeviceId == sourceDeviceId }
            }
            nextSeq += 1L
            val created = DeviceEvent(
                seq = nextSeq,
                type = type,
                sourceDeviceId = sourceDeviceId,
                sourceDeviceName = cleanSourceName,
                sourcePlatform = cleanSourcePlatform,
                targetDeviceId = cleanTargetDevice,
                targetPlatform = cleanTargetPlatform,
                entityId = cleanEntityId,
                createdAtMs = createdAtMs ?: now,
                payload = payload,
            )
            while (ring.size >= capacity) {
                ring.removeFirst()
            }
            ring.addLast(created)
            val iterator = waiters.iterator()
            while (iterator.hasNext()) {
                val w = iterator.next()
                if (created.matches(w.deviceId, w.platform)) {
                    toWake += w.signal
                    iterator.remove()
                }
            }
            created
        }
        for (signal in toWake) {
            signal.complete(Unit)
        }
        return event
    }

    fun publish(
        type: String,
        sourceDevice: PairedDevice,
        targetDeviceId: String? = null,
        targetPlatform: String? = null,
        entityId: String? = null,
        payload: JsonObject? = null,
        createdAtMs: Long? = null,
    ): DeviceEvent = publish(
        type = type,
        sourceDeviceId = sourceDevice.id,
        sourceDeviceName = sourceDevice.name,
        sourcePlatform = sourceDevice.platform,
        targetDeviceId = targetDeviceId,
        targetPlatform = targetPlatform,
        entityId = entityId,
        payload = payload,
        createdAtMs = createdAtMs,
    )

    suspend fun pollEvents(
        device: PairedDevice,
        sinceSeq: Long = 0L,
        waitSeconds: Int = DEFAULT_WAIT_SECONDS,
        sinceStreamId: String? = null,
    ): DeviceEventsResponse {
        require(sinceSeq >= 0L) { "invalid_sinceSeq" }
        require(waitSeconds in 0..MAX_WAIT_SECONDS) { "invalid_wait" }
        return awaitNextEvents(device, sinceSeq, waitSeconds * 1_000L, sinceStreamId)
    }

    suspend fun awaitNextEvents(
        device: PairedDevice,
        sinceSeq: Long,
        waitMs: Long,
        sinceStreamId: String? = null,
    ): DeviceEventsResponse {
        val platform = device.platform.trim().lowercase()
        var waiter: Waiter? = null
        val immediate = synchronized(lock) {
            val now = clockMs()
            pruneExpiredLocked(now)
            val response = snapshotLocked(device.id, platform, sinceSeq, sinceStreamId, now)
            if (response.needsSnapshot || response.events.isNotEmpty() || waitMs <= 0L) {
                response
            } else {
                waiter = Waiter(device.id, platform, CompletableDeferred()).also { waiters.add(it) }
                null
            }
        }
        if (immediate != null) return immediate

        val registered = waiter!!
        try {
            withTimeoutOrNull(waitMs) {
                registered.signal.await()
            }
        } finally {
            synchronized(lock) {
                waiters.remove(registered)
            }
        }
        return synchronized(lock) {
            val now = clockMs()
            pruneExpiredLocked(now)
            snapshotLocked(device.id, platform, sinceSeq, sinceStreamId, now)
        }
    }

    fun removeDevice(deviceId: String) {
        val toWake = mutableListOf<CompletableDeferred<Unit>>()
        synchronized(lock) {
            ring.removeIf { it.sourceDeviceId == deviceId || it.targetDeviceId == deviceId }
            val iterator = waiters.iterator()
            while (iterator.hasNext()) {
                val w = iterator.next()
                if (w.deviceId == deviceId) {
                    toWake += w.signal
                    iterator.remove()
                }
            }
        }
        for (signal in toWake) {
            signal.complete(Unit)
        }
    }

    private fun snapshotLocked(
        deviceId: String, platform: String, sinceSeq: Long, sinceStreamId: String?, now: Long,
    ): DeviceEventsResponse {
        val restarted = sinceSeq > nextSeq || (sinceStreamId != null && sinceStreamId != streamId)
        val oldestCursor = ring.peekFirst()?.seq?.minus(1L) ?: nextSeq
        val cursor = if (restarted) 0L else sinceSeq
        return DeviceEventsResponse(
            events = ring.filter { it.seq > cursor && it.matches(deviceId, platform) },
            latestSeq = nextSeq,
            serverTimeMs = now,
            needsSnapshot = restarted || sinceSeq < oldestCursor,
            streamId = streamId,
        )
    }

    private fun DeviceEvent.matches(deviceId: String, platform: String): Boolean =
        sourceDeviceId != deviceId &&
            (if (targetDeviceId != null) targetDeviceId == deviceId else targetPlatform == null || targetPlatform == platform)

    private fun pruneExpiredLocked(now: Long) {
        ring.removeIf { now - it.createdAtMs >= ttlMs }
    }

    companion object {
        const val DEFAULT_CAPACITY: Int = 256
        const val DEFAULT_TTL_MS: Long = 10 * 60_000L
        const val DEFAULT_WAIT_SECONDS: Int = 25
        const val MAX_WAIT_SECONDS: Int = 25
        const val SSE_PING_INTERVAL_MS: Long = 15_000L
    }
}

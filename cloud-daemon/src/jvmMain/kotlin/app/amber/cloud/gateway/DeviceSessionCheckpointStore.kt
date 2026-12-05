package app.amber.cloud.gateway

import kotlinx.serialization.Serializable

@Serializable
data class DeviceSessionCheckpointPutRequest(
    val conversationId: String? = null,
    val title: String? = null,
    val summary: String = "",
    val recentMessages: List<HandoffRecentMessage>? = null,
    val continuity: HandoffContinuityPacket? = null,
)

@Serializable
data class DeviceSessionCheckpoint(
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val conversationId: String? = null,
    val title: String? = null,
    val summary: String,
    val recentMessages: List<HandoffRecentMessage> = emptyList(),
    val continuity: HandoffContinuityPacket? = null,
    val updatedAtMs: Long,
    val expiresAtMs: Long,
)

@Serializable
data class DeviceSessionCheckpointsResponse(
    val checkpoints: List<DeviceSessionCheckpoint>,
    val serverTimeMs: Long,
)

sealed interface CheckpointPutOutcome {
    data class Stored(val checkpoint: DeviceSessionCheckpoint) : CheckpointPutOutcome
    data class Invalid(val statusCode: Int, val error: String) : CheckpointPutOutcome
}

/**
 * In-memory bounded TTL store for passive active-session checkpoints (`PUT /v2/devices/self/checkpoint`).
 *
 * - Keeps at most 1 latest snapshot per device.
 * - TTL: 30 minutes ([TTL_MS]).
 * - All text fields are redacted via [redactContinuityText] and length-bounded.
 */
class DeviceSessionCheckpointStore(
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val ttlMs: Long = TTL_MS,
) {
    private val lock = Any()
    private val checkpointsByDevice = LinkedHashMap<String, DeviceSessionCheckpoint>()

    fun put(device: PairedDevice, request: DeviceSessionCheckpointPutRequest): CheckpointPutOutcome {
        val sanitizedContinuity = request.continuity?.let {
            HandoffStore.sanitizeContinuityPacket(it, defaultMode = "passive_checkpoint")
        }
        val summary = redactContinuityText(request.summary).trim().take(HandoffStore.MAX_SUMMARY_CHARS)
            .ifEmpty { sanitizedContinuity?.whatJustHappened?.take(HandoffStore.MAX_SUMMARY_CHARS).orEmpty() }
        if (summary.isEmpty()) {
            return CheckpointPutOutcome.Invalid(400, "empty_checkpoint_summary")
        }
        val conversationId = request.conversationId?.let(::redactContinuityText)?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val title = request.title?.let { redactContinuityText(it) }
            ?.replace('\r', ' ')
            ?.replace('\n', ' ')
            ?.trim()
            ?.take(HandoffStore.MAX_TITLE_CHARS)
            ?.takeIf { it.isNotEmpty() }

        val rawMessages = request.recentMessages.orEmpty()
        val cleanMessages = mutableListOf<HandoffRecentMessage>()
        for (msg in rawMessages.takeLast(MAX_RECENT_MESSAGES)) {
            val role = msg.role.trim().lowercase()
            if (role !in HandoffStore.ALLOWED_MESSAGE_ROLES) {
                return CheckpointPutOutcome.Invalid(400, "invalid_message_role")
            }
            val text = redactContinuityText(msg.text).trim().take(HandoffStore.MAX_MESSAGE_TEXT_CHARS)
            if (text.isNotEmpty()) {
                cleanMessages += HandoffRecentMessage(role = role, text = text)
            }
        }

        val now = clockMs()
        val checkpoint = DeviceSessionCheckpoint(
            deviceId = device.id,
            deviceName = redactContinuityText(device.name).trim().ifEmpty { device.id }.take(64),
            platform = device.platform.trim().lowercase().ifEmpty { "ios" },
            conversationId = conversationId,
            title = title ?: sanitizedContinuity?.topicTitle,
            summary = summary,
            recentMessages = cleanMessages,
            continuity = sanitizedContinuity,
            updatedAtMs = now,
            expiresAtMs = now + ttlMs,
        )
        synchronized(lock) {
            pruneExpiredLocked(now)
            checkpointsByDevice[device.id] = checkpoint
        }
        return CheckpointPutOutcome.Stored(checkpoint)
    }

    fun listForDevice(device: PairedDevice): DeviceSessionCheckpointsResponse = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val list = checkpointsByDevice.values
            .asSequence()
            .filter { it.deviceId != device.id }
            .sortedByDescending { it.updatedAtMs }
            .toList()
        DeviceSessionCheckpointsResponse(checkpoints = list, serverTimeMs = now)
    }

    internal fun getForDevice(sourceId: String, recipient: PairedDevice): DeviceSessionCheckpoint? =
        synchronized(lock) {
            pruneExpiredLocked(clockMs())
            checkpointsByDevice[sourceId]?.takeUnless { it.deviceId == recipient.id }
        }

    fun removeDevice(deviceId: String) = synchronized(lock) {
        checkpointsByDevice.remove(deviceId)
        Unit
    }

    private fun pruneExpiredLocked(now: Long) {
        val iterator = checkpointsByDevice.entries.iterator()
        while (iterator.hasNext()) {
            if (now >= iterator.next().value.expiresAtMs) {
                iterator.remove()
            }
        }
    }

    companion object {
        const val TTL_MS: Long = 30 * 60_000L
        const val MAX_RECENT_MESSAGES: Int = 6
        const val MAX_HTTP_BODY_BYTES: Int = 65_536
    }
}

package app.amber.cloud.gateway

import kotlinx.serialization.Serializable
import java.security.SecureRandom
import java.util.Base64

@Serializable
data class RelayItemCreateRequest(
    val kind: String = "",
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val mimeType: String = "",
    val filename: String? = null,
    val text: String? = null,
    val dataBase64: String? = null,
    val ttlSeconds: Int? = null,
)

@Serializable
data class RelayItemMetadata(
    val id: String,
    val kind: String,
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val sourcePlatform: String,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val mimeType: String,
    val filename: String? = null,
    val byteSize: Long,
    val textPreview: String? = null,
    val createdAtMs: Long,
    val expiresAtMs: Long,
)

@Serializable
data class RelayItemFull(
    val id: String,
    val kind: String,
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val sourcePlatform: String,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val mimeType: String,
    val filename: String? = null,
    val byteSize: Long,
    val textPreview: String? = null,
    val createdAtMs: Long,
    val expiresAtMs: Long,
    val text: String? = null,
    val dataBase64: String? = null,
)

@Serializable
data class RelayItemListResponse(
    val items: List<RelayItemMetadata>,
    val serverTimeMs: Long,
)

@Serializable
data class RelayItemDeleteResponse(
    val deleted: Boolean,
    val id: String,
)

sealed interface RelayCreateOutcome {
    data class Created(val metadata: RelayItemMetadata) : RelayCreateOutcome
    data class Invalid(val statusCode: Int, val error: String) : RelayCreateOutcome
}

/**
 * Bounded in-memory TTL store for Amber Drop (`/v2/relay/items`).
 *
 * - Max decoded item payload: 8 MB ([MAX_ITEM_BYTES]).
 * - Max total resident bytes across all items: 32 MB ([MAX_TOTAL_BYTES]).
 * - Max retained items: 64 ([MAX_ITEMS]).
 * - Default TTL: 900s ([DEFAULT_TTL_SECONDS]), max TTL: 3600s ([MAX_TTL_SECONDS]).
 * - Expired items are automatically pruned on every operation.
 */
class RelayStore(
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val maxItemBytes: Long = MAX_ITEM_BYTES,
    private val maxTotalBytes: Long = MAX_TOTAL_BYTES,
    private val maxItems: Int = MAX_ITEMS,
) {
    private val lock = Any()
    private val secureRandom = SecureRandom()

    private data class StoredRelayItem(
        val metadata: RelayItemMetadata,
        val text: String?,
        val dataBase64: String?,
    )

    private val items = LinkedHashMap<String, StoredRelayItem>()
    private var totalBytes: Long = 0L

    fun create(device: PairedDevice, request: RelayItemCreateRequest): RelayCreateOutcome = try {
        RelayCreateOutcome.Created(createBatch(device, listOf(request), maxItemBytes).single())
    } catch (e: InvalidPayload) {
        RelayCreateOutcome.Invalid(e.status, e.message.orEmpty())
    }

    internal class InvalidPayload(val status: Int, error: String) : IllegalArgumentException(error)

    private fun prepare(device: PairedDevice, request: RelayItemCreateRequest, now: Long): StoredRelayItem {
        val kind = request.kind.trim().lowercase()
        if (kind !in ALLOWED_KINDS) {
            throw InvalidPayload(400, "invalid_relay_kind")
        }
        val mimeType = request.mimeType.trim()
        if (!isValidMimeType(mimeType)) {
            throw InvalidPayload(400, "invalid_mime_type")
        }
        val targetDeviceId = request.targetDeviceId?.trim()?.takeIf { it.isNotEmpty() }
        if (targetDeviceId != null && targetDeviceId.length > 128) {
            throw InvalidPayload(400, "invalid_target_device")
        }
        val targetPlatform = request.targetPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (targetPlatform != null && targetPlatform !in DeviceToolMailbox.ALLOWED_PLATFORMS) {
            throw InvalidPayload(400, "invalid_target_platform")
        }
        val filename = request.filename?.trim()?.takeIf { it.isNotEmpty() }
            ?.replace('\n', ' ')?.replace('\r', ' ')?.take(200)

        val text = request.text
        val rawBase64 = request.dataBase64?.trim()?.takeIf { it.isNotEmpty() }
        if (text == null && rawBase64 == null) {
            throw InvalidPayload(400, "empty_relay_payload")
        }

        val dataBytes = if (rawBase64 != null) {
            if (rawBase64.length > ((maxItemBytes + 2) / 3) * 4) {
                throw InvalidPayload(413, "relay_payload_too_large")
            }
            val decoded = try {
                Base64.getDecoder().decode(rawBase64)
            } catch (_: IllegalArgumentException) {
                throw InvalidPayload(400, "invalid_base64")
            }
            decoded.size.toLong()
        } else 0L
        val byteSize = dataBytes + (text?.toByteArray(Charsets.UTF_8)?.size ?: 0)

        if (byteSize > maxItemBytes) {
            throw InvalidPayload(413, "relay_payload_too_large")
        }

        val ttlSec = (request.ttlSeconds ?: DEFAULT_TTL_SECONDS).coerceIn(MIN_TTL_SECONDS, MAX_TTL_SECONDS)
        val expiresAtMs = now + ttlSec * 1_000L
        val preview = text?.takeIf { kind != "clipboard" }?.let(::redactContinuityText)?.take(160)?.trim()
            ?.replace(Regex("\\s+"), " ")?.takeIf { it.isNotEmpty() }

        val id = generateId()
        val metadata = RelayItemMetadata(
            id = id,
            kind = kind,
            sourceDeviceId = device.id,
            sourceDeviceName = redactContinuityText(device.name),
            sourcePlatform = device.platform.trim().lowercase().ifEmpty { "ios" },
            targetDeviceId = targetDeviceId,
            targetPlatform = targetPlatform,
            mimeType = mimeType,
            filename = filename,
            byteSize = byteSize,
            textPreview = preview,
            createdAtMs = now,
            expiresAtMs = expiresAtMs,
        )
        return StoredRelayItem(
            metadata = metadata,
            text = text,
            dataBase64 = rawBase64,
        )

    }

    internal fun createBatch(
        device: PairedDevice,
        requests: List<RelayItemCreateRequest>,
        remainingBytes: Long,
    ): List<RelayItemMetadata> {
        if (requests.isEmpty()) return emptyList()
        val now = clockMs()
        val prepared = requests.map { prepare(device, it, now) }
        val bytes = prepared.sumOf { it.metadata.byteSize }
        if (bytes > remainingBytes) throw InvalidPayload(413, "relay_payload_too_large")
        if (bytes > maxTotalBytes || prepared.size > maxItems) {
            throw InvalidPayload(413, "relay_capacity_exceeded")
        }
        synchronized(lock) {
            pruneExpiredLocked(now)
            val iterator = items.entries.iterator()
            while (iterator.hasNext() && (items.size + prepared.size > maxItems || totalBytes + bytes > maxTotalBytes)) {
                val oldest = iterator.next().value
                iterator.remove()
                totalBytes = (totalBytes - oldest.metadata.byteSize).coerceAtLeast(0L)
            }
            prepared.forEach { items[it.metadata.id] = it }
            totalBytes += bytes
        }
        return prepared.map { it.metadata }
    }

    fun list(
        device: PairedDevice,
        sinceMs: Long = 0L,
        targetSelf: Boolean = false,
    ): RelayItemListResponse = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val filtered = items.values
            .asSequence()
            .map { it.metadata }
            .filter { it.createdAtMs > sinceMs }
            .filter { meta ->
                if (targetSelf) meta.isTarget(device) else meta.canAccess(device)
            }
            .sortedByDescending { it.createdAtMs }
            .toList()
        RelayItemListResponse(items = filtered, serverTimeMs = now)
    }

    fun get(id: String, device: PairedDevice): RelayItemFull? = read(id, device)

    internal fun getMetadata(id: String, device: PairedDevice): RelayItemMetadata? = synchronized(lock) {
        pruneExpiredLocked(clockMs())
        items[id]?.metadata?.takeIf { it.canAccess(device) }
    }

    /** Input admission has already authorized the paired sender for this reference. */
    internal fun getAcceptedAttachment(id: String): RelayItemFull? = read(id, null)

    private fun read(id: String, device: PairedDevice?): RelayItemFull? = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val stored = items[id.trim()] ?: return@synchronized null
        val m = stored.metadata
        if (device != null && !m.canAccess(device)) return@synchronized null
        RelayItemFull(
            id = m.id,
            kind = m.kind,
            sourceDeviceId = m.sourceDeviceId,
            sourceDeviceName = m.sourceDeviceName,
            sourcePlatform = m.sourcePlatform,
            targetDeviceId = m.targetDeviceId,
            targetPlatform = m.targetPlatform,
            mimeType = m.mimeType,
            filename = m.filename,
            byteSize = m.byteSize,
            textPreview = m.textPreview,
            createdAtMs = m.createdAtMs,
            expiresAtMs = m.expiresAtMs,
            text = stored.text,
            dataBase64 = stored.dataBase64,
        )
    }

    fun delete(id: String, device: PairedDevice): Boolean = deleteAndReturn(id, device) != null

    fun deleteAndReturn(id: String, device: PairedDevice): RelayItemMetadata? = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val removed = items[id.trim()]?.takeIf { it.metadata.canAccess(device) } ?: return@synchronized null
        items.remove(removed.metadata.id)
        totalBytes = (totalBytes - removed.metadata.byteSize).coerceAtLeast(0L)
        removed.metadata
    }

    private fun RelayItemMetadata.isTarget(device: PairedDevice): Boolean = when {
        targetDeviceId != null -> targetDeviceId == device.id
        targetPlatform != null -> targetPlatform == device.platform.trim().lowercase()
        else -> sourceDeviceId != device.id
    }

    private fun RelayItemMetadata.canAccess(device: PairedDevice): Boolean =
        sourceDeviceId == device.id || isTarget(device)

    private fun pruneExpiredLocked(now: Long) {
        val iterator = items.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next().value
            if (now >= entry.metadata.expiresAtMs) {
                iterator.remove()
                totalBytes = (totalBytes - entry.metadata.byteSize).coerceAtLeast(0L)
            }
        }
    }

    private fun generateId(): String {
        val bytes = ByteArray(12)
        secureRandom.nextBytes(bytes)
        return "rly_" + bytes.joinToString("") { "%02x".format(it) }
    }

    companion object {
        const val MAX_ITEM_BYTES: Long = 8L * 1024 * 1024
        const val MAX_TOTAL_BYTES: Long = 32L * 1024 * 1024
        const val MAX_ITEMS: Int = 64
        const val MAX_HTTP_BODY_BYTES: Int = 12 * 1024 * 1024
        const val MIN_TTL_SECONDS: Int = 1
        const val DEFAULT_TTL_SECONDS: Int = 900
        const val MAX_TTL_SECONDS: Int = 3600

        val ALLOWED_KINDS = setOf("clipboard", "image", "file", "video", "audio")
        private val MIME_TYPE = Regex("[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+")

        internal fun isValidMimeType(value: String): Boolean =
            value.length <= 128 && value.none(Char::isISOControl) && MIME_TYPE.matches(value.substringBefore(';').trim())
    }
}

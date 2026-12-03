package app.amber.cloud.gateway

import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import java.security.SecureRandom

@Serializable
data class HandoffMessageAttachment(
    val relayId: String,
    val mimeType: String,
    val name: String? = null,
)

@Serializable
data class HandoffRecentMessage(
    val role: String,
    val text: String = "",
    val attachments: List<HandoffMessageAttachment> = emptyList(),
)

@Serializable
data class HandoffCreateRequest(
    val kind: String? = null,
    val conversationId: String? = null,
    val sourceConversationId: String? = null,
    val targetConversationId: String? = null,
    val sourceDeviceName: String? = null,
    val workItemId: String? = null,
    val host: String = "cloud",
    val title: String? = null,
    val summary: String = "",
    val recentMessages: List<HandoffRecentMessage>? = null,
    val messages: List<HandoffRecentMessage>? = null,
    val pendingTask: String? = null,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
)

@Serializable
data class HandoffItem(
    val id: String,
    val kind: String = HandoffStore.KIND_CONTINUE,
    val conversationId: String? = null,
    val sourceConversationId: String? = null,
    val targetConversationId: String? = null,
    val workItemId: String? = null,
    val host: String,
    val title: String? = null,
    val summary: String,
    val recentMessages: List<HandoffRecentMessage> = emptyList(),
    val messages: List<HandoffRecentMessage> = emptyList(),
    val pendingTask: String? = null,
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val sourcePlatform: String,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val createdAtMs: Long,
    val expiresAtMs: Long,
)

@Serializable
data class HandoffListResponse(
    val items: List<HandoffItem>,
    val serverTimeMs: Long,
)

@Serializable
data class HandoffDeleteResponse(
    val deleted: Boolean,
    val id: String,
)

sealed interface HandoffCreateOutcome {
    data class Created(val item: HandoffItem) : HandoffCreateOutcome
    data class Invalid(val statusCode: Int, val error: String) : HandoffCreateOutcome
}

/**
 * Bounded TTL store for one-click cross-device conversation handoff (`/v2/handoff`).
 *
 * - TTL: 900s ([TTL_SECONDS])
 * - Bounded capacity: max 32 items ([MAX_ITEMS])
 * - Strict sender/target authorization matching [RelayStore].
 */
class HandoffStore(
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val maxItems: Int = MAX_ITEMS,
    private val ttlSeconds: Long = TTL_SECONDS,
    private val relayStore: RelayStore? = null,
) {
    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val items = LinkedHashMap<String, HandoffItem>()

    fun create(device: PairedDevice, request: HandoffCreateRequest): HandoffCreateOutcome {
        val kind = request.kind?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: KIND_CONTINUE
        if (kind !in ALLOWED_KINDS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_kind")
        }
        val host = request.host.trim().lowercase()
        if (host !in ALLOWED_HOSTS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_host")
        }
        val usesContractFields = request.sourceConversationId != null || request.sourceDeviceName != null ||
            request.messages != null || request.pendingTask != null ||
            request.kind != null || request.targetConversationId != null
        val summary = CredentialRedactor.redact(request.summary).trim().take(
            if (usesContractFields) MAX_CONTRACT_SUMMARY_CHARS else MAX_SUMMARY_CHARS,
        )
        if (summary.isEmpty()) {
            return HandoffCreateOutcome.Invalid(400, "empty_handoff_summary")
        }
        val targetDeviceId = request.targetDeviceId?.trim()?.takeIf { it.isNotEmpty() }
        if (targetDeviceId != null && (targetDeviceId.length > 128 || targetDeviceId.any(Char::isISOControl))) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_device")
        }
        val targetPlatform = request.targetPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (targetPlatform != null && targetPlatform !in DeviceToolMailbox.ALLOWED_PLATFORMS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_platform")
        }
        val targetConversationId = request.targetConversationId?.trim()?.takeIf { it.isNotEmpty() }
        if (targetConversationId != null && (targetConversationId.length > 128 || targetConversationId.any(Char::isISOControl))) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_conversation_id")
        }
        val conversationId = request.sourceConversationId?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
            ?: request.conversationId?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val sourceDeviceName = request.sourceDeviceName?.let { CredentialRedactor.redact(it) }
            ?.replace('\r', ' ')
            ?.replace('\n', ' ')
            ?.trim()
            ?.take(64)
            ?.takeIf { it.isNotEmpty() }
            ?: CredentialRedactor.redact(device.name).take(64)
        val workItemId = request.workItemId?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val title = request.title?.let { CredentialRedactor.redact(it) }
            ?.replace('\r', ' ')
            ?.replace('\n', ' ')
            ?.trim()
            ?.take(MAX_TITLE_CHARS)
            ?.takeIf { it.isNotEmpty() }
        val pendingTask = request.pendingTask?.let { CredentialRedactor.redact(it) }
            ?.trim()
            ?.take(MAX_PENDING_TASK_CHARS)
            ?.takeIf { it.isNotEmpty() }

        val rawMessages = request.messages ?: request.recentMessages.orEmpty()
        val legacyMessages = request.messages == null
        val boundedMessages = if (legacyMessages) {
            if (rawMessages.size > MAX_LEGACY_MESSAGES) {
                return HandoffCreateOutcome.Invalid(400, "too_many_recent_messages")
            }
            rawMessages
        } else {
            // Contract: keep up to 30 newest messages instead of rejecting >30 with 400.
            if (rawMessages.size > MAX_RECENT_MESSAGES) rawMessages.takeLast(MAX_RECENT_MESSAGES) else rawMessages
        }
        val cleanMessages = boundedMessages.mapNotNull { msg ->
            val role = msg.role.trim().lowercase()
            if (role != "user" && role != "assistant" && !(legacyMessages && role == "system")) {
                return HandoffCreateOutcome.Invalid(400, "invalid_message_role")
            }
            val attachments = if (legacyMessages) emptyList() else msg.attachments
            if (attachments.size > MAX_ATTACHMENTS_PER_MESSAGE) {
                return HandoffCreateOutcome.Invalid(400, "too_many_attachments")
            }
            val cleanAttachments = attachments.map { att ->
                val relayId = att.relayId.trim()
                if (relayId.isEmpty() || relayId.length > 128 || relayId.any(Char::isISOControl)) {
                    return HandoffCreateOutcome.Invalid(400, "invalid_attachment_relay_id")
                }
                val mimeType = att.mimeType.trim()
                if (!RelayStore.isValidMimeType(mimeType)) {
                    return HandoffCreateOutcome.Invalid(400, "invalid_attachment_mime_type")
                }
                val relay = relayStore?.getMetadata(relayId, device)
                    ?: return HandoffCreateOutcome.Invalid(400, "invalid_attachment_relay_id")
                val reachesRecipient = when {
                    relay.targetDeviceId != null -> targetDeviceId == relay.targetDeviceId
                    relay.targetPlatform != null -> targetDeviceId == null && targetPlatform == relay.targetPlatform
                    else -> true
                }
                if (!reachesRecipient || relay.mimeType != mimeType) {
                    return HandoffCreateOutcome.Invalid(400, "invalid_attachment_relay_id")
                }
                val cleanName = att.name?.let { CredentialRedactor.redact(it) }
                    ?.replace('\r', ' ')
                    ?.replace('\n', ' ')
                    ?.trim()
                    ?.take(200)
                    ?.takeIf { it.isNotEmpty() }
                HandoffMessageAttachment(
                    relayId = relayId,
                    mimeType = mimeType,
                    name = cleanName,
                )
            }
            val cleanText = CredentialRedactor.redact(msg.text).trim()
            val text = if (legacyMessages) cleanText.take(MAX_LEGACY_MESSAGE_TEXT_CHARS) else cleanText
            if (text.isEmpty() && cleanAttachments.isEmpty()) {
                null
            } else {
                HandoffRecentMessage(role = role, text = text, attachments = cleanAttachments)
            }
        }

        val now = clockMs()
        val item = HandoffItem(
            id = generateId(),
            kind = kind,
            conversationId = conversationId,
            sourceConversationId = conversationId,
            targetConversationId = targetConversationId,
            workItemId = workItemId,
            host = host,
            title = title,
            summary = summary,
            recentMessages = if (legacyMessages) cleanMessages else cleanMessages
                .filter { it.text.isNotEmpty() }
                .takeLast(MAX_LEGACY_MESSAGES)
                .map { HandoffRecentMessage(role = it.role, text = it.text.take(MAX_LEGACY_MESSAGE_TEXT_CHARS)) },
            messages = cleanMessages,
            pendingTask = pendingTask,
            sourceDeviceId = device.id,
            sourceDeviceName = sourceDeviceName,
            sourcePlatform = device.platform.trim().lowercase().ifEmpty { "ios" },
            targetDeviceId = targetDeviceId,
            targetPlatform = targetPlatform,
            createdAtMs = now,
            expiresAtMs = now + ttlSeconds * 1_000L,
        )

        synchronized(lock) {
            pruneExpiredLocked(now)
            if (items.size >= maxItems) {
                // A busy device replaces its own oldest entry before displacing another device's handoff.
                val evictedId = items.values.firstOrNull { it.sourceDeviceId == device.id }?.id ?: items.keys.first()
                items.remove(evictedId)
            }
            items[item.id] = item
        }
        return HandoffCreateOutcome.Created(item)
    }

    fun listLatestForTarget(device: PairedDevice, sinceMs: Long = 0L): HandoffListResponse = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val matched = items.values
            .asSequence()
            .filter { it.createdAtMs > sinceMs }
            .filter { it.isTarget(device) }
            .sortedByDescending { it.createdAtMs }
            .toList()
        HandoffListResponse(items = matched, serverTimeMs = now)
    }

    fun delete(id: String, device: PairedDevice): Boolean = deleteAndReturn(id, device) != null

    internal fun getForTarget(id: String, device: PairedDevice): HandoffItem? = synchronized(lock) {
        pruneExpiredLocked(clockMs())
        items[id]?.takeIf { it.isTarget(device) }
    }

    fun deleteAndReturn(id: String, device: PairedDevice): HandoffItem? = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val existing = items[id.trim()] ?: return@synchronized null
        if (!existing.canAccess(device)) return@synchronized null
        items.remove(existing.id)
        existing
    }

    private fun HandoffItem.isTarget(device: PairedDevice): Boolean = when {
        targetDeviceId != null -> targetDeviceId == device.id
        targetPlatform != null -> targetPlatform == device.platform.trim().lowercase() && sourceDeviceId != device.id
        else -> sourceDeviceId != device.id
    }

    private fun HandoffItem.canAccess(device: PairedDevice): Boolean =
        sourceDeviceId == device.id || isTarget(device)

    private fun pruneExpiredLocked(now: Long) {
        val iterator = items.entries.iterator()
        while (iterator.hasNext()) {
            if (now >= iterator.next().value.expiresAtMs) {
                iterator.remove()
            }
        }
    }

    private fun generateId(): String {
        val bytes = ByteArray(12)
        secureRandom.nextBytes(bytes)
        return "hnd_" + bytes.joinToString("") { "%02x".format(it) }
    }

    companion object {
        const val TTL_SECONDS: Long = 900L
        const val MAX_ITEMS: Int = 32
        const val MAX_HTTP_BODY_BYTES: Int = 256 * 1024
        const val MAX_TITLE_CHARS: Int = 160
        const val MAX_SUMMARY_CHARS: Int = 2_000
        private const val MAX_CONTRACT_SUMMARY_CHARS: Int = 800
        const val MAX_PENDING_TASK_CHARS: Int = 1_000
        const val MAX_RECENT_MESSAGES: Int = 30
        private const val MAX_LEGACY_MESSAGES: Int = 12
        private const val MAX_LEGACY_MESSAGE_TEXT_CHARS: Int = 1_000
        const val MAX_ATTACHMENTS_PER_MESSAGE: Int = 10

        const val KIND_CONTINUE: String = "continue"
        const val KIND_RETURN_RESULT: String = "return_result"
        val ALLOWED_KINDS: Set<String> = setOf(KIND_CONTINUE, KIND_RETURN_RESULT)
        val ALLOWED_HOSTS: Set<String> = setOf("cloud", "mac", "local")
    }
}

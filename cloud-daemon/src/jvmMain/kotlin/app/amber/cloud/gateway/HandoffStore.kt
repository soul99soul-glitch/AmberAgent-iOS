package app.amber.cloud.gateway

import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import java.security.SecureRandom

@Serializable
data class HandoffRecentMessage(
    val role: String,
    val text: String,
)

@Serializable
data class HandoffAttachment(
    val relayId: String,
    val mimeType: String,
    val name: String,
)

@Serializable
data class HandoffMessage(
    val role: String,
    val text: String = "",
    val attachments: List<HandoffAttachment>? = null,
)

@Serializable
data class HandoffToolSummary(
    val toolName: String,
    val status: String,
    val summary: String,
    val timestampMs: Long = 0L,
)

@Serializable
data class HandoffArtifactRef(
    val id: String,
    val kind: String,
    val title: String,
    val relayId: String? = null,
    val mimeType: String? = null,
    val previewText: String? = null,
)

@Serializable
data class HandoffContinuityPacket(
    val mode: String = "explicit_handoff",
    val topicTitle: String? = null,
    val whatJustHappened: String = "",
    val toolSummaries: List<HandoffToolSummary> = emptyList(),
    val artifactRefs: List<HandoffArtifactRef> = emptyList(),
    val workingMemories: List<String> = emptyList(),
    val openLoops: List<String> = emptyList(),
    val memoryRev: Long? = null,
    val soulRev: Long? = null,
    val activeTaskStatus: String? = null,
    val activeTaskLabel: String? = null,
)

@Serializable
data class HandoffCreateRequest(
    val conversationId: String? = null,
    val workItemId: String? = null,
    val host: String = "cloud",
    val title: String? = null,
    val summary: String = "",
    val recentMessages: List<HandoffRecentMessage>? = null,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val continuity: HandoffContinuityPacket? = null,
    val kind: String? = null,
    val sourceConversationId: String? = null,
    val targetConversationId: String? = null,
    val messages: List<HandoffMessage>? = null,
    val pendingTask: String? = null,
    val sourceDeviceName: String? = null,
)

@Serializable
data class HandoffItem(
    val id: String,
    val conversationId: String? = null,
    val workItemId: String? = null,
    val host: String,
    val title: String? = null,
    val summary: String,
    val recentMessages: List<HandoffRecentMessage> = emptyList(),
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val sourcePlatform: String,
    val targetDeviceId: String? = null,
    val targetPlatform: String? = null,
    val createdAtMs: Long,
    val expiresAtMs: Long,
    val continuity: HandoffContinuityPacket? = null,
    val kind: String? = null,
    val sourceConversationId: String? = null,
    val targetConversationId: String? = null,
    val messages: List<HandoffMessage>? = null,
    val pendingTask: String? = null,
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
) {
    private val lock = Any()
    private val secureRandom = SecureRandom()
    private val items = LinkedHashMap<String, HandoffItem>()

    fun create(device: PairedDevice, request: HandoffCreateRequest): HandoffCreateOutcome {
        val kind = request.kind?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (kind != null && kind != "continue" && kind != "return_result") {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_kind")
        }
        val host = request.host.trim().lowercase()
        if (host !in ALLOWED_HOSTS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_host")
        }
        val sanitizedContinuity = request.continuity?.let {
            sanitizeContinuityPacket(it, defaultMode = "explicit_handoff")
        }
        val summary = redactContinuityText(request.summary).trim().take(MAX_SUMMARY_CHARS)
            .ifEmpty { sanitizedContinuity?.whatJustHappened?.take(MAX_SUMMARY_CHARS).orEmpty() }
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
        val targetConversation = request.targetConversationId?.trim()
        if (targetConversation?.hasControlCharacters() == true) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_conversation")
        }
        val targetConversationId = targetConversation?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        if (kind == "return_result" && (targetDeviceId == null || targetConversationId == null)) {
            return HandoffCreateOutcome.Invalid(400, "missing_return_result_target")
        }
        val legacyConversationId = request.conversationId?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        val explicitSourceConversationId = request.sourceConversationId?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        val pendingTask = request.pendingTask?.let { sanitizeHandoffText(it, 600) }?.takeIf { it.isNotEmpty() }
        val workItemId = request.workItemId?.let(::redactContinuityText)?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val title = request.title?.let(::redactContinuityText)
            ?.replace('\r', ' ')
            ?.replace('\n', ' ')
            ?.trim()
            ?.take(MAX_TITLE_CHARS)
            ?.takeIf { it.isNotEmpty() }

        val rawMessages = request.recentMessages.orEmpty()
        if (rawMessages.size > MAX_RECENT_MESSAGES) {
            return HandoffCreateOutcome.Invalid(400, "too_many_recent_messages")
        }
        val cleanMessages = rawMessages.mapNotNull { msg ->
            val role = msg.role.trim().lowercase()
            if (role !in ALLOWED_MESSAGE_ROLES) {
                return HandoffCreateOutcome.Invalid(400, "invalid_message_role")
            }
            val text = redactContinuityText(msg.text).trim().take(MAX_MESSAGE_TEXT_CHARS)
            if (text.isEmpty()) null else HandoffRecentMessage(role = role, text = text)
        }

        val richMessages = request.messages.orEmpty()
        if (richMessages.size > MAX_RICH_MESSAGES) {
            return HandoffCreateOutcome.Invalid(400, "too_many_messages")
        }
        val cleanRichMessages = richMessages.mapNotNull { message ->
            val role = message.role.trim().lowercase()
            if (role != "user" && role != "assistant") {
                return HandoffCreateOutcome.Invalid(400, "invalid_message_role")
            }
            val attachments = message.attachments.orEmpty()
            if (attachments.size > MAX_MESSAGE_ATTACHMENTS) {
                return HandoffCreateOutcome.Invalid(400, "too_many_attachments")
            }
            val cleanAttachments = attachments.map { attachment ->
                val relayId = attachment.relayId.trim()
                val mimeType = attachment.mimeType.trim()
                val name = sanitizeHandoffText(attachment.name, 255, singleLine = true)
                if (relayId.length !in 1..128 || relayId.hasControlCharacters() ||
                    mimeType.length !in 1..128 || name.isEmpty()
                ) {
                    return HandoffCreateOutcome.Invalid(400, "invalid_attachment")
                }
                HandoffAttachment(relayId, mimeType, name)
            }
            val text = sanitizeHandoffText(message.text, MAX_RICH_MESSAGE_TEXT_CHARS)
            if (text.isEmpty() && cleanAttachments.isEmpty()) null
            else HandoffMessage(role, text, cleanAttachments.takeIf { it.isNotEmpty() })
        }
        val recentMessages = cleanMessages.ifEmpty {
            cleanRichMessages.filter { it.text.isNotEmpty() }.takeLast(10).map {
                HandoffRecentMessage(it.role, it.text.takeHandoffCharacters(MAX_MESSAGE_TEXT_CHARS))
            }
        }

        val now = clockMs()
        val item = HandoffItem(
            id = generateId(),
            conversationId = legacyConversationId ?: explicitSourceConversationId,
            workItemId = workItemId,
            host = host,
            title = title,
            summary = summary,
            recentMessages = recentMessages,
            sourceDeviceId = device.id,
            sourceDeviceName = sanitizeHandoffText(device.name, 64, singleLine = true).ifEmpty { device.id },
            sourcePlatform = device.platform.trim().lowercase().ifEmpty { "ios" },
            targetDeviceId = targetDeviceId,
            targetPlatform = targetPlatform,
            createdAtMs = now,
            expiresAtMs = now + ttlSeconds * 1_000L,
            continuity = sanitizedContinuity,
            kind = kind,
            sourceConversationId = explicitSourceConversationId ?: legacyConversationId,
            targetConversationId = targetConversationId,
            messages = request.messages?.let { cleanRichMessages },
            pendingTask = pendingTask,
        )

        synchronized(lock) {
            pruneExpiredLocked(now)
            val iterator = items.entries.iterator()
            while (iterator.hasNext() && items.size >= maxItems) {
                iterator.next()
                iterator.remove()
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

    fun delete(id: String, device: PairedDevice): Boolean = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val existing = items[id.trim()] ?: return@synchronized false
        if (!existing.canAccess(device)) return@synchronized false
        items.remove(existing.id)
        true
    }

    private fun HandoffItem.isTarget(device: PairedDevice): Boolean =
        sourceDeviceId != device.id &&
            (if (targetDeviceId != null) targetDeviceId == device.id
             else targetPlatform == null || targetPlatform == device.platform.trim().lowercase())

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
        const val MAX_RECENT_MESSAGES: Int = 12
        const val MAX_MESSAGE_TEXT_CHARS: Int = 1_000
        private const val MAX_RICH_MESSAGES: Int = 30
        private const val MAX_MESSAGE_ATTACHMENTS: Int = 8
        private const val MAX_RICH_MESSAGE_TEXT_CHARS: Int = 4_000
        const val MAX_CONTINUITY_WHAT_HAPPENED_CHARS: Int = 600
        const val MAX_CONTINUITY_TOOL_SUMMARIES: Int = 6
        const val MAX_CONTINUITY_ARTIFACT_REFS: Int = 6
        const val MAX_CONTINUITY_WORKING_MEMORIES: Int = 6
        const val MAX_CONTINUITY_OPEN_LOOPS: Int = 5

        val ALLOWED_HOSTS: Set<String> = setOf("cloud", "mac", "local")
        val ALLOWED_MESSAGE_ROLES: Set<String> = setOf("user", "assistant", "system")
        val ALLOWED_CONTINUITY_MODES: Set<String> = setOf("explicit_handoff", "passive_checkpoint")
        val ALLOWED_ACTIVE_TASK_STATUSES: Set<String> = setOf("idle", "running", "waiting_approval")

        fun sanitizeContinuityPacket(
            packet: HandoffContinuityPacket,
            defaultMode: String = "explicit_handoff",
        ): HandoffContinuityPacket {
            val mode = packet.mode.trim().lowercase().takeIf { it in ALLOWED_CONTINUITY_MODES } ?: defaultMode
            val topicTitle = packet.topicTitle?.let { redactContinuityText(it) }
                ?.replace('\r', ' ')
                ?.replace('\n', ' ')
                ?.trim()
                ?.take(MAX_TITLE_CHARS)
                ?.takeIf { it.isNotEmpty() }
            val whatJustHappened = redactContinuityText(packet.whatJustHappened)
                .trim()
                .take(MAX_CONTINUITY_WHAT_HAPPENED_CHARS)
            val toolSummaries = packet.toolSummaries
                .take(MAX_CONTINUITY_TOOL_SUMMARIES)
                .mapNotNull { item ->
                    val toolName = redactContinuityText(item.toolName).trim().take(64)
                    val status = redactContinuityText(item.status).trim().lowercase().take(32)
                    val summary = redactContinuityText(item.summary).trim().take(200)
                    if (toolName.isEmpty() && summary.isEmpty()) null
                    else HandoffToolSummary(
                        toolName = toolName.ifEmpty { "tool" },
                        status = status.ifEmpty { "completed" },
                        summary = summary,
                        timestampMs = item.timestampMs.coerceAtLeast(0L),
                    )
                }
            val artifactRefs = packet.artifactRefs
                .take(MAX_CONTINUITY_ARTIFACT_REFS)
                .mapNotNull { ref ->
                    val id = redactContinuityText(ref.id).trim().take(128)
                    val kind = redactContinuityText(ref.kind).trim().lowercase().take(32)
                    val title = redactContinuityText(ref.title).replace('\r', ' ').replace('\n', ' ').trim().take(160)
                    if (id.isEmpty() && title.isEmpty()) null
                    else HandoffArtifactRef(
                        id = id.ifEmpty { title.take(64) },
                        kind = kind.ifEmpty { "file" },
                        title = title.ifEmpty { id },
                        relayId = ref.relayId?.let(::redactContinuityText)?.trim()?.takeIf { it.isNotEmpty() }?.take(128),
                        mimeType = ref.mimeType?.let(::redactContinuityText)?.trim()?.takeIf { it.isNotEmpty() }?.take(96),
                        previewText = ref.previewText?.let { redactContinuityText(it) }?.trim()?.take(240)?.takeIf { it.isNotEmpty() },
                    )
                }
            val workingMemories = packet.workingMemories
                .mapNotNull { redactContinuityText(it).replace('\r', ' ').replace('\n', ' ').trim().take(200).takeIf(String::isNotEmpty) }
                .take(MAX_CONTINUITY_WORKING_MEMORIES)
            val openLoops = packet.openLoops
                .mapNotNull { redactContinuityText(it).replace('\r', ' ').replace('\n', ' ').trim().take(200).takeIf(String::isNotEmpty) }
                .take(MAX_CONTINUITY_OPEN_LOOPS)
            val activeTaskStatus = packet.activeTaskStatus?.trim()?.lowercase()?.takeIf { it in ALLOWED_ACTIVE_TASK_STATUSES }
            val activeTaskLabel = packet.activeTaskLabel?.let { redactContinuityText(it) }
                ?.replace('\r', ' ')
                ?.replace('\n', ' ')
                ?.trim()
                ?.take(120)
                ?.takeIf { it.isNotEmpty() }
            return HandoffContinuityPacket(
                mode = mode,
                topicTitle = topicTitle,
                whatJustHappened = whatJustHappened,
                toolSummaries = toolSummaries,
                artifactRefs = artifactRefs,
                workingMemories = workingMemories,
                openLoops = openLoops,
                memoryRev = packet.memoryRev?.takeIf { it >= 0L },
                soulRev = packet.soulRev?.takeIf { it >= 0L },
                activeTaskStatus = activeTaskStatus,
                activeTaskLabel = activeTaskLabel,
            )
        }
    }
}

private val googleAuthorizationKey = Regex("""(?<![A-Za-z0-9_])AQ\.[A-Za-z0-9_-]{20,}(?:\.[A-Za-z0-9_-]+)*""")
private val handoffCharacter = Regex("""\X""")

internal fun redactContinuityText(text: String): String =
    CredentialRedactor.redact(googleAuthorizationKey.replace(text, CredentialRedactor.MASK))

private fun sanitizeHandoffText(text: String, limit: Int, singleLine: Boolean = false): String {
    val redacted = redactContinuityText(text)
    val normalized = if (singleLine) redacted.replace('\r', ' ').replace('\n', ' ') else redacted
    return normalized.trim().takeHandoffCharacters(limit)
}

// Match Swift's Character-based limits on the wire, including emoji and combining marks.
private fun String.takeHandoffCharacters(limit: Int): String {
    if (length <= limit) return this
    val last = handoffCharacter.findAll(this).take(limit).last()
    return substring(0, last.range.last + 1)
}

private fun String.hasControlCharacters(): Boolean = codePoints().anyMatch { codePoint ->
    Character.isISOControl(codePoint) || Character.getType(codePoint) == Character.FORMAT.toInt()
}

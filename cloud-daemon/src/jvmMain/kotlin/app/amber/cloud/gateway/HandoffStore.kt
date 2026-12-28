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
    val continuity: HandoffContinuityPacket? = null,
    val roundtripId: String? = null,
    val autoReturn: Boolean = false,
    val phase: String? = null,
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
    val continuity: HandoffContinuityPacket? = null,
    val roundtripId: String? = null,
    val autoReturn: Boolean = false,
    val phase: String? = null,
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
    internal data class InboxState(val read: Boolean = false, val archived: Boolean = false, val resolved: Boolean = false)
    // Broadcast handoffs have a separate view per recipient, with the same lifetime as the handoff.
    private val inbox = mutableMapOf<String, MutableMap<String, InboxState>>()

    internal fun inboxState(id: String, device: PairedDevice, action: String): InboxState? = synchronized(lock) {
        if (getForTarget(id, device) == null) return null
        val current = inbox[id]?.get(device.id) ?: InboxState()
        val next = when (action) {
            "mark_read" -> current.copy(read = true)
            "archive" -> current.copy(archived = true)
            "unarchive" -> current.copy(archived = false)
            "resolve" -> current.copy(read = true, resolved = true)
            else -> return current
        }
        if (next != current) inbox.getOrPut(id) { mutableMapOf() }[device.id] = next
        next
    }

    fun create(
        device: PairedDevice,
        request: HandoffCreateRequest,
        enqueue: Boolean = true,
        beforeDelivery: ((HandoffItem) -> Boolean)? = null,
    ): HandoffCreateOutcome {
        val kind = request.kind?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: KIND_CONTINUE
        if (kind !in ALLOWED_KINDS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_kind")
        }
        val host = request.host.trim().lowercase()
        if (host !in ALLOWED_HOSTS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_handoff_host")
        }
        val sanitizedContinuity = request.continuity?.let {
            sanitizeContinuityPacket(it, defaultMode = "explicit_handoff")
        }
        val usesContractFields = request.sourceConversationId != null || request.sourceDeviceName != null ||
            request.messages != null || request.pendingTask != null ||
            request.kind != null || request.targetConversationId != null ||
            request.roundtripId != null || request.autoReturn
        val summaryLimit = if (usesContractFields) MAX_CONTRACT_SUMMARY_CHARS else MAX_SUMMARY_CHARS
        val summary = redactContinuityText(request.summary).trim().take(summaryLimit)
            .ifEmpty { sanitizedContinuity?.whatJustHappened?.take(summaryLimit).orEmpty() }
        if (summary.isEmpty()) {
            return HandoffCreateOutcome.Invalid(400, "empty_handoff_summary")
        }
        val rawRoundtripId = request.roundtripId
        if (rawRoundtripId != null && rawRoundtripId.hasControlCharacters()) {
            return HandoffCreateOutcome.Invalid(400, "invalid_roundtrip_id")
        }
        val roundtripId = rawRoundtripId?.trim()?.takeIf { it.isNotEmpty() }
        if (roundtripId != null && roundtripId.length > 128) {
            return HandoffCreateOutcome.Invalid(400, "invalid_roundtrip_id")
        }
        if (request.phase != null && (kind != KIND_RETURN_RESULT || request.phase !in setOf("completed", "failed", "cancelled"))) {
            return HandoffCreateOutcome.Invalid(400, "invalid_return_phase")
        }
        val autoReturn = if (kind == KIND_RETURN_RESULT) false else request.autoReturn
        val targetDeviceId = request.targetDeviceId?.trim()?.takeIf { it.isNotEmpty() }
        if (targetDeviceId != null && (targetDeviceId.length > 128 || targetDeviceId.hasControlCharacters())) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_device")
        }
        val targetPlatform = request.targetPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (targetPlatform != null && targetPlatform !in DeviceToolMailbox.ALLOWED_PLATFORMS) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_platform")
        }
        val rawTargetConversation = request.targetConversationId?.trim()
        if (rawTargetConversation != null && (rawTargetConversation.length > 128 || rawTargetConversation.hasControlCharacters())) {
            return HandoffCreateOutcome.Invalid(400, "invalid_target_conversation_id")
        }
        val targetConversationId = rawTargetConversation?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        if (kind == KIND_RETURN_RESULT && (targetDeviceId == null || targetConversationId == null)) {
            return HandoffCreateOutcome.Invalid(400, "missing_return_result_target")
        }
        val legacyConversationId = request.conversationId?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        val explicitSourceConversationId = request.sourceConversationId?.let { sanitizeHandoffText(it, 128) }?.takeIf { it.isNotEmpty() }
        val resolvedSourceConversationId = explicitSourceConversationId ?: legacyConversationId
        if (kind == KIND_CONTINUE && autoReturn) {
            if (targetDeviceId == null) {
                return HandoffCreateOutcome.Invalid(400, "missing_roundtrip_target")
            }
            if (resolvedSourceConversationId == null) {
                return HandoffCreateOutcome.Invalid(400, "missing_roundtrip_source")
            }
        }
        val sourceDeviceName = request.sourceDeviceName?.let { sanitizeHandoffText(it, 64, singleLine = true) }
            ?.takeIf { it.isNotEmpty() }
            ?: sanitizeHandoffText(device.name, 64, singleLine = true).ifEmpty { device.id }
        val workItemId = request.workItemId?.let(::redactContinuityText)?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        val title = request.title?.let(::redactContinuityText)
            ?.replace('\r', ' ')
            ?.replace('\n', ' ')
            ?.trim()
            ?.take(MAX_TITLE_CHARS)
            ?.takeIf { it.isNotEmpty() }
        val pendingTask = request.pendingTask?.let { sanitizeHandoffText(it, MAX_PENDING_TASK_CHARS) }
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
                if (relayId.isEmpty() || relayId.length > 128 || relayId.hasControlCharacters()) {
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
                val cleanName = att.name?.let { sanitizeHandoffText(it, 200, singleLine = true) }
                    ?.takeIf { it.isNotEmpty() }
                HandoffMessageAttachment(
                    relayId = relayId,
                    mimeType = mimeType,
                    name = cleanName,
                )
            }
            val text = if (legacyMessages) {
                sanitizeHandoffText(msg.text, MAX_MESSAGE_TEXT_CHARS)
            } else {
                sanitizeHandoffText(msg.text, MAX_RICH_MESSAGE_TEXT_CHARS)
            }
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
            conversationId = legacyConversationId ?: explicitSourceConversationId,
            sourceConversationId = resolvedSourceConversationId,
            targetConversationId = targetConversationId,
            workItemId = workItemId,
            host = host,
            title = title,
            summary = summary,
            recentMessages = if (legacyMessages) cleanMessages else cleanMessages
                .filter { it.text.isNotEmpty() }
                .takeLast(MAX_LEGACY_MESSAGES)
                .map { HandoffRecentMessage(role = it.role, text = it.text.takeHandoffCharacters(MAX_MESSAGE_TEXT_CHARS)) },
            messages = cleanMessages,
            pendingTask = pendingTask,
            sourceDeviceId = device.id,
            sourceDeviceName = sourceDeviceName,
            sourcePlatform = device.platform.trim().lowercase().ifEmpty { "ios" },
            targetDeviceId = targetDeviceId,
            targetPlatform = targetPlatform,
            createdAtMs = now,
            expiresAtMs = now + if (kind == KIND_RETURN_RESULT && roundtripId != null) TASK_RETENTION_MS else ttlSeconds * 1_000L,
            continuity = sanitizedContinuity,
            roundtripId = roundtripId,
            autoReturn = autoReturn,
            phase = request.phase,
        )

        if (beforeDelivery?.invoke(item) == false) return HandoffCreateOutcome.Invalid(409, "roundtrip_conflict")
        if (!enqueue) return HandoffCreateOutcome.Created(item)
        synchronized(lock) {
            pruneExpiredLocked(now)
            if (items.size >= maxItems) {
                // A busy device replaces its own oldest entry before displacing another device's handoff.
                val evictedId = items.values.firstOrNull { it.sourceDeviceId == device.id }?.id ?: items.keys.first()
                items.remove(evictedId)
                inbox.remove(evictedId)
            }
            items[item.id] = item
        }
        return HandoffCreateOutcome.Created(item)
    }

    internal fun restorePackets(packets: List<HandoffItem>) = synchronized(lock) {
        val now = clockMs()
        for (item in packets.take(maxItems - items.size).asReversed()) {
            if (item.expiresAtMs > now) items[item.id] = item
        }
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

    fun deleteAndReturn(
        id: String, device: PairedDevice, beforeRemove: (HandoffItem) -> Unit = {},
    ): HandoffItem? = synchronized(lock) {
        val now = clockMs()
        pruneExpiredLocked(now)
        val existing = items[id.trim()] ?: return@synchronized null
        if (!existing.canAccess(device)) return@synchronized null
        beforeRemove(existing)
        items.remove(existing.id)
        inbox.remove(existing.id)
        existing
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
            val item = iterator.next().value
            if (now >= item.expiresAtMs) {
                inbox.remove(item.id)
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
        const val MAX_MESSAGE_TEXT_CHARS: Int = 1_000
        private const val MAX_RICH_MESSAGE_TEXT_CHARS: Int = 4_000
        const val MAX_ATTACHMENTS_PER_MESSAGE: Int = 10
        const val MAX_CONTINUITY_WHAT_HAPPENED_CHARS: Int = 600
        const val MAX_CONTINUITY_TOOL_SUMMARIES: Int = 6
        const val MAX_CONTINUITY_ARTIFACT_REFS: Int = 6
        const val MAX_CONTINUITY_WORKING_MEMORIES: Int = 6
        const val MAX_CONTINUITY_OPEN_LOOPS: Int = 5

        const val KIND_CONTINUE: String = "continue"
        const val KIND_RETURN_RESULT: String = "return_result"
        val ALLOWED_KINDS: Set<String> = setOf(KIND_CONTINUE, KIND_RETURN_RESULT)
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

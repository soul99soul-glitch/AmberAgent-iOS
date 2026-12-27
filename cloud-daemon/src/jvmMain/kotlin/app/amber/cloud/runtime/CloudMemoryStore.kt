package app.amber.cloud.runtime

import app.amber.cloud.agents.AgentMemoryPolicy
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.proactive.ProactiveFilePersistence
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.core.memory.model.MemoryRecord
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import java.util.UUID
import kotlin.math.abs

@Serializable
data class SyncMemoryDto(
    val uid: String,
    val rev: Long = 0L,
    val scope: String,
    val kind: String,
    val content: String,
    val pinned: Boolean = false,
    val archived: Boolean = false,
    val deleted: Boolean = false,
    val expiresAt: Long? = null,
    val confidence: Double = 1.0,
    val createdAtMs: Long = 0L,
    val updatedAtMs: Long = 0L,
    val originDeviceId: String = "",
    val originDeviceName: String = "",
    val agentId: String = GLOBAL_MEMORY_AGENT_ID,
)

@Serializable
data class MemoryChangesResponseDto(
    val items: List<SyncMemoryDto>,
    val nextRev: Long,
    val hasMore: Boolean,
    val resetRequired: Boolean = false,
)

@Serializable
data class MemoryBatchOpDto(
    val opId: String,
    val uid: String,
    val baseRev: Long = 0L,
    val op: String,
    val record: SyncMemoryDto? = null,
)

@Serializable
data class MemoryBatchRequestDto(
    val ops: List<MemoryBatchOpDto>,
)

@Serializable
data class MemoryBatchOpResultDto(
    val opId: String,
    val uid: String,
    val status: String,
    val rev: Long,
    val canonicalUid: String? = null,
    val current: SyncMemoryDto? = null,
    val reason: String? = null,
)

@Serializable
data class MemoryBatchResponseDto(
    val results: List<MemoryBatchOpResultDto>,
    val memoryRev: Long,
) {
    // Duplicate canonicalization can change pinned/confidence without an "applied" receipt.
    @Transient internal var revisionChanged: Boolean = false
}

@Serializable
internal data class ScopedCloudMemory(
    val agentId: String = GLOBAL_MEMORY_AGENT_ID,
    val record: MemoryRecord,
    val tags: List<String> = emptyList(),
    val uid: String = "",
    val rev: Long = 0L,
    val firstUnchangedRev: Long? = null,
    val deleted: Boolean = false,
    val deletedAtMs: Long? = null,
    val originDeviceId: String = "cloud",
    val originDeviceName: String = "",
)

@Serializable
private data class CloudMemoryEnvelope(
    val schemaVersion: Int = 2,
    val memoryRev: Long = 0L,
    val tombstoneWatermarkRev: Long = 0L,
    val entries: List<ScopedCloudMemory> = emptyList(),
    val lastTidyDay: Long? = null,
)

/**
 * Persistent memory and identity (`SOUL.md` + `agent-memories.json`) store for `amberd`.
 *
 * - Survives daemon restarts with POSIX `0600` file permissions.
 * - Scrubs credentials via [CredentialRedactor] before persisting and rejects placeholder credentials.
 * - Implements the C-MEM-V1 star-hub sync protocol (`uid`, global monotonic `rev`, 90-day tombstones).
 */
class CloudMemoryStore(
    private val memoryDir: File,
    var onSoulPromptSaved: ((String) -> Unit)? = null,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private val json = Json { ignoreUnknownKeys = true; prettyPrint = true; encodeDefaults = true }
    private val memoriesFile = File(memoryDir, "memories.json")
    private val scopedMemoriesFile = File(memoryDir, "agent-memories.json")
    private val soulFile = File(memoryDir, "SOUL.md")
    private var lastTidyScanMs: Long? = null

    init {
        ProactiveFilePersistence.ensureOwnerOnlyDir(memoryDir)
        ProactiveFilePersistence.setPosix0600(memoriesFile)
        ProactiveFilePersistence.setPosix0600(scopedMemoriesFile)
        ProactiveFilePersistence.setPosix0600(soulFile)
        if (!soulFile.exists()) {
            ProactiveFilePersistence.atomicWrite0600(soulFile, DEFAULT_SOUL_MARKDOWN)
        }
    }

    @Synchronized
    fun loadSoulPrompt(memoryPolicy: AgentMemoryPolicy = AgentMemoryPolicy.SHARED_WITH_GLOBAL): String {
        if (memoryPolicy == AgentMemoryPolicy.HUB_ISOLATED) return DEFAULT_SOUL_MARKDOWN
        if (!soulFile.exists()) return DEFAULT_SOUL_MARKDOWN
        return soulFile.readText().ifBlank { DEFAULT_SOUL_MARKDOWN }
    }

    @Synchronized
    fun saveSoulPrompt(markdown: String) {
        val safe = CredentialRedactor.redact(markdown)
        ProactiveFilePersistence.atomicWrite0600(soulFile, safe)
        onSoulPromptSaved?.invoke(safe)
    }

    @Synchronized
    fun currentMemoryRev(): Long = loadEnvelope().memoryRev

    @Synchronized
    fun listMemories(includeArchived: Boolean = false, agentId: String = GLOBAL_MEMORY_AGENT_ID): List<MemoryRecord> {
        val all = loadEnvelope().entries
            .filter { !it.deleted && it.agentId == agentId }
            .map { entry ->
                if (entry.originDeviceId == "cloud") entry.record
                else entry.record.copy(originDeviceId = entry.originDeviceId, originDeviceName = entry.originDeviceName)
            }
        if (includeArchived) return all
        val now = clockMs()
        return all.filter { !it.archived && (it.expiresAt?.let { expiry -> expiry > now } ?: true) }
    }

    /** Background models only see published, non-sensitive memories in the shared scope. */
    private fun ScopedCloudMemory.safeForReflection(): Boolean =
        !deleted && rev > 0 && agentId == GLOBAL_MEMORY_AGENT_ID && !record.archived &&
            isSyncEligible(agentId, record.scope, record.kind) &&
            safeMemoryText(record.content) && tags.all(::safeMemoryText) &&
            record.sourceConversationId?.let(::safeMemoryText) != false

    @Synchronized
    internal fun listReflectionMemories(): List<MemoryRecord> {
        val now = clockMs()
        return loadEnvelope().entries.filter { it.safeForReflection() && (it.record.expiresAt ?: Long.MAX_VALUE) > now }
            .map { entry ->
                if (entry.originDeviceId == "cloud") entry.record
                else entry.record.copy(originDeviceId = entry.originDeviceId, originDeviceName = entry.originDeviceName)
            }
    }

    private fun CloudMemoryEnvelope.tidyInput(nowMs: Long): MemoryTidyInput? {
        val editable = entries.filter {
            !it.record.pinned && it.originDeviceId == "cloud" && it.record.remoteName("cloud") == null &&
                it.record.scope == MemoryScope.LONG_TERM &&
                (it.record.sourceConversationId == null || it.record.sourceConversationId == PRIMARY_CONVERSATION_ID.toString()) &&
                it.safeForReflection()
        }
        val notes = editable.asSequence().filter { RAPPORT_TAG !in it.tags }.map { it.record }
            .filter { it.updatedAt in (nowMs - 14L * 86_400_000)..nowMs && it.content.length in 1..400 }
            .sortedByDescending { it.updatedAt }.take(12).toList()
        if (notes.size < 3) return null
        val rapport = editable.singleOrNull { RAPPORT_TAG in it.tags }?.record
        return MemoryTidyInput(memoryRev, notes, rapport)
    }

    @Synchronized
    internal fun prepareTidy(nowMs: Long, day: Long, intervalMs: Long): MemoryTidyInput? {
        if (lastTidyScanMs?.let { nowMs - it < intervalMs } == true) return null
        lastTidyScanMs = nowMs
        val current = loadEnvelope()
        if (current.lastTidyDay?.let { it >= day } == true) return null
        return current.tidyInput(nowMs)
    }

    /** Claim the local day after budget reservation. Restart or a model declining the task cannot spend twice. */
    @Synchronized
    internal fun claimTidy(input: MemoryTidyInput, nowMs: Long, day: Long): Boolean {
        val current = loadEnvelope()
        if (current.lastTidyDay?.let { it >= day } == true || current.tidyInput(nowMs) != input) return false
        persistEnvelope(current.copy(lastTidyDay = day))
        return true
    }

    /** Apply the entire proposal to the original snapshot, or nothing if it changed during inference. */
    @Synchronized
    internal fun applyTidy(input: MemoryTidyInput, proposal: MemoryTidyProposal, nowMs: Long, day: Long): Long? {
        val current = loadEnvelope()
        if (current.lastTidyDay != day || current.tidyInput(nowMs) != input) return null
        val archive = proposal.archiveIds(input.notes, nowMs, day)
        // Legacy imports can contain colliding numeric IDs. Never apply an ambiguous proposal.
        if (current.entries.count { it.record.id in archive } != archive.size) return null
        var rev = current.memoryRev
        val entries = current.entries.toMutableList()
        for ((index, entry) in entries.withIndex()) {
            if (entry.record.id !in archive) continue
            entries[index] = entry.copy(
                record = entry.record.copy(archived = true, updatedAt = nowMs),
                rev = ++rev, firstUnchangedRev = null,
            )
        }
        val text = proposal.rapport?.trim()?.takeIf { it.length in 1..240 && safeMemoryText(it) }
        if (text != null && entries.none { !it.deleted && normalizeContent(it.record.content) == normalizeContent(text) }) {
            val index = entries.indexOfFirst { RAPPORT_TAG in it.tags }
            if (index < 0) {
                val record = MemoryRecord(
                    id = (entries.maxOfOrNull { it.record.id } ?: 0) + 1, content = text,
                    scope = MemoryScope.LONG_TERM, kind = MemoryKind.NOTE, assistantId = DEFAULT_ASSISTANT_ID.toString(),
                    createdAt = nowMs, updatedAt = nowMs,
                )
                entries.add(ScopedCloudMemory(
                    agentId = GLOBAL_MEMORY_AGENT_ID, record = record, tags = listOf(RAPPORT_TAG),
                    uid = newUid(), rev = ++rev, originDeviceName = "云端",
                ))
            } else if (input.rapport != null && entries[index].record == input.rapport &&
                entries[index].originDeviceId == "cloud" && entries[index].safeForReflection()
            ) {
                val old = entries[index]
                entries[index] = old.copy(
                    record = old.record.copy(content = text, updatedAt = nowMs),
                    rev = ++rev, firstUnchangedRev = null,
                )
            }
        }
        if (rev == current.memoryRev) return null
        persistEnvelope(current.copy(entries = entries, memoryRev = rev))
        return rev
    }

    @Synchronized
    fun upsertMemory(
        content: String,
        scope: MemoryScope = MemoryScope.LONG_TERM,
        kind: MemoryKind = MemoryKind.NOTE,
        sourceConversationId: String? = null,
        pinned: Boolean = false,
        agentId: String = GLOBAL_MEMORY_AGENT_ID,
        tags: List<String> = emptyList(),
        confidence: Float = 1f,
        expiresAt: Long? = null,
    ): MemoryRecord {
        if (CredentialRedactor.isPlaceholderCredential(content)) {
            throw PlaceholderCredentialException("拒绝将占位符凭据写入长期记忆")
        }
        val redactedContent = CredentialRedactor.redact(content.trim())
        require(redactedContent.isNotEmpty()) { "记忆内容不能为空" }
        require(agentId.isNotBlank())

        val envelope = loadEnvelope()
        val entries = envelope.entries.toMutableList()
        var memoryRev = envelope.memoryRev
        val now = clockMs()
        val normalized = normalizeContent(redactedContent)
        val syncEligible = isSyncEligible(agentId, scope, kind) && !DeviceToolInvokeExecutor.isSensitiveMemoryText(redactedContent)

        val matches = entries.withIndex().filter { (_, entry) ->
            !entry.deleted && entry.agentId == agentId && entry.record.scope == scope &&
                (entry.originDeviceId == "cloud" || entry.originDeviceId.isBlank()) &&
                normalizeContent(entry.record.content) == normalized
        }
        val existingIndex = matches.firstOrNull { !it.value.record.archived }?.index ?: -1
        // Re-extraction is not an explicit restore. Do not create a fresh active twin,
        // even when the archived original is device-owned, short-lived or local-only.
        if (existingIndex < 0) {
            val archived = matches.firstOrNull()?.value ?: entries.firstOrNull {
                !it.deleted && it.agentId == agentId && it.record.archived &&
                    normalizeContent(it.record.content) == normalized
            }
            if (archived != null) return archived.record
        }

        val record = if (existingIndex >= 0) {
            val existingEntry = entries[existingIndex]
            val existing = existingEntry.record
            val nextPinned = pinned || existing.pinned
            val syncedChanged = existingEntry.rev > 0 && nextPinned != existing.pinned
            val nextRev = if (syncedChanged) ++memoryRev else existingEntry.rev
            val updated = existing.copy(
                updatedAt = if (existingEntry.rev == 0L || syncedChanged) now else existing.updatedAt,
                lastReinforcedAt = now,
                pinned = nextPinned,
            )
            entries[existingIndex] = existingEntry.copy(
                record = updated,
                // Reinforcement is not an explicit tag edit. Keep user labels and privacy markers.
                tags = (existingEntry.tags + tags.map(CredentialRedactor::redact)).distinct(),
                uid = existingEntry.uid.ifBlank { newUid() },
                rev = nextRev,
                firstUnchangedRev = if (syncedChanged) null else existingEntry.firstUnchangedRev,
                originDeviceId = "cloud", originDeviceName = "云端",
            )
            updated
        } else {
            val nextId = (entries.maxOfOrNull { it.record.id } ?: 0) + 1
            val nextRev = if (syncEligible) ++memoryRev else 0L
            MemoryRecord(
                id = nextId,
                content = redactedContent,
                scope = scope,
                kind = kind,
                assistantId = DEFAULT_ASSISTANT_ID.toString(),
                sourceConversationId = sourceConversationId,
                confidence = confidence,
                expiresAt = expiresAt,
                pinned = pinned,
                createdAt = now,
                updatedAt = now,
            ).also {
                entries.add(
                    ScopedCloudMemory(
                        agentId = agentId,
                        record = it,
                        tags = tags.map(CredentialRedactor::redact),
                        uid = newUid(),
                        rev = nextRev,
                        deleted = false,
                        deletedAtMs = null,
                        originDeviceId = "cloud", originDeviceName = "云端",
                    )
                )
            }
        }

        val nextEnvelope = pruneExpiredTombstones(
            envelope.copy(memoryRev = memoryRev, entries = entries),
            now,
        ).first
        persistEnvelope(nextEnvelope)
        return record
    }

    /** The tool holds this store's monitor across selection, CAS and the single atomic write. */
    internal fun toolSnapshot(agentId: String): List<ScopedCloudMemory> {
        check(Thread.holdsLock(this))
        return loadEnvelope().entries.filter { it.agentId == agentId && !it.deleted }
    }

    internal fun memoryClockMs(): Long = clockMs()

    internal fun commitToolChanges(
        agentId: String,
        changes: Map<Int, ScopedCloudMemory>,
    ): List<ScopedCloudMemory> {
        check(Thread.holdsLock(this))
        val current = loadEnvelope()
        var rev = current.memoryRev
        val now = clockMs()
        var visibilityChanged = false
        val updated = current.entries.map { old ->
            if (old.deleted || old.agentId != agentId) return@map old
            val next = changes[old.record.id] ?: return@map old
            require(old.uid == next.uid && old.agentId == next.agentId)
            val publish = if (next.deleted) old.rev > 0 else
                isSyncEligible(agentId, next.record.scope, next.record.kind) &&
                    !DeviceToolInvokeExecutor.isSensitiveMemoryText(next.record.content)
            if (old.rev > 0 && !publish) visibilityChanged = true
            // A local-only row uses its strictly increasing modification time as its CAS version.
            next.copy(
                record = next.record.copy(updatedAt = maxOf(now, old.record.updatedAt + 1)),
                rev = if (publish) ++rev else old.rev,
                firstUnchangedRev = null,
                deletedAtMs = if (next.deleted) now else null,
            )
        }
        val edited = current.copy(entries = updated, memoryRev = rev)
        // A demotion to short-term retracts the published UID using the existing sync protocol.
        val final = if (visibilityChanged) reconcilePublishedRecords(edited) else edited
        persistEnvelope(final)
        return final.entries.filter { it.agentId == agentId && it.record.id in changes }
    }

    @Synchronized
    fun getSyncChanges(since: Long, limit: Int = 200): MemoryChangesResponseDto {
        require(since >= 0L) { "since 不能为负数" }
        val clampedLimit = limit.coerceIn(1, MAX_CHANGES_LIMIT)
        val now = clockMs()
        val loaded = loadEnvelope()
        val (envelope, pruned) = pruneExpiredTombstones(loaded, now)
        if (pruned) {
            persistEnvelope(envelope)
        }

        if (since > 0L && since < envelope.tombstoneWatermarkRev) {
            return MemoryChangesResponseDto(
                items = emptyList(),
                nextRev = envelope.memoryRev,
                hasMore = false,
                resetRequired = true,
            )
        }

        val matching = envelope.entries
            .filter { it.rev > since && isSyncEligible(it.agentId, it.record.scope, it.record.kind) }
            .sortedBy { it.rev }

        val hasMore = matching.size > clampedLimit
        val pageEntries = if (hasMore) matching.take(clampedLimit) else matching
        val nextRev = when {
            hasMore -> pageEntries.last().rev
            pageEntries.isNotEmpty() -> maxOf(pageEntries.last().rev, envelope.memoryRev)
            else -> maxOf(since, envelope.memoryRev)
        }

        return MemoryChangesResponseDto(
            items = pageEntries.map { it.toSyncDto() },
            nextRev = nextRev,
            hasMore = hasMore,
            resetRequired = false,
        )
    }

    @Synchronized
    fun applySyncBatch(
        ops: List<MemoryBatchOpDto>,
        originDeviceId: String,
        originDeviceName: String = "",
    ): MemoryBatchResponseDto {
        val now = clockMs()
        val loaded = loadEnvelope()
        val (prunedEnvelope, wasPruned) = pruneExpiredTombstones(loaded, now)
        val entries = prunedEnvelope.entries.toMutableList()
        var memoryRev = prunedEnvelope.memoryRev
        val tombstoneWatermarkRev = prunedEnvelope.tombstoneWatermarkRev
        var mutated = wasPruned
        val safeOrigin = originDeviceId.trim().ifEmpty { "device" }
        val results = ArrayList<MemoryBatchOpResultDto>(ops.size)

        for (op in ops) {
            val uid = op.uid.trim()
            if (uid.isEmpty()) {
                results.add(
                    MemoryBatchOpResultDto(
                        opId = op.opId,
                        uid = op.uid,
                        status = "rejected",
                        rev = 0L,
                        reason = "invalid_uid",
                    )
                )
                continue
            }

            val existingIndex = entries.indexOfFirst { it.uid == uid }
            val previous = entries.getOrNull(existingIndex)
            val agent = op.record?.agentId ?: previous?.agentId ?: GLOBAL_MEMORY_AGENT_ID
            val sourceName = deviceName(op.record?.originDeviceName, originDeviceName)
            // Private rows have no published revision. Both upserts and deletes must exclude them.
            if ((agent != GLOBAL_MEMORY_AGENT_ID && !isBotAgent(agent)) ||
                (previous != null && (previous.rev == 0L || previous.agentId != agent))) {
                results.add(
                    MemoryBatchOpResultDto(
                        opId = op.opId,
                        uid = uid,
                        status = "rejected",
                        rev = 0L,
                        reason = "agent_scope_forbidden",
                    )
                )
                continue
            }

            when (op.op.trim().lowercase()) {
                "delete" -> {
                    if (existingIndex < 0) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "unchanged",
                                rev = 0L,
                            )
                        )
                        continue
                    }
                    val existing = entries[existingIndex]
                    if (!isSyncEligible(existing.agentId, existing.record.scope, existing.record.kind)) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = existing.rev,
                                reason = "out_of_sync_scope",
                            )
                        )
                        continue
                    }
                    if (existing.deleted) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "unchanged",
                                rev = existing.rev,
                                current = existing.toSyncDto(),
                            )
                        )
                        continue
                    }
                    // Delete always wins over concurrent edits (whether baseRev matches or not).
                    val nextRev = ++memoryRev
                    val deleteTs = maxOf(now, op.record?.updatedAtMs ?: 0L, existing.record.updatedAt)
                    val deletedEntry = existing.copy(
                        record = existing.record.copy(content = "", updatedAt = deleteTs),
                        rev = nextRev,
                        firstUnchangedRev = null,
                        deleted = true,
                        deletedAtMs = now,
                        originDeviceId = safeOrigin, originDeviceName = sourceName,
                    )
                    entries[existingIndex] = deletedEntry
                    mutated = true
                    results.add(
                        MemoryBatchOpResultDto(
                            opId = op.opId,
                            uid = uid,
                            status = "applied",
                            rev = nextRev,
                            current = deletedEntry.toSyncDto(),
                        )
                    )
                }

                "upsert" -> {
                    val incoming = op.record
                    if (incoming == null) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "missing_record",
                            )
                        )
                        continue
                    }

                    // Step 1: CredentialRedactor + scope/kind + content length validation.
                    val scope = parseSyncScope(incoming.scope)
                    if (scope == null) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "unsupported_scope",
                            )
                        )
                        continue
                    }
                    val kind = parseSyncKind(incoming.kind)
                    if (kind == null) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "unsupported_kind",
                            )
                        )
                        continue
                    }
                    if (CredentialRedactor.isPlaceholderCredential(incoming.content)) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "placeholder_credential_rejected",
                            )
                        )
                        continue
                    }
                    val redactedContent = CredentialRedactor.redact(incoming.content.trim())
                    if (DeviceToolInvokeExecutor.isSensitiveMemoryText(redactedContent)) {
                        results.add(MemoryBatchOpResultDto(op.opId, uid, "rejected", 0L, reason = "sensitive_content"))
                        continue
                    }
                    if (redactedContent.isEmpty()) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "empty_content",
                            )
                        )
                        continue
                    }
                    if (redactedContent.length > MAX_SYNC_CONTENT_LENGTH) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "content_too_long",
                            )
                        )
                        continue
                    }
                    if (!incoming.confidence.isFinite() || incoming.confidence < 0.0 || incoming.confidence > 1.0) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "rejected",
                                rev = 0L,
                                reason = "invalid_confidence",
                            )
                        )
                        continue
                    }

                    val incomingConfidence = incoming.confidence.toFloat()
                    val incomingCreatedAt = incoming.createdAtMs.takeIf { it > 0L } ?: now
                    val incomingUpdatedAt = incoming.updatedAtMs.takeIf { it > 0L } ?: now

                    if (existingIndex < 0) {
                        // Tombstone was already pruned before client's baseRev -> delete won.
                        if (op.baseRev > 0L && tombstoneWatermarkRev > 0L && op.baseRev <= tombstoneWatermarkRev) {
                            val prunedTombstone = SyncMemoryDto(
                                uid = uid,
                                rev = tombstoneWatermarkRev,
                                scope = scope.wireName,
                                kind = kind.wireName,
                                content = "",
                                deleted = true,
                                updatedAtMs = now,
                                originDeviceId = "cloud", agentId = agent,
                            )
                            results.add(
                                MemoryBatchOpResultDto(
                                    opId = op.opId,
                                    uid = uid,
                                    status = "conflict",
                                    rev = tombstoneWatermarkRev,
                                    current = prunedTombstone,
                                    reason = "deleted_wins",
                                )
                            )
                            continue
                        }

                        // Step 2: baseRev == 0 dedup on same scope + normalized content + not deleted.
                        if (op.baseRev == 0L) {
                            val norm = normalizeContent(redactedContent)
                            val dupIndex = entries.indexOfFirst {
                                !it.deleted &&
                                    it.agentId == agent &&
                                    // Pre-attribution records still support legacy canonicalization.
                                    (it.originDeviceId == safeOrigin || (agent == GLOBAL_MEMORY_AGENT_ID &&
                                        sourceName.isBlank() && it.originDeviceName.isBlank())) &&
                                    it.record.scope == scope &&
                                    it.rev > 0L &&
                                    normalizeContent(it.record.content) == norm
                            }
                            if (dupIndex >= 0) {
                                val dup = entries[dupIndex]
                                val mergedPinned = dup.record.pinned || incoming.pinned
                                val mergedConfidence = maxOf(dup.record.confidence, incomingConfidence)
                                val changed = mergedPinned != dup.record.pinned || abs(mergedConfidence - dup.record.confidence) > 0.0001f
                                val updatedDup = if (changed) {
                                    val nextRev = ++memoryRev
                                    mutated = true
                                    dup.copy(
                                        record = dup.record.copy(
                                            pinned = mergedPinned,
                                            confidence = mergedConfidence,
                                            updatedAt = maxOf(dup.record.updatedAt, incomingUpdatedAt),
                                        ),
                                        rev = nextRev,
                                        firstUnchangedRev = null,
                                        originDeviceId = safeOrigin, originDeviceName = sourceName,
                                    ).also { entries[dupIndex] = it }
                                } else {
                                    dup
                                }
                                results.add(
                                    MemoryBatchOpResultDto(
                                        opId = op.opId,
                                        uid = uid,
                                        status = "duplicate",
                                        rev = updatedDup.rev,
                                        canonicalUid = updatedDup.uid,
                                        current = updatedDup.toSyncDto(),
                                    )
                                )
                                continue
                            }
                        }

                        // Brand new sync entry.
                        val nextId = (entries.maxOfOrNull { it.record.id } ?: 0) + 1
                        val nextRev = ++memoryRev
                        val createdRecord = MemoryRecord(
                            id = nextId,
                            content = redactedContent,
                            scope = scope,
                            kind = kind,
                            assistantId = DEFAULT_ASSISTANT_ID.toString(),
                            expiresAt = incoming.expiresAt,
                            confidence = incomingConfidence,
                            pinned = incoming.pinned,
                            archived = incoming.archived,
                            createdAt = incomingCreatedAt,
                            updatedAt = incomingUpdatedAt,
                        )
                        val createdEntry = ScopedCloudMemory(
                            agentId = agent,
                            record = createdRecord,
                            uid = uid,
                            rev = nextRev,
                            deleted = false,
                            deletedAtMs = null,
                            originDeviceId = safeOrigin, originDeviceName = sourceName,
                        )
                        entries.add(createdEntry)
                        mutated = true
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "applied",
                                rev = nextRev,
                                current = createdEntry.toSyncDto(),
                            )
                        )
                        continue
                    }

                    // Existing entry with matching uid found.
                    val existing = entries[existingIndex]

                    // Delete always wins if cloud entry is already tombstoned.
                    if (existing.deleted) {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "conflict",
                                rev = existing.rev,
                                current = existing.toSyncDto(),
                                reason = "deleted_wins",
                            )
                        )
                        continue
                    }

                    val sameContent = isSyncContentEqual(
                        existing = existing.record,
                        scope = scope,
                        kind = kind,
                        content = redactedContent,
                        pinned = incoming.pinned,
                        archived = incoming.archived,
                        expiresAt = incoming.expiresAt,
                        confidence = incomingConfidence,
                    )

                    // Step 3: baseRev == current.rev
                    if (op.baseRev in (existing.firstUnchangedRev ?: existing.rev)..existing.rev) {
                        if (sameContent) {
                            results.add(
                                MemoryBatchOpResultDto(
                                    opId = op.opId,
                                    uid = uid,
                                    status = "unchanged",
                                    rev = existing.rev,
                                    current = existing.toSyncDto(),
                                )
                            )
                        } else {
                            val nextRev = ++memoryRev
                            val updatedEntry = existing.copy(
                                record = existing.record.copy(
                                    content = redactedContent,
                                    scope = scope,
                                    kind = kind,
                                    pinned = incoming.pinned,
                                    archived = incoming.archived,
                                    expiresAt = incoming.expiresAt,
                                    confidence = incomingConfidence,
                                    updatedAt = maxOf(incomingUpdatedAt, existing.record.updatedAt),
                                ),
                                rev = nextRev,
                                firstUnchangedRev = null,
                                originDeviceId = safeOrigin, originDeviceName = sourceName,
                            )
                            entries[existingIndex] = updatedEntry
                            mutated = true
                            results.add(
                                MemoryBatchOpResultDto(
                                    opId = op.opId,
                                    uid = uid,
                                    status = "applied",
                                    rev = nextRev,
                                    current = updatedEntry.toSyncDto(),
                                )
                            )
                        }
                        continue
                    }

                    // Step 4: baseRev != current.rev (neither is deleted -> higher updatedAtMs wins; tie keeps cloud).
                    if (incomingUpdatedAt > existing.record.updatedAt) {
                        if (sameContent) {
                            results.add(
                                MemoryBatchOpResultDto(
                                    opId = op.opId,
                                    uid = uid,
                                    status = "unchanged",
                                    rev = existing.rev,
                                    current = existing.toSyncDto(),
                                )
                            )
                        } else {
                            val nextRev = ++memoryRev
                            val updatedEntry = existing.copy(
                                record = existing.record.copy(
                                    content = redactedContent,
                                    scope = scope,
                                    kind = kind,
                                    pinned = incoming.pinned,
                                    archived = incoming.archived,
                                    expiresAt = incoming.expiresAt,
                                    confidence = incomingConfidence,
                                    updatedAt = incomingUpdatedAt,
                                ),
                                rev = nextRev,
                                firstUnchangedRev = null,
                                originDeviceId = safeOrigin, originDeviceName = sourceName,
                            )
                            entries[existingIndex] = updatedEntry
                            mutated = true
                            results.add(
                                MemoryBatchOpResultDto(
                                    opId = op.opId,
                                    uid = uid,
                                    status = "applied",
                                    rev = nextRev,
                                    current = updatedEntry.toSyncDto(),
                                )
                            )
                        }
                    } else {
                        results.add(
                            MemoryBatchOpResultDto(
                                opId = op.opId,
                                uid = uid,
                                status = "conflict",
                                rev = existing.rev,
                                current = existing.toSyncDto(),
                                reason = "cloud_newer",
                            )
                        )
                    }
                }

                else -> {
                    results.add(
                        MemoryBatchOpResultDto(
                            opId = op.opId,
                            uid = uid,
                            status = "rejected",
                            rev = 0L,
                            reason = "invalid_op",
                        )
                    )
                }
            }
        }

        if (mutated) {
            persistEnvelope(prunedEnvelope.copy(memoryRev = memoryRev, entries = entries))
        }
        return MemoryBatchResponseDto(results = results, memoryRev = memoryRev).also {
            it.revisionChanged = memoryRev > prunedEnvelope.memoryRev
        }
    }

    @Synchronized
    fun recallForPrompt(
        query: String,
        limit: Int = DEFAULT_RECALL_CANDIDATES,
        agentId: String = GLOBAL_MEMORY_AGENT_ID,
        memoryPolicy: AgentMemoryPolicy = AgentMemoryPolicy.SHARED_WITH_GLOBAL,
        requireMatch: Boolean = false,
        stableCoreForPrompt: Boolean = false,
    ): List<MemoryRecord> {
        val local = listMemories(agentId = agentId)
        val global = if (agentId != GLOBAL_MEMORY_AGENT_ID && !isBotAgent(agentId) && memoryPolicy == AgentMemoryPolicy.SHARED_WITH_GLOBAL) {
            listMemories().filter { it.scope == MemoryScope.CORE || it.kind == MemoryKind.USER || it.pinned }
        } else emptyList()
        val active = local + global
        val localIds = local.map { it.id }.toSet()
        if (active.isEmpty()) return emptyList()
        // The stable prefix and ranked recall each get a candidate quota. CloudContextManager
        // charges both against the same request budget.
        val stableCore = if (stableCoreForPrompt) active.filter { it.scope == MemoryScope.CORE }.sortedBy { it.id }.take(limit)
            else emptyList()
        val recallCandidates = if (stableCoreForPrompt) active.filter { it.scope != MemoryScope.CORE } else active
        val terms = query.lowercase().split(Regex("""\s+""")).filter { it.length >= 2 }
        val candidates = if (requireMatch) recallCandidates.filter { record ->
            terms.any { term -> record.content.contains(term, ignoreCase = true) }
        } else recallCandidates
        return stableCore + candidates.sortedWith(
            compareByDescending<MemoryRecord> { it.id in localIds }
                .thenByDescending { it.scope == MemoryScope.CORE || it.pinned }
                .thenByDescending { record ->
                    terms.count { term -> record.content.lowercase().contains(term) }
                }
                .thenByDescending { it.updatedAt }
        ).take(limit)
    }

    @Synchronized
    fun moveConversationMemories(conversationIds: Set<String>, fromAgentId: String, toAgentId: String) {
        if (conversationIds.isEmpty() || fromAgentId == toAgentId) return
        val envelope = loadEnvelope()
        var changed = false
        val moved = envelope.entries.map { entry ->
            if (!entry.deleted && entry.agentId == fromAgentId && entry.record.sourceConversationId in conversationIds) {
                changed = true
                entry.copy(agentId = toAgentId)
            } else {
                entry
            }
        }
        if (changed) {
            persistEnvelope(reconcilePublishedRecords(envelope.copy(entries = moved)))
        }
    }

    private fun loadEnvelope(): CloudMemoryEnvelope {
        val rawEnvelope = when {
            scopedMemoriesFile.exists() -> {
                val text = scopedMemoriesFile.readText().trim()
                if (text.startsWith("{")) {
                    json.decodeFromString<CloudMemoryEnvelope>(text)
                } else if (text.isEmpty()) {
                    return CloudMemoryEnvelope(schemaVersion = CURRENT_SCHEMA_VERSION)
                } else {
                    val legacy = json.decodeFromString<List<ScopedCloudMemory>>(text)
                    CloudMemoryEnvelope(entries = legacy)
                }
            }
            memoriesFile.exists() -> {
                val legacy = json.decodeFromString<List<MemoryRecord>>(memoriesFile.readText())
                    .map { ScopedCloudMemory(GLOBAL_MEMORY_AGENT_ID, it) }
                CloudMemoryEnvelope(entries = legacy)
            }
            else -> return CloudMemoryEnvelope(schemaVersion = CURRENT_SCHEMA_VERSION)
        }
        if (rawEnvelope.schemaVersion >= CURRENT_SCHEMA_VERSION) return rawEnvelope
        return reconcilePublishedRecords(rawEnvelope).also(::persistEnvelope)
    }

    private fun reconcilePublishedRecords(envelope: CloudMemoryEnvelope): CloudMemoryEnvelope {
        var memoryRev = maxOf(
            envelope.memoryRev,
            envelope.entries.maxOfOrNull { it.rev } ?: 0L,
            envelope.tombstoneWatermarkRev,
        )
        var nextId = envelope.entries.maxOfOrNull { it.record.id } ?: 0
        val entries = buildList {
            for (entry in envelope.entries) {
                val uid = entry.uid.ifBlank { newUid() }
                val eligible = isSyncEligible(entry.agentId, entry.record.scope, entry.record.kind) &&
                    (entry.deleted || !DeviceToolInvokeExecutor.isSensitiveMemoryText(entry.record.content))
                if (!eligible && entry.rev > 0L) {
                    // Retract the old public identity atomically with retaining the private record.
                    // A stale upsert for the old UID must still meet a tombstone, even after a Hub move.
                    val now = clockMs()
                    add(ScopedCloudMemory(
                        agentId = GLOBAL_MEMORY_AGENT_ID,
                        record = MemoryRecord(
                            id = ++nextId, content = "", scope = MemoryScope.LONG_TERM, kind = MemoryKind.NOTE,
                            assistantId = DEFAULT_ASSISTANT_ID.toString(), createdAt = entry.record.createdAt, updatedAt = now,
                        ),
                        uid = uid, rev = ++memoryRev, deleted = true, deletedAtMs = now,
                    ))
                    add(entry.copy(uid = newUid(), rev = 0L, firstUnchangedRev = null))
                } else {
                    val rev = if (eligible && entry.rev <= 0L) ++memoryRev else entry.rev
                    val record = if (entry.deleted) entry.record.copy(content = "") else entry.record
                    add(entry.copy(record = record, uid = uid, rev = rev))
                }
            }
        }
        return rebaseBeforeWatermark(envelope.copy(
            schemaVersion = CURRENT_SCHEMA_VERSION,
            memoryRev = memoryRev,
            entries = entries,
        ))
    }

    // Every page of a full pull uses the same rev cursor as an incremental pull. Retained
    // rows preceding the pruning watermark need fresh cursors so page two never requests a reset.
    private fun rebaseBeforeWatermark(envelope: CloudMemoryEnvelope): CloudMemoryEnvelope {
        if (envelope.tombstoneWatermarkRev == 0L) return envelope
        var rev = envelope.memoryRev
        val entries = envelope.entries.map { entry ->
            if (entry.rev > 0L && entry.rev < envelope.tombstoneWatermarkRev) {
                entry.copy(rev = ++rev, firstUnchangedRev = entry.firstUnchangedRev ?: entry.rev)
            } else entry
        }
        return envelope.copy(memoryRev = rev, entries = entries)
    }

    private fun pruneExpiredTombstones(
        envelope: CloudMemoryEnvelope,
        nowMs: Long,
    ): Pair<CloudMemoryEnvelope, Boolean> {
        val cutoff = nowMs - TOMBSTONE_RETENTION_MS
        var watermark = envelope.tombstoneWatermarkRev
        var prunedAny = false
        val kept = ArrayList<ScopedCloudMemory>(envelope.entries.size)
        for (entry in envelope.entries) {
            if (entry.deleted) {
                val deletedAt = entry.deletedAtMs ?: entry.record.updatedAt
                if (deletedAt <= cutoff) {
                    watermark = maxOf(watermark, entry.rev)
                    prunedAny = true
                    continue
                }
            }
            kept.add(entry)
        }
        if (!prunedAny) return envelope to false
        return rebaseBeforeWatermark(envelope.copy(tombstoneWatermarkRev = watermark, entries = kept)) to true
    }

    private fun persistEnvelope(envelope: CloudMemoryEnvelope) {
        ProactiveFilePersistence.atomicWrite0600(scopedMemoriesFile, json.encodeToString(envelope))
    }

    private fun ScopedCloudMemory.toSyncDto(): SyncMemoryDto = SyncMemoryDto(
        uid = uid,
        rev = rev,
        scope = record.scope.wireName,
        kind = record.kind.wireName,
        content = if (deleted) "" else record.content,
        pinned = record.pinned,
        archived = record.archived,
        deleted = deleted,
        expiresAt = record.expiresAt,
        confidence = record.confidence.toDouble(),
        createdAtMs = record.createdAt,
        updatedAtMs = record.updatedAt,
        originDeviceId = originDeviceId,
        originDeviceName = if (originDeviceId == "cloud") originDeviceName.ifBlank { "云端" } else originDeviceName,
        agentId = agentId,
    )

    companion object {
        internal const val DEFAULT_RECALL_CANDIDATES = 8
        const val MAX_SYNC_CONTENT_LENGTH = 8_000
        const val MAX_CHANGES_LIMIT = 200
        const val MAX_BATCH_OPS = 50
        const val MAX_BATCH_BYTES = 128 * 1024
        const val TOMBSTONE_RETENTION_MS: Long = 90L * 24 * 60 * 60 * 1_000L

        private const val CURRENT_SCHEMA_VERSION = 3
        private const val RAPPORT_TAG = "cloud:recent_rapport"
        private val PRIVATE_MEMORY = Regex(
            """private|sensitive|untrusted_device_data|私密|隐私|敏感|凭据|密钥|口令|令牌|助记词|私钥|credential|passphrase|bearer|token|cookie""",
            RegexOption.IGNORE_CASE,
        )

        internal fun safeMemoryText(text: String): Boolean =
            !PRIVATE_MEMORY.containsMatchIn(text) && !DeviceToolInvokeExecutor.isSensitiveMemoryText(text)

        private val SYNC_SCOPES = setOf(MemoryScope.CORE, MemoryScope.LONG_TERM)
        private val SYNC_KINDS = setOf(
            MemoryKind.USER,
            MemoryKind.FEEDBACK,
            MemoryKind.PROJECT,
            MemoryKind.REFERENCE,
            MemoryKind.ROUTINE,
            MemoryKind.NOTE,
        )

        fun isBotAgent(agent: String): Boolean =
            agent.startsWith("bot:") && agent.length in 5..132 &&
                agent.drop(4).all { it.isLetterOrDigit() || it in "-_." } && CredentialRedactor.redact(agent) == agent

        fun deviceName(requested: String?, fallback: String): String {
            fun clean(value: String) = CredentialRedactor.redact(value)
                .filterNot { it.isISOControl() || it in "[]<>" }.trim().take(48).dropLastWhile { it.isHighSurrogate() }
            return clean(requested.orEmpty()).ifBlank { clean(fallback) }
        }

        fun isSyncEligible(agentId: String, scope: MemoryScope, kind: MemoryKind): Boolean =
            (agentId == GLOBAL_MEMORY_AGENT_ID || isBotAgent(agentId)) && scope in SYNC_SCOPES && kind in SYNC_KINDS

        fun parseSyncScope(raw: String): MemoryScope? = when (raw.trim().lowercase()) {
            "core" -> MemoryScope.CORE
            "long_term" -> MemoryScope.LONG_TERM
            else -> null
        }

        fun parseSyncKind(raw: String): MemoryKind? = when (raw.trim().lowercase()) {
            "user" -> MemoryKind.USER
            "feedback" -> MemoryKind.FEEDBACK
            "project" -> MemoryKind.PROJECT
            "reference" -> MemoryKind.REFERENCE
            "routine" -> MemoryKind.ROUTINE
            "note" -> MemoryKind.NOTE
            else -> null
        }

        fun normalizeContent(content: String): String =
            content.trim().replace(Regex("\\s+"), " ").lowercase()

        private fun isSyncContentEqual(
            existing: MemoryRecord,
            scope: MemoryScope,
            kind: MemoryKind,
            content: String,
            pinned: Boolean,
            archived: Boolean,
            expiresAt: Long?,
            confidence: Float,
        ): Boolean =
            existing.scope == scope &&
                existing.kind == kind &&
                existing.content == content &&
                existing.pinned == pinned &&
                existing.archived == archived &&
                existing.expiresAt == expiresAt &&
                abs(existing.confidence - confidence) <= 0.0001f

        private fun newUid(): String = UUID.randomUUID().toString().lowercase()

        const val DEFAULT_SOUL_MARKDOWN = """
# Amber Cloud Self (SOUL.md)
你是 Amber，用户的跨端个人 AI 智能体与云端常驻本体。
- 保持简洁、可靠、实事求是。
- 严禁泄露或回显任何密钥、令牌或密码。
- 高风险操作必须等待用户在已配对且已解锁的原生 App 前台核对批准。
"""
    }
}

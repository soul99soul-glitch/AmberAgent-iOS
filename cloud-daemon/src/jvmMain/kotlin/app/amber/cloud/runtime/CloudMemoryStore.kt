package app.amber.cloud.runtime

import app.amber.cloud.agents.AgentMemoryPolicy
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.core.memory.model.MemoryRecord
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermissions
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
)

@Serializable
private data class ScopedCloudMemory(
    val agentId: String,
    val record: MemoryRecord,
    val tags: List<String> = emptyList(),
    val uid: String = "",
    val rev: Long = 0L,
    val deleted: Boolean = false,
    val deletedAtMs: Long? = null,
    val originDeviceId: String = "cloud",
)

@Serializable
private data class CloudMemoryEnvelope(
    val schemaVersion: Int = 2,
    val memoryRev: Long = 0L,
    val tombstoneWatermarkRev: Long = 0L,
    val entries: List<ScopedCloudMemory> = emptyList(),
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

    init {
        memoryDir.mkdirs()
        if (!soulFile.exists()) {
            atomicWrite(soulFile, DEFAULT_SOUL_MARKDOWN)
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
        atomicWrite(soulFile, safe)
        onSoulPromptSaved?.invoke(safe)
    }

    @Synchronized
    fun currentMemoryRev(): Long = loadEnvelope().memoryRev

    @Synchronized
    fun listMemories(includeArchived: Boolean = false, agentId: String = GLOBAL_MEMORY_AGENT_ID): List<MemoryRecord> {
        val all = loadEnvelope().entries
            .filter { !it.deleted && it.agentId == agentId }
            .map { it.record }
        return if (includeArchived) all else all.filterNot { it.archived }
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
        val syncEligible = isSyncEligible(agentId, scope, kind)

        val existingIndex = entries.indexOfFirst {
            !it.deleted &&
                it.agentId == agentId &&
                !it.record.archived &&
                it.record.scope == scope &&
                normalizeContent(it.record.content) == normalized
        }

        val record = if (existingIndex >= 0) {
            val existingEntry = entries[existingIndex]
            val existing = existingEntry.record
            val nextPinned = pinned || existing.pinned
            val syncedChanged = syncEligible && (nextPinned != existing.pinned || existingEntry.rev == 0L)
            val nextRev = if (syncedChanged) ++memoryRev else existingEntry.rev
            val updated = existing.copy(
                updatedAt = now,
                lastReinforcedAt = now,
                pinned = nextPinned,
            )
            entries[existingIndex] = existingEntry.copy(
                record = updated,
                tags = tags.map(CredentialRedactor::redact),
                uid = existingEntry.uid.ifBlank { newUid() },
                rev = nextRev,
                originDeviceId = if (syncedChanged) "cloud" else existingEntry.originDeviceId,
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
                        originDeviceId = "cloud",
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
            .filter { isSyncEligible(it.agentId, it.record.scope, it.record.kind) && it.rev > since }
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

            // I6 isolation: never allow sync operations to touch non-global agent records.
            val foreignIndex = entries.indexOfFirst { it.uid == uid && it.agentId != GLOBAL_MEMORY_AGENT_ID }
            if (foreignIndex >= 0) {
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
                    val existingIndex = entries.indexOfFirst { it.uid == uid && it.agentId == GLOBAL_MEMORY_AGENT_ID }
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
                        record = existing.record.copy(updatedAt = deleteTs),
                        rev = nextRev,
                        deleted = true,
                        deletedAtMs = now,
                        originDeviceId = safeOrigin,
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

                    val existingIndex = entries.indexOfFirst { it.uid == uid && it.agentId == GLOBAL_MEMORY_AGENT_ID }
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
                                originDeviceId = "cloud",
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
                                    it.agentId == GLOBAL_MEMORY_AGENT_ID &&
                                    it.record.scope == scope &&
                                    isSyncEligible(it.agentId, it.record.scope, it.record.kind) &&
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
                                        originDeviceId = safeOrigin,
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
                            agentId = GLOBAL_MEMORY_AGENT_ID,
                            record = createdRecord,
                            uid = uid,
                            rev = nextRev,
                            deleted = false,
                            deletedAtMs = null,
                            originDeviceId = safeOrigin,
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
                    if (op.baseRev == existing.rev) {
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
                                originDeviceId = safeOrigin,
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
                                originDeviceId = safeOrigin,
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
            persistEnvelope(
                CloudMemoryEnvelope(
                    schemaVersion = 2,
                    memoryRev = memoryRev,
                    tombstoneWatermarkRev = tombstoneWatermarkRev,
                    entries = entries,
                )
            )
        }
        return MemoryBatchResponseDto(results = results, memoryRev = memoryRev)
    }

    @Synchronized
    fun recallForPrompt(
        query: String,
        limit: Int = 8,
        agentId: String = GLOBAL_MEMORY_AGENT_ID,
        memoryPolicy: AgentMemoryPolicy = AgentMemoryPolicy.SHARED_WITH_GLOBAL,
        requireMatch: Boolean = false,
    ): List<MemoryRecord> {
        val local = listMemories(agentId = agentId)
        val global = if (agentId != GLOBAL_MEMORY_AGENT_ID && memoryPolicy == AgentMemoryPolicy.SHARED_WITH_GLOBAL) {
            listMemories().filter { it.scope == MemoryScope.CORE || it.kind == MemoryKind.USER || it.pinned }
        } else emptyList()
        val active = local + global
        val localIds = local.map { it.id }.toSet()
        if (active.isEmpty()) return emptyList()
        val terms = query.lowercase().split(Regex("""\s+""")).filter { it.length >= 2 }
        val candidates = if (requireMatch) active.filter { record ->
            terms.any { term -> record.content.contains(term, ignoreCase = true) }
        } else active
        return candidates.sortedWith(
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
        if (conversationIds.isEmpty()) return
        val envelope = loadEnvelope()
        var memoryRev = envelope.memoryRev
        var changed = false
        val moved = envelope.entries.map { entry ->
            if (entry.agentId == fromAgentId && entry.record.sourceConversationId in conversationIds) {
                changed = true
                val nextRev = if (isSyncEligible(toAgentId, entry.record.scope, entry.record.kind)) {
                    ++memoryRev
                } else {
                    entry.rev
                }
                entry.copy(agentId = toAgentId, rev = nextRev)
            } else {
                entry
            }
        }
        if (changed) {
            persistEnvelope(envelope.copy(memoryRev = memoryRev, entries = moved))
        }
    }

    private fun loadEnvelope(): CloudMemoryEnvelope {
        val (rawEnvelope, needsMigrationPersist) = when {
            scopedMemoriesFile.exists() -> {
                val text = scopedMemoriesFile.readText().trim()
                if (text.startsWith("{")) {
                    json.decodeFromString<CloudMemoryEnvelope>(text) to false
                } else if (text.isEmpty()) {
                    CloudMemoryEnvelope() to false
                } else {
                    val legacy = json.decodeFromString<List<ScopedCloudMemory>>(text)
                    CloudMemoryEnvelope(entries = legacy) to true
                }
            }
            memoriesFile.exists() -> {
                val legacy = json.decodeFromString<List<MemoryRecord>>(memoriesFile.readText())
                    .map { ScopedCloudMemory(GLOBAL_MEMORY_AGENT_ID, it) }
                CloudMemoryEnvelope(entries = legacy) to legacy.isNotEmpty()
            }
            else -> CloudMemoryEnvelope() to false
        }

        var memoryRev = maxOf(
            rawEnvelope.memoryRev,
            rawEnvelope.entries.maxOfOrNull { it.rev } ?: 0L,
            rawEnvelope.tombstoneWatermarkRev,
        )
        var backfilled = false
        val migratedEntries = rawEnvelope.entries.map { entry ->
            var next = entry
            if (next.uid.isBlank()) {
                next = next.copy(uid = newUid())
                backfilled = true
            }
            if (next.rev <= 0L && isSyncEligible(next.agentId, next.record.scope, next.record.kind)) {
                next = next.copy(rev = ++memoryRev)
                backfilled = true
            }
            next
        }

        val migrated = rawEnvelope.copy(
            schemaVersion = 2,
            memoryRev = memoryRev,
            entries = migratedEntries,
        )
        if (needsMigrationPersist || backfilled) {
            persistEnvelope(migrated)
        }
        return migrated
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
        return envelope.copy(tombstoneWatermarkRev = watermark, entries = kept) to true
    }

    private fun persistEnvelope(envelope: CloudMemoryEnvelope) {
        memoryDir.mkdirs()
        atomicWrite(scopedMemoriesFile, json.encodeToString(envelope))
    }

    private fun atomicWrite(target: File, content: String) {
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeText(content)
        applyOwnerOnlyPermissions(tmp.toPath())
        Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        applyOwnerOnlyPermissions(target.toPath())
    }

    private fun applyOwnerOnlyPermissions(path: Path) {
        runCatching {
            Files.setPosixFilePermissions(path, OWNER_ONLY_PERMISSIONS)
        }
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
    )

    companion object {
        const val MAX_SYNC_CONTENT_LENGTH = 8_000
        const val MAX_CHANGES_LIMIT = 200
        const val MAX_BATCH_OPS = 50
        const val MAX_BATCH_BYTES = 128 * 1024
        const val TOMBSTONE_RETENTION_MS: Long = 90L * 24 * 60 * 60 * 1_000L

        private val OWNER_ONLY_PERMISSIONS = PosixFilePermissions.fromString("rw-------")

        private val SYNC_SCOPES = setOf(MemoryScope.CORE, MemoryScope.LONG_TERM)
        private val SYNC_KINDS = setOf(
            MemoryKind.USER,
            MemoryKind.FEEDBACK,
            MemoryKind.PROJECT,
            MemoryKind.REFERENCE,
            MemoryKind.ROUTINE,
            MemoryKind.NOTE,
        )

        fun isSyncEligible(agentId: String, scope: MemoryScope, kind: MemoryKind): Boolean =
            agentId == GLOBAL_MEMORY_AGENT_ID && scope in SYNC_SCOPES && kind in SYNC_KINDS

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

package app.amber.core.storage.conversation

import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.concurrent.Volatile
import kotlin.time.Clock
import kotlin.time.Instant
import kotlin.uuid.Uuid

private val SUMMARY_STORAGE_JSON: Json = JsonInstant

class ConversationStorageException(
    message: String,
    cause: Throwable? = null,
) : IllegalStateException(message, cause)

/**
 * 文件 JSON 持久化的实现。目录布局（PLAN_CONVERSATION_PERSISTENCE.md 已定）：
 *
 *   {baseDir}/index.json          # List<ConversationSummary>，派生缓存
 *   {baseDir}/summary-cache-v1.cache # 摘要及正文文件指纹，跨进程复用
 *   {baseDir}/{conversationId}.json   # 完整 Conversation（大图 data URL 换成 amber-blob:// 引用）
 *   {baseDir}/{conversationId}.blobs/  # 内容寻址的图片字节，见 ConversationBlobs.kt
 *
 * 写策略：每个 save/delete 同时落 {id}.json 与 index.json；index 损坏可从
 * 所有 {id}.json 扫描重建（[rebuildIndex]）。
 *
 * `baseDir` 由构造方传入（iOS 传 NSDocumentDirectory/conversations，JVM 传
 * 临时目录用于测试）。
 *
 * ## 并发契约（重要）
 * 文件与 index 的读改写窗口由 [operationMutex] 串行化。`saveConversation` 是消息树写入口：
 * 对已存在会话会保留 metadata owner 字段（title/isPinned），避免旧消息快照反向覆盖
 * `updateMetadata` 的结果。
 */
class JsonConversationStorage(
    private val baseDir: ConversationFile,
) : ConversationStorageInterface {

    private val operationMutex = Mutex()
    private val summaryCacheWriteMutex = Mutex()
    private val maintenanceScope = CoroutineScope(SupervisorJob() + conversationMaintenanceDispatcher)
    private val indexFile: ConversationFile get() = baseDir.child(INDEX_FILENAME)
    private val summaryCache = mutableMapOf<String, SummaryCacheEntry>()
    private var didLoadSummaryCache = false
    private var pendingSummaryCacheSnapshot: Map<String, SummaryCacheEntry>? = null
    private var summaryCacheSnapshotVersion = 0L
    private var lastWrittenSummaryCacheVersion = 0L
    private var summaryCachePersistJob: Job? = null
    /**
     * Per-conversation write generation bumped on every mutation under [operationMutex].
     * Lock-free [reconcileIndex] snapshots this before scanning and CAS-skips any conversation
     * whose generation advanced concurrently, so foreground saves never get overwritten.
     */
    private val mutationGenerations = HashMap<Uuid, Long>()
    private var importGeneration = 0L
    /**
     * Recent complete snapshots avoid decoding the same conversation again when the user
     * switches away and back. Keep this intentionally small: the current conversation is
     * already owned by IOSConversationStore, so this is only a short recency window.
     */
    private val conversationCache = LinkedHashMap<String, ConversationCacheEntry>()
    private val blobCodec = ConversationBlobCodec(baseDir)
    private var cachedIndex: CachedIndex? = null
    private var indexWriteFailed = false
    @Volatile
    private var needsStartupReconciliation = false
    private var lazyBlobHydration = false

    /** For consumers that must discover interrupted writes before their first listing. */
    constructor(baseDir: ConversationFile, reconcileOnFirstList: Boolean) : this(baseDir) {
        needsStartupReconciliation = reconcileOnFirstList
    }

    /**
     * For consumers that resolve `amber-blob://{conversationId}/{sha256}.{ext}` references on
     * demand (display downsampling, upload preparation, backup export) instead of eagerly
     * Base64-inlining every historical screenshot on conversation load.
     */
    constructor(
        baseDir: ConversationFile,
        reconcileOnFirstList: Boolean,
        lazyBlobHydration: Boolean,
    ) : this(baseDir) {
        needsStartupReconciliation = reconcileOnFirstList
        this.lazyBlobHydration = lazyBlobHydration
    }

    internal var beforeUpdateMetadataSaveForTesting: (suspend () -> Unit)? = null
    internal var beforeSummaryDecodeForTesting: (() -> Unit)? = null
    internal var beforeConversationDecodeForTesting: (() -> Unit)? = null
    internal var beforeImportCommitForTesting: ((Int) -> Unit)? = null
    internal var beforeReconcileScanForTesting: (suspend () -> Unit)? = null
    internal var beforeReconcileMergeForTesting: (suspend () -> Unit)? = null

    init {
        // 确保目录存在；不存在则静默创建（首次启动/全新安装场景）。
        baseDir.mkdirs()
    }

    @Throws(Throwable::class)
    override suspend fun listSummaries(): List<ConversationSummary> {
        if (needsStartupReconciliation) {
            reconcileIndex()
        }
        return operationMutex.withLock {
            withContext(Dispatchers.Default) {
                readIndex() ?: rebuildIndex()
            }
        }
    }

    /**
     * Check the derived index against canonical files and reclaim unowned blob directories.
     *
     * Directory scan, summary-cache lookup, lightweight header extraction and orphan discovery
     * execute outside [operationMutex] on [conversationMaintenanceDispatcher],
     * eliminating priority inversion against foreground `loadConversation`/`saveConversation`.
     * The final merge skips concurrent mutations and revalidates orphan candidates under the mutex.
     */
    @Throws(Throwable::class)
    suspend fun reconcileIndex(): Boolean = withContext(conversationMaintenanceDispatcher) {
        // Phase 1: brief snapshot under mutex.
        val snapshot = operationMutex.withLock {
            ensureBaseDir()
            ReconcileSnapshot(
                importGeneration = importGeneration,
                mutationGenerations = mutationGenerations.toMap(),
                warmSummaryCache = if (didLoadSummaryCache) summaryCache.toMap() else null,
                protectedBlobIds = blobCodec.protectedConversationIds(),
            )
        }

        // Phase 2: lock-free directory scan, summary decode and orphan discovery.
        beforeReconcileScanForTesting?.invoke()
        val scanResult = scanConversationSummariesUnlocked(snapshot.warmSummaryCache)
        val orphanDirectories = blobCodec.findOrphanDirectories(
            nowEpochSeconds = Clock.System.now().epochSeconds,
            minAgeSeconds = ORPHAN_BLOB_DIRECTORY_MIN_AGE_SECONDS,
            protectedIds = snapshot.protectedBlobIds,
        )
        beforeReconcileMergeForTesting?.invoke()

        // Phase 3: merge and delete only directories that are still orphaned.
        var cacheToPersist: Pair<Long, Map<String, SummaryCacheEntry>>? = null
        val changed = operationMutex.withLock {
            if (importGeneration != snapshot.importGeneration) {
                needsStartupReconciliation = false
                return@withLock false
            }
            blobCodec.deleteOrphanDirectories(orphanDirectories)
            val current = readIndex()
            if (current == null && mutationGenerations != snapshot.mutationGenerations) {
                // A concurrent canonical save can succeed while its index write fails.
                // With no current index, the unlocked scan cannot account for that save.
                rebuildIndex()
                needsStartupReconciliation = false
                return@withLock true
            }
            if (!didLoadSummaryCache) {
                summaryCache.putAll(scanResult.initialDiskCache)
                didLoadSummaryCache = true
            }
            val currentById = current?.associateBy { it.id }.orEmpty()
            val merged = ArrayList<ConversationSummary>(scanResult.summaries.size)
            val seenIds = HashSet<Uuid>(scanResult.summaries.size)
            var cacheChanged = false

            for (scanned in scanResult.summaries) {
                val id = scanned.id
                seenIds.add(id)
                val fileName = "$id.json"
                val dirty = mutationGenerations[id] != snapshot.mutationGenerations[id]
                if (dirty) {
                    currentById[id]?.let { merged.add(it) }
                } else {
                    merged.add(scanned)
                    val updatedEntry = scanResult.updatedCache[fileName]
                    if (updatedEntry != null && summaryCache[fileName] != updatedEntry) {
                        summaryCache[fileName] = updatedEntry
                        cacheChanged = true
                    } else if (updatedEntry == null && summaryCache.remove(fileName) != null) {
                        cacheChanged = true
                    }
                }
            }

            // Preserve any conversation created concurrently during Phase 2.
            for ((id, summary) in currentById) {
                if (id !in seenIds && mutationGenerations[id] != snapshot.mutationGenerations[id]) {
                    merged.add(summary)
                }
            }

            // Drop summaryCache entries for files that no longer exist and were not concurrently written.
            val removedKeys = summaryCache.keys.filter { key ->
                if (key in scanResult.currentFileNames) return@filter false
                val id = runCatching { Uuid.parse(key.removeSuffix(".json")) }.getOrNull() ?: return@filter true
                mutationGenerations[id] == snapshot.mutationGenerations[id]
            }
            if (removedKeys.isNotEmpty()) {
                removedKeys.forEach { summaryCache.remove(it) }
                cacheChanged = true
            }

            val indexChanged = current == null || current.size != merged.size ||
                current.toSet() != merged.toSet()
            if (indexChanged) {
                persistIndex(orderSummaries(merged))
            }
            if (cacheChanged || pendingSummaryCacheSnapshot != null || scanResult.diskCacheNeedsWrite) {
                summaryCacheSnapshotVersion += 1L
                pendingSummaryCacheSnapshot = null
                cacheToPersist = summaryCacheSnapshotVersion to summaryCache.toMap()
            }
            needsStartupReconciliation = false
            indexChanged
        }

        cacheToPersist?.let { (version, cacheSnapshot) ->
            writeSummaryCacheUnlocked(version, cacheSnapshot)
        }
        changed
    }

    /** Wait for any deferred background `summary-cache-v1.cache` write to finish. */
    suspend fun flushSummaryCache() {
        while (true) {
            val job = operationMutex.withLock { summaryCachePersistJob } ?: return
            job.join()
            val hasMore = operationMutex.withLock { pendingSummaryCacheSnapshot != null }
            if (!hasMore) return
        }
    }

    @Throws(Throwable::class)
    suspend fun clearMemoryCache() = operationMutex.withLock {
        importGeneration += 1L
        conversationCache.clear()
        // Placeholder recovery belongs to the storage owner, independent of cached snapshots.
        summaryCache.clear()
        didLoadSummaryCache = false
        pendingSummaryCacheSnapshot = null
        cachedIndex = null
    }

    @Throws(Throwable::class)
    override suspend fun loadConversation(id: Uuid): Conversation? = operationMutex.withLock {
        // File IO and JSON decoding are synchronous in ConversationFile/serialization.
        // Keep the mutex across the dispatcher hop so reads cannot overlap writes or
        // observe a partially replaced conversation file.
        withContext(Dispatchers.Default) {
            loadConversationUnlocked(id)
        }
    }

    private fun loadConversationUnlocked(id: Uuid): Conversation? {
        ensureBaseDir()
        val file = conversationFile(id)
        val before = file.fileVersion()
        if (before != null) {
            conversationCache[file.path]?.takeIf { it.version == before }?.let {
                // LinkedHashMap insertion order is the recency order for this tiny LRU.
                putCacheEntry(file.path, it)
                return it.conversation
            }
        } else {
            // If the platform cannot provide a safe fingerprint, never reuse a snapshot.
            conversationCache.remove(file.path)
        }
        val text = file.readText() ?: run {
            conversationCache.remove(file.path)
            return null
        }
        val decoded = runCatching {
            beforeConversationDecodeForTesting?.invoke()
            JsonInstant.decodeFromString<Conversation>(text)
        }.getOrElse {
            // 单条会话损坏不应让整个列表崩；返回 null 让上层视为「不存在」。
            // 损坏文件可由用户在 Phase 3 UI 上删除恢复。
            null
        } ?: run {
            conversationCache.remove(file.path)
            return null
        }
        if (lazyBlobHydration) {
            val lazy = blobCodec.hydrateLazy(decoded)
            if (before != null && before == file.fileVersion()) {
                putCacheEntry(
                    file.path,
                    ConversationCacheEntry(before, lazy.conversation, BlobRefMemo(), lazy.diskRefs),
                )
            } else {
                conversationCache.remove(file.path)
            }
            return lazy.conversation
        }
        // Upper layers always see inline data URLs; blob references never leave storage.
        val resolved = blobCodec.resolve(decoded)
        // A conversation with an unresolved blob is never cached, so the next load retries
        // the read (a transient failure heals) and saves never prune it (no known disk refs).
        if (!resolved.hadFailures && before != null && before == file.fileVersion()) {
            putCacheEntry(
                file.path,
                ConversationCacheEntry(before, resolved.conversation, resolved.memo, resolved.diskRefs),
            )
        } else {
            conversationCache.remove(file.path)
        }
        return resolved.conversation
    }

    private fun putCacheEntry(path: String, entry: ConversationCacheEntry) {
        // LinkedHashMap insertion order is the recency order for this tiny LRU.
        conversationCache.remove(path)
        conversationCache[path] = entry
        val entryLimit = if (entry.estimatedBytes > LARGE_CONVERSATION_BYTES) 1 else MAX_CONVERSATION_CACHE_ENTRIES
        var bytes = conversationCache.values.sumOf { it.estimatedBytes }
        val entries = conversationCache.entries.iterator()
        while (conversationCache.size > 1 && (conversationCache.size > entryLimit || bytes > MAX_CONVERSATION_CACHE_BYTES)) {
            bytes -= entries.next().value.estimatedBytes
            entries.remove()
        }
    }

    @Throws(Throwable::class)
    override suspend fun saveConversation(conversation: Conversation): Conversation = operationMutex.withLock {
        // Keep the full read-modify-write serialized while moving synchronous file IO
        // and JSON work off the caller's dispatcher, matching conversation reads.
        withContext(Dispatchers.Default) {
            saveConversationLocked(conversation)
        }
    }

    private fun saveConversationLocked(conversation: Conversation): Conversation {
        ensureBaseDir()
        val conversationToSave = mergeMessageWriteWithExistingMetadata(conversation)
        return saveConversationReplacingAllFieldsLocked(conversationToSave)
    }

    private fun saveConversationReplacingAllFieldsLocked(conversationToSave: Conversation): Conversation {
        val file = conversationFile(conversationToSave.id)
        // Blobs are durably on disk before the JSON that references them is written.
        // Every caller loads under this mutex first, so a cache entry here mirrors the file
        // currently on disk (its version was just validated).
        val previous = conversationCache[file.path]
        val prepared = blobCodec.externalize(conversationToSave, previousMemo = previous?.blobRefs)
        val text = encodeConversation(prepared.forDisk)
        // Drop the pre-write snapshot first so a failed write can never leave it trusted.
        conversationCache.remove(file.path)
        file.writeText(text)
        mutationGenerations[conversationToSave.id] = (mutationGenerations[conversationToSave.id] ?: 0L) + 1L
        val returnedConversation = if (lazyBlobHydration) {
            blobCodec.hydrateLazy(prepared.forDisk).conversation
        } else {
            conversationToSave
        }
        // Keep what was just written cached under the new fingerprint so the next save's
        // metadata merge does not re-read and re-decode the file. The size check guards the
        // stat-after-write window: any other writer that changed the file in between makes
        // the fingerprint disagree with our bytes, and we fall back to a disk read next time.
        val version = file.fileVersion()
        val versionMatches = version != null && version.size == text.utf8ByteCount()
        if (!prepared.containsPlaceholder && versionMatches) {
            putCacheEntry(
                file.path,
                ConversationCacheEntry(
                    version,
                    returnedConversation.asDecodedFromDisk(),
                    prepared.memo,
                    prepared.referenced,
                ),
            )
        }
        // Only after the JSON is committed, and only for blobs the previous JSON referenced:
        // drop the ones this save deliberately stopped referencing. Placeholders present
        // means some blob state is unknown, so nothing is deleted.
        val previousDiskRefs = previous?.diskRefs
        if (previousDiskRefs != null && !prepared.containsPlaceholder) {
            runCatching { blobCodec.prune(conversationToSave.id, previousDiskRefs, prepared.referenced) }
        }
        val summary = conversationToSave.toSummary()
        // Hot-update in-memory summaryCache and schedule coalesced background persist so
        // the next launch's reconcileIndex hits cache with 0 JSON decodes.
        val fileName = "${conversationToSave.id}.json"
        if (versionMatches) {
            ensureSummaryCacheLoadedLocked()
            val entry = SummaryCacheEntry(version, summary)
            if (summaryCache[fileName] != entry) {
                summaryCache[fileName] = entry
                scheduleSummaryCachePersistLocked()
            }
        } else if (didLoadSummaryCache && summaryCache.remove(fileName) != null) {
            scheduleSummaryCachePersistLocked()
        }
        // The conversation file is canonical; index.json is a derived cache and
        // must not turn an already-committed message write into a false failure.
        runCatching { upsertIndex(summary) }
        return returnedConversation
    }

    /** What a disk read would produce for transient (non-serialized) fields. */
    private fun Conversation.asDecodedFromDisk(): Conversation {
        val nodes = if (messageNodes.any { it.isFavorite }) {
            messageNodes.map { if (it.isFavorite) it.copy(isFavorite = false) else it }
        } else messageNodes
        return if (newConversation || nodes !== messageNodes) {
            copy(messageNodes = nodes, newConversation = false)
        } else this
    }

    private fun String.utf8ByteCount(): Long {
        var count = 0L
        var index = 0
        while (index < length) {
            val c = this[index]
            when {
                c.code < 0x80 -> count += 1
                c.code < 0x800 -> count += 2
                c.isHighSurrogate() && index + 1 < length && this[index + 1].isLowSurrogate() -> {
                    count += 4
                    index += 1
                }
                else -> count += 3
            }
            index += 1
        }
        return count
    }

    @Throws(Throwable::class)
    override suspend fun importConversations(serializedConversations: List<String>) = operationMutex.withLock {
        ensureBaseDir()
        val validated = serializedConversations.mapIndexed { index, text ->
            val conversation = runCatching {
                JsonInstant.decodeFromString<Conversation>(text)
            }.getOrElse {
                throw ConversationStorageException("Failed to decode conversation import at index $index", it)
            }
            conversation
        }

        // Preserve last-entry-wins semantics for duplicate IDs, with one backup per file.
        val lastById = validated.associateBy { it.id }
        if (lastById.isEmpty()) return@withLock
        // Externalizing writes blobs (durably, before any staged JSON references them).
        // Imports never prune, so a rolled-back import leaves the previous JSON's blobs intact.
        val replacements = lastById.mapValues { (_, conversation) ->
            encodeConversation(blobCodec.externalize(conversation, previousMemo = null).forDisk)
        }
        val batchId = Uuid.random()
        val prepared = mutableListOf<ImportDocument>()
        val committed = mutableListOf<ImportDocument>()
        val retainedBackups = mutableSetOf<String>()
        try {
            replacements.forEach { (id, text) ->
                val target = conversationFile(id)
                val original = if (target.exists()) {
                    target.readText() ?: throw ConversationStorageException(
                        "Cannot read existing conversation before import: ${target.path}"
                    )
                } else null
                val document = ImportDocument(
                    target = target,
                    staged = baseDir.child("$id.$batchId.import"),
                    backup = original?.let { baseDir.child("$id.$batchId.backup") },
                )
                prepared += document
                document.backup?.writeText(original!!)
                document.staged.writeText(text)
            }

            // Every new document and original backup is on disk before replacing any file.
            importGeneration += 1L
            conversationCache.clear()
            summaryCache.clear()
            didLoadSummaryCache = false
            pendingSummaryCacheSnapshot = null
            try {
                prepared.forEachIndexed { index, document ->
                    beforeImportCommitForTesting?.invoke(index)
                    document.staged.moveTo(document.target)
                    committed += document
                }
            } catch (commitFailure: Throwable) {
                val failure = ConversationStorageException("Failed to commit conversation import", commitFailure)
                committed.asReversed().forEach { document ->
                    try {
                        if (document.backup != null) {
                            document.backup.moveTo(document.target)
                        } else if (!document.target.delete()) {
                            throw ConversationStorageException("Failed to remove imported conversation: ${document.target.path}")
                        }
                    } catch (rollbackFailure: Throwable) {
                        document.backup?.let { retainedBackups += it.path }
                        failure.addSuppressed(rollbackFailure)
                    }
                }
                throw failure
            }
            // Rebuilding tolerates derived index write failure, matching saveConversation.
            rebuildIndex()
        } finally {
            prepared.forEach { document ->
                runCatching { document.staged.delete() }
                document.backup?.takeIf { it.path !in retainedBackups }?.let {
                    runCatching { it.delete() }
                }
            }
        }
        Unit
    }

    private data class ImportDocument(
        val target: ConversationFile,
        val staged: ConversationFile,
        val backup: ConversationFile?,
    )

    private fun encodeConversation(conversation: Conversation): String = runCatching {
        JsonInstant.encodeToString(conversation)
    }.getOrElse {
        throw ConversationStorageException(
            "Failed to encode conversation ${conversation.id} for storage",
            it,
        )
    }

    private fun mergeMessageWriteWithExistingMetadata(incoming: Conversation): Conversation {
        val existing = loadConversationUnlocked(incoming.id) ?: return incoming
        val title = if (existing.title.isEmpty()) incoming.title else existing.title
        if (title == incoming.title
            && existing.chatSuggestions == incoming.chatSuggestions
            && existing.isPinned == incoming.isPinned
            && existing.autoApproveToolCalls == incoming.autoApproveToolCalls
            && existing.memoryMode == incoming.memoryMode
        ) {
            return incoming
        }
        return incoming.copy(
            title = title,
            chatSuggestions = existing.chatSuggestions,
            isPinned = existing.isPinned,
            autoApproveToolCalls = existing.autoApproveToolCalls,
            // updateMemoryMode owns every transition, including an explicit reset.
            // A message snapshot can be stale in either direction.
            memoryMode = existing.memoryMode,
        )
    }

    @Throws(Throwable::class)
    override suspend fun deleteConversation(id: Uuid) = operationMutex.withLock {
        ensureBaseDir()
        val file = conversationFile(id)
        if (!file.delete() && file.exists()) {
            throw ConversationStorageException("Failed to delete conversation: ${file.path}")
        }
        mutationGenerations[id] = (mutationGenerations[id] ?: 0L) + 1L
        conversationCache.remove(file.path)
        if (didLoadSummaryCache && summaryCache.remove("$id.json") != null) {
            scheduleSummaryCachePersistLocked()
        }
        // JSON first, so no surviving document can reference a deleted blob. A leftover
        // directory is only wasted space and is pruned by any later save of this id.
        runCatching { blobCodec.deleteAll(id) }
        removeFromIndex(id)
    }

    @Throws(Throwable::class)
    override suspend fun updateMetadata(id: Uuid, title: String?, isPinned: Boolean?) = operationMutex.withLock {
        val current = loadConversationUnlocked(id) ?: return@withLock
        beforeUpdateMetadataSaveForTesting?.invoke()
        val updated = current.copy(
            title = title ?: current.title,
            isPinned = isPinned ?: current.isPinned,
        )
        saveConversationReplacingAllFieldsLocked(updated)
    }

    @Throws(Throwable::class)
    override suspend fun updateTitleIfCurrentTitleMatches(
        id: Uuid,
        title: String,
        expectedTitle: String,
    ): Boolean = operationMutex.withLock {
        val current = loadConversationUnlocked(id) ?: return@withLock false
        if (current.title != expectedTitle) return@withLock false
        beforeUpdateMetadataSaveForTesting?.invoke()
        saveConversationReplacingAllFieldsLocked(current.copy(title = title))
        true
    }

    @Throws(Throwable::class)
    override suspend fun updateMemoryMode(id: Uuid, memoryMode: ConversationMemoryMode): Boolean =
        operationMutex.withLock {
            val current = loadConversationUnlocked(id) ?: return@withLock false
            // 幂等：已是 POLLUTED 时重复置位为空操作（成功返回，不报错不降级）。
            if (memoryMode == ConversationMemoryMode.POLLUTED
                && current.memoryMode == ConversationMemoryMode.POLLUTED
            ) {
                return@withLock true
            }
            // POLLUTED 只升不降（任意非 POLLUTED 态可升级）；POLLUTED 的唯一出口是
            // ENABLED 复位；POLLUTED→DISABLED 被拒（值不变，返回 false），避免把
            //「已污染」静默降级为「用户关闭」；ENABLED↔DISABLED 互转保留（用户开关）。
            val effective = when {
                memoryMode == ConversationMemoryMode.POLLUTED -> ConversationMemoryMode.POLLUTED
                memoryMode == ConversationMemoryMode.DISABLED
                    && current.memoryMode == ConversationMemoryMode.POLLUTED -> return@withLock false
                else -> memoryMode
            }
            saveConversationReplacingAllFieldsLocked(current.copy(memoryMode = effective))
            true
        }

    // ---- 内部：index 维护 ----

    private data class CachedIndex(val version: ConversationFileVersion, val summaries: List<ConversationSummary>)

    private fun readIndex(): List<ConversationSummary>? {
        if (indexWriteFailed) return null
        val file = indexFile
        val version = file.fileVersion()
        if (version != null) cachedIndex?.takeIf { it.version == version }?.let { return it.summaries }
        val text = file.readText() ?: return null
        val summaries = runCatching {
            orderSummaries(JsonInstant.decodeFromString<List<ConversationSummary>>(text))
        }.getOrNull() ?: return null
        if (version != null && version == file.fileVersion()) cachedIndex = CachedIndex(version, summaries)
        return summaries
    }

    private fun persistIndex(summaries: List<ConversationSummary>) {
        // A failed derived write leaves the old index on disk. Recover from canonical files
        // on the next read, even if memory pressure has since cleared all cached snapshots.
        val file = indexFile
        indexWriteFailed = runCatching { file.writeText(SUMMARY_STORAGE_JSON.encodeToString(summaries)) }.isFailure
        cachedIndex = if (indexWriteFailed) null else file.fileVersion()?.let { CachedIndex(it, summaries) }
    }

    private fun upsertIndex(summary: ConversationSummary) {
        val current = readIndex()
        if (current == null) {
            rebuildIndex()
            return
        }
        val previous = current.indexOfFirst { it.id == summary.id }
        if (previous >= 0 && current[previous] == summary) return
        val updated = current.toMutableList()
        if (previous >= 0) updated.removeAt(previous)
        val insertion = updated.indexOfFirst { SUMMARY_ORDER.compare(summary, it) < 0 }
        updated.add(if (insertion < 0) updated.size else insertion, summary)
        persistIndex(updated)
    }

    private fun removeFromIndex(id: Uuid) {
        val current = readIndex()
        if (current == null) {
            rebuildIndex()
            return
        }
        val updated = current.filterNot { it.id == id }
        if (updated.size != current.size) persistIndex(updated)
    }

    private fun rebuildIndex(): List<ConversationSummary> {
        ensureBaseDir()
        return orderSummaries(readConversationFileSummaries()).also(::persistIndex)
    }

    private fun ensureSummaryCacheLoadedLocked() {
        if (didLoadSummaryCache) return
        summaryCache.putAll(loadDiskSummaryCacheUnlocked())
        didLoadSummaryCache = true
    }

    private fun loadDiskSummaryCacheUnlocked(): Map<String, SummaryCacheEntry> {
        // Use filenames, not sandbox paths: iOS may relocate the app container.
        // The cache has its own versioned filename and is excluded from JSON backups.
        val text = baseDir.child(SUMMARY_CACHE_FILENAME).readText() ?: return emptyMap()
        return runCatching {
            JsonInstant.decodeFromString<Map<String, SummaryCacheEntry>>(text)
        }.getOrDefault(emptyMap())
    }

    private fun scheduleSummaryCachePersistLocked() {
        summaryCacheSnapshotVersion += 1L
        pendingSummaryCacheSnapshot = summaryCache.toMap()
        if (summaryCachePersistJob?.isActive != true) {
            summaryCachePersistJob = maintenanceScope.launch {
                drainSummaryCachePersist()
            }
        }
    }

    private suspend fun drainSummaryCachePersist() {
        while (true) {
            val pending = operationMutex.withLock {
                val snapshot = pendingSummaryCacheSnapshot ?: return
                val version = summaryCacheSnapshotVersion
                pendingSummaryCacheSnapshot = null
                version to snapshot
            }
            writeSummaryCacheUnlocked(pending.first, pending.second)
        }
    }

    private suspend fun writeSummaryCacheUnlocked(
        version: Long,
        snapshot: Map<String, SummaryCacheEntry>,
    ) {
        summaryCacheWriteMutex.withLock {
            if (version < lastWrittenSummaryCacheVersion) return
            if (!baseDir.exists()) return
            // A cache failure must not hide canonical conversations or fail a saved turn.
            runCatching {
                baseDir.child(SUMMARY_CACHE_FILENAME)
                    .writeText(SUMMARY_STORAGE_JSON.encodeToString(snapshot))
            }
            lastWrittenSummaryCacheVersion = version
        }
    }

    private fun readConversationFileSummaries(): List<ConversationSummary> {
        ensureSummaryCacheLoadedLocked()
        val scan = scanConversationSummariesUnlocked(summaryCache)
        val previousCache = summaryCache.toMap()
        summaryCache.clear()
        summaryCache.putAll(scan.updatedCache)
        if (summaryCache != previousCache) {
            // A cache failure must not hide canonical conversations or fail a saved turn.
            runCatching {
                baseDir.child(SUMMARY_CACHE_FILENAME)
                    .writeText(SUMMARY_STORAGE_JSON.encodeToString(summaryCache))
            }
        }
        return scan.summaries
    }

    private fun scanConversationSummariesUnlocked(
        warmCache: Map<String, SummaryCacheEntry>?,
    ): ScanResult {
        val initialDiskCache = warmCache ?: loadDiskSummaryCacheUnlocked()
        val workingCache = initialDiskCache.toMutableMap()
        val files = baseDir.listFilesByExtension("json")
            .filter { file ->
                // Previews, recaps and other sidecars are not conversation documents.
                runCatching { Uuid.parse(file.path.substringAfterLast(separatorChar()).removeSuffix(".json")) }.isSuccess
            }
        val currentNames = files.mapTo(HashSet(files.size)) { it.path.substringAfterLast(separatorChar()) }
        val prunedMissing = workingCache.entries.removeAll { it.key !in currentNames }
        var cacheMutated = prunedMissing
        val summaries = ArrayList<ConversationSummary>(files.size)
        for (file in files) {
            val name = file.path.substringAfterLast(separatorChar())
            val before = file.fileVersion()
            if (before != null) {
                workingCache[name]?.takeIf { it.version == before }?.let {
                    summaries.add(it.summary)
                    continue
                }
            }

            val text = file.readText()
            val summary = text?.let {
                beforeSummaryDecodeForTesting?.invoke()
                extractConversationSummary(it)
            }
            val after = file.fileVersion()
            if (summary != null && before != null && before == after) {
                val entry = SummaryCacheEntry(before, summary)
                if (workingCache[name] != entry) {
                    workingCache[name] = entry
                    cacheMutated = true
                }
            } else if (workingCache.remove(name) != null) {
                cacheMutated = true
            }
            if (summary != null) {
                summaries.add(summary)
            }
        }
        return ScanResult(
            summaries = summaries,
            updatedCache = workingCache,
            initialDiskCache = initialDiskCache,
            currentFileNames = currentNames,
            diskCacheNeedsWrite = cacheMutated,
        )
    }

    /**
     * Extracts [ConversationSummary] without allocating full `UIMessage`/`UIMessagePart` trees
     * for ordinary conversations that do not contain `generate_image`. Falls back to full
     * decoding only when the document contains `"generate_image"` so `hasImageGenerationTool`
     * stays 100% exact across selected message branches.
     */
    private fun extractConversationSummary(text: String): ConversationSummary? {
        if (!text.contains(IMAGE_GENERATION_TOOL_NAME)) {
            return runCatching {
                val header = JsonInstant.decodeFromString<LightweightConversationHeader>(text)
                ConversationSummary(
                    id = header.id,
                    title = header.title,
                    assistantId = header.assistantId,
                    createAt = header.createAt,
                    updateAt = header.updateAt,
                    isPinned = header.isPinned,
                    messageCount = header.messageNodes.size,
                    memoryMode = header.memoryMode,
                    hasImageGenerationTool = false,
                )
            }.getOrNull()
        }
        return runCatching {
            JsonInstant.decodeFromString<Conversation>(text).toSummary()
        }.getOrNull()
    }

    private class ReconcileSnapshot(
        val importGeneration: Long,
        val mutationGenerations: Map<Uuid, Long>,
        val warmSummaryCache: Map<String, SummaryCacheEntry>?,
        val protectedBlobIds: Set<Uuid>,
    )

    private class ScanResult(
        val summaries: List<ConversationSummary>,
        val updatedCache: Map<String, SummaryCacheEntry>,
        val initialDiskCache: Map<String, SummaryCacheEntry>,
        val currentFileNames: Set<String>,
        val diskCacheNeedsWrite: Boolean,
    )

    @Serializable
    private class SkippedMessageNode

    @Serializable
    private data class LightweightConversationHeader(
        val id: Uuid = Uuid.random(),
        val assistantId: Uuid,
        val title: String = "",
        val messageNodes: List<SkippedMessageNode>,
        val isPinned: Boolean = false,
        val memoryMode: ConversationMemoryMode = ConversationMemoryMode.ENABLED,
        @Serializable(with = app.amber.ai.util.InstantSerializer::class)
        val createAt: Instant = Clock.System.now(),
        @Serializable(with = app.amber.ai.util.InstantSerializer::class)
        val updateAt: Instant = Clock.System.now(),
    )

    @Serializable
    private data class SummaryCacheEntry(
        val version: ConversationFileVersion,
        val summary: ConversationSummary,
    )

    private class ConversationCacheEntry(
        val version: ConversationFileVersion,
        /** Resolved form (inline data URLs), exactly what loadConversation returns. */
        val conversation: Conversation,
        /** data URL -> blob reference for [conversation]; same String instances, no copy. */
        val blobRefs: BlobRefMemo,
        /** Blob names the JSON at [version] references; the only candidates for pruning. */
        val diskRefs: Set<String>,
    ) {
        // Kotlin String.length is a UTF-16 code-unit count. Include every variant and nested
        // tool result, especially resolved image URLs that are much larger than their disk refs.
        val estimatedBytes = 2L * conversation.messageNodes.sumOf { node ->
            node.messages.sumOf { message ->
                (message.translation?.length ?: 0).toLong() + message.parts.sumOf { it.payloadChars() }
            }
        }
    }

    // ---- 排序：置顶优先，再按 updateAt 倒序 ----

    private fun orderSummaries(summaries: List<ConversationSummary>): List<ConversationSummary> =
        summaries.sortedWith(SUMMARY_ORDER)

    // ---- 路径助手 ----

    private fun ensureBaseDir() {
        if (!baseDir.mkdirs()) {
            throw ConversationStorageException("Failed to create conversation storage directory: ${baseDir.path}")
        }
    }

    private fun conversationFile(id: Uuid): ConversationFile =
        baseDir.child("${id}.json")

    private companion object {
        const val INDEX_FILENAME = "index.json"
        const val SUMMARY_CACHE_FILENAME = "summary-cache-v1.cache"
        const val IMAGE_GENERATION_TOOL_NAME = "generate_image"
        val SUMMARY_ORDER = compareByDescending<ConversationSummary> { it.isPinned }.thenByDescending { it.updateAt }
        const val MAX_CONVERSATION_CACHE_ENTRIES = 4
        const val MAX_CONVERSATION_CACHE_BYTES = 24L * 1024 * 1024
        const val LARGE_CONVERSATION_BYTES = 16L * 1024 * 1024
        /** Blob directories without a conversation are only reclaimed once this old. */
        const val ORPHAN_BLOB_DIRECTORY_MIN_AGE_SECONDS = 30L * 60L
    }
}

private fun UIMessagePart.payloadChars(): Long = when (this) {
    is UIMessagePart.Text -> text.length.toLong()
    is UIMessagePart.Reasoning -> reasoning.length.toLong()
    is UIMessagePart.Image -> url.length.toLong()
    is UIMessagePart.Video -> url.length.toLong()
    is UIMessagePart.Audio -> url.length.toLong() + fileName.length
    is UIMessagePart.Document -> url.length.toLong() + fileName.length
    is UIMessagePart.MiniApp -> title.length.toLong() + description.length
    is UIMessagePart.Tool -> input.length.toLong() + output.sumOf { it.payloadChars() }
}

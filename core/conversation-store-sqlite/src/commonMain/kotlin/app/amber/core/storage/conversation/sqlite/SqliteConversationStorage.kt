package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.BLOB_DIRECTORY_SUFFIX
import app.amber.core.storage.conversation.BlobRefMemo
import app.amber.core.storage.conversation.ConversationBlobCodec
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.ConversationFileVersion
import app.amber.core.storage.conversation.ConversationStorageException
import app.amber.core.storage.conversation.ConversationStorageInterface
import app.amber.core.storage.conversation.ConversationSummary
import app.amber.core.storage.conversation.JsonConversationStorage
import app.amber.core.storage.conversation.child
import app.amber.core.storage.conversation.conversationMaintenanceDispatcher
import app.amber.core.storage.conversation.deleteRecursively
import app.amber.core.storage.conversation.extractNodeBlobNames
import app.amber.core.storage.conversation.fileVersion
import app.amber.core.storage.conversation.listChildNames
import app.amber.core.storage.conversation.sha256Hex
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.datetime.TimeZone
import kotlinx.datetime.toInstant
import kotlin.concurrent.Volatile
import kotlin.time.Clock
import kotlin.time.Instant
import kotlin.uuid.Uuid

/** Hot window returned by [SqliteConversationStorage.loadHotWindow] and [SqliteConversationStorage.saveWindow]. */
data class ConversationWindow(
    val conversation: Conversation,
    val windowStartSeq: Long,
    val hasOlder: Boolean,
    val totalNodeCount: Int,
    val isExecutionLine: Boolean = false,
)

/** Older page returned by [SqliteConversationStorage.loadOlderNodes]. */
data class NodePage(
    val nodes: List<MessageNode>,
    val firstSeq: Long,
    val hasOlder: Boolean,
)

/** Search hit returned by [SqliteConversationStorage.searchMessages]. */
data class MessageSearchHit(
    val conversationId: Uuid,
    val nodeId: Uuid,
    val seq: Long,
    val text: String,
)

/** Diagnostic snapshot of in-memory LRU and statement caches (for tests). */
internal data class SqliteCacheStats(
    val writeCacheConversations: Int,
    val writeCacheNodeCount: Int,
    val blobMemoConversations: Int,
    val blobMemoEntryCount: Int,
    val hotWindowEntries: Int,
    val hasSummariesCache: Boolean,
    val writerStatementCount: Int,
    val readerStatementCount: Int,
)

/** Bounded insertion-order LRU map for KMP commonMain. */
internal class LruMap<K, V>(private val maxSize: Int) {
    private val map = LinkedHashMap<K, V>()

    val size: Int get() = map.size

    operator fun get(key: K): V? {
        val value = map.remove(key) ?: return null
        map[key] = value
        return value
    }

    fun peek(key: K): V? = map[key]

    operator fun set(key: K, value: V) {
        if (maxSize <= 0) return
        map.remove(key)
        map[key] = value
        trim()
    }

    fun getOrPut(key: K, defaultValue: () -> V): V {
        get(key)?.let { return it }
        val created = defaultValue()
        set(key, created)
        return created
    }

    fun remove(key: K): V? = map.remove(key)

    fun removeWhere(predicate: (K) -> Boolean) {
        val iterator = map.keys.iterator()
        while (iterator.hasNext()) {
            if (predicate(iterator.next())) {
                iterator.remove()
            }
        }
    }

    fun clear() {
        map.clear()
    }

    fun snapshot(): Map<K, V> = HashMap(map)

    private fun trim() {
        val iterator = map.entries.iterator()
        while (map.size > maxSize && iterator.hasNext()) {
            iterator.next()
            iterator.remove()
        }
    }
}

/**
 * SQLite WAL implementation of [ConversationStorageInterface] (§2.1–§2.6, Schema v2).
 *
 * - File: `{baseDir}/amber-conversations.db` (+ `-wal` / `-shm`)
 * - One process-wide dual-connection pool per DB path (serialized writer + serialized reader)
 * - Per-connection PreparedStatement caching, bounded 3-conv/500-node write cache & 2-entry hot-window LRU
 * - External Content FTS5 + targeted v2 indexes + zero-JSON-decode query APIs
 * - Row-level diff writes via [saveWindow] (O(changed rows))
 * - Zero-loss, resumable legacy JSON migration on first access (never deletes/moves old JSONs)
 */
class SqliteConversationStorage(
    private val baseDir: ConversationFile,
    private val lazyBlobHydration: Boolean = true,
    private val migrationProgress: ((completed: Int, total: Int) -> Unit)? = null,
    private val onMigrationFallback: ((detail: String) -> Unit)? = null,
) : ConversationStorageInterface {

    constructor(baseDir: ConversationFile) : this(
        baseDir = baseDir,
        lazyBlobHydration = true,
        migrationProgress = null,
        onMigrationFallback = null,
    )

    constructor(baseDir: ConversationFile, lazyBlobHydration: Boolean) : this(
        baseDir = baseDir,
        lazyBlobHydration = lazyBlobHydration,
        migrationProgress = null,
        onMigrationFallback = null,
    )

    internal var onMessageRowUpsertedForTesting: ((nodeId: String) -> Unit)? = null
    internal var beforeLegacyFileCommitForTesting: ((fileName: String) -> Unit)? = null
    internal var failLegacyVerificationForTesting: ((fileName: String) -> Boolean)? = null

    @Volatile
    private var poolRef: DbPool? = null

    private val dbFile: ConversationFile get() = baseDir.child(ConversationSqlSchema.DB_FILENAME)
    private val coldStartCacheFile: ConversationFile get() = baseDir.child(ColdStartTailCache.FILENAME)
    private val blobCodec = ConversationBlobCodec(baseDir)

    @Volatile
    private var cachedColdStartConversationId: String? = null

    @Volatile
    private var coldStartCacheIdLoaded: Boolean = false

    /** True when legacy JSON migration failed to read or verify legacy data and this session fell back to read-only JSON. */
    val isReadOnlyLegacyFallback: Boolean
        get() = poolRef?.fallbackLegacyStorage != null

    init {
        baseDir.mkdirs()
    }

    // ---- Pool & migration lifecycle ----

    private suspend fun ensureReady(): DbPool {
        val existing = poolRef
        if (existing != null && existing.migrationReady) return existing

        val pool = getOrCreatePool(dbFile.path)
        poolRef = pool
        if (pool.migrationReady) return pool

        pool.writerMutex.withLock {
            if (pool.migrationReady) return@withLock
            val fallbackDetail: String? = withContext(Dispatchers.Default) {
                val status = ConversationSqlSchema.getMeta(pool.writer, ConversationSqlSchema.META_LEGACY_MIGRATION)
                if (status == ConversationSqlSchema.MIGRATION_COMPLETE) {
                    pool.migrationReady = true
                    return@withContext null
                }
                val outcome = LegacyJsonMigration.run(
                    connection = pool.writer,
                    baseDir = baseDir,
                    isFts5Available = pool.isFts5Available,
                    statements = pool.writerStatements,
                    onProgress = migrationProgress,
                    beforeFileCommitForTesting = beforeLegacyFileCommitForTesting,
                    failVerificationForTesting = failLegacyVerificationForTesting,
                )
                if (outcome.completed) {
                    pool.fallbackLegacyStorage = null
                    pool.migrationReady = true
                    null
                } else {
                    pool.fallbackLegacyStorage = JsonConversationStorage(
                        baseDir = baseDir,
                        reconcileOnFirstList = false,
                        lazyBlobHydration = lazyBlobHydration,
                    )
                    pool.migrationReady = true
                    val failedSummary = outcome.report.failures
                        .filter { it.status != LegacyJsonMigration.STATUS_DECODE_FAILED }
                        .joinToString("; ") { "${it.fileName}: ${it.detail}" }
                        .ifEmpty { "校验未通过（${outcome.report.verifyFailedFiles} 个文件），已降级为只读兼容模式" }
                    failedSummary
                }
            }
            pool.invalidateSummariesAndHotWindows()
            if (fallbackDetail != null) {
                onMigrationFallback?.invoke(fallbackDetail)
            }
        }
        return pool
    }

    private fun requireWritable(pool: DbPool) {
        if (pool.fallbackLegacyStorage != null) {
            throw ConversationStorageException(
                "Legacy JSON migration failed; storage is in read-only fallback mode until next launch.",
            )
        }
    }

    // ---- ConversationStorageInterface ----

    @Throws(Throwable::class)
    override suspend fun listSummaries(): List<ConversationSummary> {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { return it.listSummaries() }
        pool.getCachedSummaries()?.let { return it }
        return pool.readerMutex.withLock {
            pool.getCachedSummaries()?.let { return@withLock it }
            val epochBefore = pool.currentWriteEpoch()
            val summaries = withContext(Dispatchers.Default) {
                readSummaries(pool.reader, pool.readerStatements, kindFilter = ConversationSqlSchema.KIND_MAIN)
            }
            pool.putCachedSummariesIfEpochMatches(epochBefore, summaries)
            summaries
        }
    }

    @Throws(Throwable::class)
    override suspend fun loadConversation(id: Uuid): Conversation? {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { return it.loadConversation(id) }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val disk = inReadTransaction(pool.reader) {
                    SqliteRowCodec.readFullConversationDiskForm(
                        pool.reader,
                        id.toString().lowercase(),
                        pool.readerStatements,
                    )
                } ?: return@withContext null
                hydrateConversation(disk)
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun saveConversation(conversation: Conversation): Conversation {
        return saveWindow(conversation, windowStartSeq = Long.MIN_VALUE).conversation
    }

    @Throws(Throwable::class)
    override suspend fun importConversations(serializedConversations: List<String>) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            val importedIds: List<String> = withContext(Dispatchers.Default) {
                val validated = serializedConversations.mapIndexed { index, text ->
                    runCatching {
                        JsonInstant.decodeFromString<Conversation>(text)
                    }.getOrElse { error ->
                        throw ConversationStorageException(
                            "Failed to decode conversation import at index $index",
                            error,
                        )
                    }
                }
                val lastById = validated.associateBy { it.id }
                if (lastById.isEmpty()) return@withContext emptyList()

                // Externalize all blobs durably before mutating the database.
                // Imports never prune blobs so a rolled-back transaction leaves existing blobs intact.
                val preparedById = lastById.mapValues { (_, conversation) ->
                    blobCodec.externalize(conversation, previousMemo = null)
                }

                inImmediateTransaction(pool.writer) {
                    for ((id, prepared) in preparedById) {
                        val convIdText = id.toString().lowercase()
                        val diskConv = prepared.forDisk.copy(newConversation = false)
                        SqliteRowCodec.deleteConversationRows(
                            connection = pool.writer,
                            conversationIdText = convIdText,
                            isFts5Available = pool.isFts5Available,
                            cache = pool.writerStatements,
                        )
                        val headerJson = SqliteRowCodec.encodeHeader(diskConv)
                        val nextSeq = diskConv.messageNodes.size.toLong() * ConversationSqlSchema.SEQ_STRIDE
                        var hasImageGen = false

                        SqliteRowCodec.upsertConversationRow(
                            connection = pool.writer,
                            conversation = diskConv,
                            headerJson = headerJson,
                            messageCount = diskConv.messageNodes.size,
                            hasImageGen = false,
                            kind = ConversationSqlSchema.KIND_MAIN,
                            parentConversationId = null,
                            nextSeq = nextSeq,
                            cache = pool.writerStatements,
                        )
                        diskConv.messageNodes.forEachIndexed { nodeIndex, node ->
                            val seq = nodeIndex.toLong() * ConversationSqlSchema.SEQ_STRIDE
                            val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), node)
                            val contentHash = sha256Hex(nodeJson.encodeToByteArray())
                            val blobNames = extractNodeBlobNames(node, id)
                            val searchText = ConversationSearchText.extract(node)
                            val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(node)
                            if (nodeHasImageGen) hasImageGen = true
                            SqliteRowCodec.upsertMessageRowWithFts(
                                connection = pool.writer,
                                conversationIdText = convIdText,
                                node = node,
                                seq = seq,
                                nodeJson = nodeJson,
                                contentHash = contentHash,
                                hasImageGen = nodeHasImageGen,
                                searchText = searchText,
                                isFts5Available = pool.isFts5Available,
                                rowMayAlreadyExist = false,
                                cache = pool.writerStatements,
                            )
                            SqliteRowCodec.replaceMessageAuxiliaryRows(
                                connection = pool.writer,
                                conversationIdText = convIdText,
                                node = node,
                                blobNames = blobNames,
                                deleteExisting = false,
                                cache = pool.writerStatements,
                            )
                        }
                        if (hasImageGen) {
                            pool.writerStatements.use(SQL_SET_CONV_HAS_IMAGE_GEN) { stmt ->
                                stmt.bindText(1, convIdText)
                                stmt.step()
                            }
                        }
                    }
                }
                preparedById.keys.map { it.toString().lowercase() }
            }

            if (importedIds.isNotEmpty()) {
                withContext(Dispatchers.Default) {
                    invalidateColdStartCacheLocked()
                }
                pool.invalidateConversationsFully(importedIds)
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun deleteConversation(id: Uuid) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            val idText = id.toString().lowercase()
            val childLineIds = withContext(Dispatchers.Default) {
                val children = mutableListOf<Uuid>()
                inImmediateTransaction(pool.writer) {
                    // Cascade delete any execution lines owned by this conversation (§2.3 / §2.7).
                    CollabLedger(pool.writer).orphan(idText)
                    pool.writerStatements.use(SQL_SELECT_CHILD_EXECUTION_LINE_IDS) { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindText(2, ConversationSqlSchema.KIND_EXECUTION_LINE)
                        while (stmt.step()) {
                            runCatching { Uuid.parse(stmt.getText(0)) }.getOrNull()?.let { children += it }
                        }
                    }
                    for (childId in children) {
                        SqliteRowCodec.deleteConversationRows(
                            connection = pool.writer,
                            conversationIdText = childId.toString().lowercase(),
                            isFts5Available = pool.isFts5Available,
                            cache = pool.writerStatements,
                        )
                    }
                    SqliteRowCodec.deleteConversationRows(
                        connection = pool.writer,
                        conversationIdText = idText,
                        isFts5Available = pool.isFts5Available,
                        cache = pool.writerStatements,
                    )
                }
                for (childId in children) {
                    runCatching { blobCodec.deleteAll(childId) }
                }
                // The frozen JSON still owns its attachments for read-only recovery.
                if (!baseDir.child("$idText.json").exists()) {
                    runCatching { blobCodec.deleteAll(id) }
                }
                children
            }
            val idsToInvalidate = buildList(childLineIds.size + 1) {
                add(idText)
                for (childId in childLineIds) add(childId.toString().lowercase())
            }
            withContext(Dispatchers.Default) {
                if (idsToInvalidate.any { isColdStartCachedConversationLocked(it) }) {
                    invalidateColdStartCacheLocked()
                }
            }
            pool.invalidateConversationsFully(idsToInvalidate)
        }
    }

    @Throws(Throwable::class)
    override suspend fun updateMetadata(id: Uuid, title: String?, isPinned: Boolean?) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            val idText = id.toString().lowercase()
            val updated = withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText, pool.writerStatements)
                        ?: return@inImmediateTransaction false
                    val nextHeader = header.copy(
                        title = title ?: header.title,
                        isPinned = isPinned ?: header.isPinned,
                    )
                    updateHeaderColumns(pool.writer, pool.writerStatements, idText, nextHeader)
                    true
                }
            }
            if (updated) {
                withContext(Dispatchers.Default) {
                    if (isColdStartCachedConversationLocked(idText)) {
                        syncColdStartTailCacheFromDbLocked(pool, idText)
                    }
                }
                // Preserve writeCache & blobMemos; only header/summary/hot-window changed.
                pool.invalidateMetadataMutation(idText)
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun updateTitleIfCurrentTitleMatches(
        id: Uuid,
        title: String,
        expectedTitle: String,
    ): Boolean {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writeUpdatingCaches {
            val idText = id.toString().lowercase()
            val updated = withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText, pool.writerStatements)
                        ?: return@inImmediateTransaction false
                    if (header.title != expectedTitle) return@inImmediateTransaction false
                    updateHeaderColumns(pool.writer, pool.writerStatements, idText, header.copy(title = title))
                    true
                }
            }
            if (updated) {
                withContext(Dispatchers.Default) {
                    if (isColdStartCachedConversationLocked(idText)) {
                        syncColdStartTailCacheFromDbLocked(pool, idText)
                    }
                }
                pool.invalidateMetadataMutation(idText)
            }
            updated
        }
    }

    @Throws(Throwable::class)
    override suspend fun updateMemoryMode(id: Uuid, memoryMode: ConversationMemoryMode): Boolean {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writeUpdatingCaches {
            val idText = id.toString().lowercase()
            val changed = withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText, pool.writerStatements)
                        ?: return@inImmediateTransaction false
                    if (memoryMode == ConversationMemoryMode.POLLUTED
                        && header.memoryMode == ConversationMemoryMode.POLLUTED
                    ) {
                        return@inImmediateTransaction true
                    }
                    val effective = when {
                        memoryMode == ConversationMemoryMode.POLLUTED -> ConversationMemoryMode.POLLUTED
                        memoryMode == ConversationMemoryMode.DISABLED
                            && header.memoryMode == ConversationMemoryMode.POLLUTED -> return@inImmediateTransaction false
                        else -> memoryMode
                    }
                    updateHeaderColumns(pool.writer, pool.writerStatements, idText, header.copy(memoryMode = effective))
                    true
                }
            }
            if (changed) {
                withContext(Dispatchers.Default) {
                    if (isColdStartCachedConversationLocked(idText)) {
                        syncColdStartTailCacheFromDbLocked(pool, idText)
                    }
                }
                pool.invalidateMetadataMutation(idText)
            }
            changed
        }
    }

    // ---- Cold-start fast-lane cache & tail-first API ----

    /**
     * Reads `{baseDir}/cold-start-tail-v1.bin` without opening SQLite, running PRAGMAs,
     * or scanning all conversation summaries. Returns `null` (and cleans up corrupt files)
     * when absent, unreadable, or checksum-invalid.
     */
    @Throws(Throwable::class)
    suspend fun readColdStartTailCache(): ColdStartTailSnapshot? = withContext(Dispatchers.Default) {
        val raw = ColdStartTailCache.read(coldStartCacheFile) ?: return@withContext null
        val convId = raw.window.conversation.id
        cachedColdStartConversationId = convId.toString().lowercase()
        coldStartCacheIdLoaded = true
        val hydrated = hydrateConversation(raw.window.conversation)
        if (hydrated === raw.window.conversation) {
            raw
        } else {
            raw.copy(window = raw.window.copy(conversation = hydrated))
        }
    }

    /**
     * Cache-miss fast path: loads only the latest [limit] nodes from SQLite without expanding
     * the full active episode (which can be up to 400 nodes).
     */
    @Throws(Throwable::class)
    suspend fun loadColdStartTailWindow(
        id: Uuid,
        limit: Int = ColdStartTailCache.DEFAULT_TAIL_LIMIT,
    ): ConversationWindow? {
        val pool = ensureReady()
        val effectiveLimit = limit.coerceAtLeast(1)
        pool.fallbackLegacyStorage?.let { legacy ->
            val full = legacy.loadConversation(id) ?: return null
            val tailNodes = if (full.messageNodes.size <= effectiveLimit) {
                full.messageNodes
            } else {
                full.messageNodes.takeLast(effectiveLimit)
            }
            return ConversationWindow(
                conversation = full.copy(messageNodes = tailNodes, newConversation = false),
                windowStartSeq = Long.MIN_VALUE,
                hasOlder = full.messageNodes.size > tailNodes.size,
                totalNodeCount = full.messageNodes.size,
            )
        }
        val idText = id.toString().lowercase()
        return pool.readerMutex.withLock {
            val epochBefore = pool.currentWriteEpoch()

            data class TailLoadResult(
                val window: ConversationWindow,
                val warmEntries: List<Pair<String, CachedNodeWrite>>,
            )

            val loaded: TailLoadResult = withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) {
                    val row = readConversationMetaRow(pool.reader, pool.readerStatements, idText)
                        ?: return@inReadTransaction null
                    val header = row.header
                    val isExecutionLine = row.kind == ConversationSqlSchema.KIND_EXECUTION_LINE
                    val totalNodeCount = countMessages(pool.reader, pool.readerStatements, idText)
                    if (totalNodeCount == 0) {
                        val emptyWindow = ConversationWindow(
                            conversation = header.copy(messageNodes = emptyList(), newConversation = false),
                            windowStartSeq = Long.MIN_VALUE,
                            hasOlder = false,
                            totalNodeCount = 0,
                            isExecutionLine = isExecutionLine,
                        )
                        return@inReadTransaction TailLoadResult(emptyWindow, emptyList())
                    }

                    val hydratedNodes = ArrayList<MessageNode>(minOf(totalNodeCount, effectiveLimit))
                    val warmEntries = ArrayList<Pair<String, CachedNodeWrite>>(minOf(totalNodeCount, effectiveLimit))
                    var actualStartSeq = Long.MIN_VALUE

                    pool.readerStatements.use(SQL_LOAD_COLD_START_TAIL_ROWS) { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindInt(2, effectiveLimit)
                        while (stmt.step()) {
                            val nodeId = stmt.getText(0)
                            val seq = stmt.getLong(1)
                            val diskNode = JsonInstant.decodeFromString<MessageNode>(stmt.getText(2))
                            val contentHash = stmt.getText(3)
                            if (actualStartSeq == Long.MIN_VALUE) {
                                actualStartSeq = seq
                            }
                            if (lazyBlobHydration) {
                                val hydratedNode = blobCodec.hydrateLazyNode(id, diskNode)
                                hydratedNodes += hydratedNode
                                warmEntries += nodeId to CachedNodeWrite(hydratedNode, contentHash)
                            } else {
                                val resolved = blobCodec.resolveNode(id, diskNode)
                                hydratedNodes += resolved.node
                                if (!resolved.hadFailures) {
                                    warmEntries += nodeId to CachedNodeWrite(resolved.node, contentHash)
                                }
                            }
                        }
                    }

                    val hasOlder = if (hydratedNodes.isEmpty()) {
                        false
                    } else {
                        hasMessagesBefore(pool.reader, pool.readerStatements, idText, actualStartSeq)
                    }

                    TailLoadResult(
                        window = ConversationWindow(
                            conversation = header.copy(messageNodes = hydratedNodes, newConversation = false),
                            windowStartSeq = actualStartSeq,
                            hasOlder = hasOlder,
                            totalNodeCount = totalNodeCount,
                            isExecutionLine = isExecutionLine,
                        ),
                        warmEntries = warmEntries,
                    )
                }
            } ?: return@withLock null

            if (loaded.warmEntries.isNotEmpty()) {
                pool.warmWriteCacheIfEpochMatches(epochBefore, idText, loaded.warmEntries)
            }
            loaded.window
        }
    }

    /**
     * Zero-JSON-decode SQLite validation stamp for verifying whether a [ColdStartTailSnapshot]
     * matches the current database state during background reconciliation.
     */
    @Throws(Throwable::class)
    suspend fun readColdStartValidationStamp(id: Uuid): ColdStartValidationStamp? {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return null
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) {
                    readColdStartValidationStampOnConnection(
                        connection = pool.reader,
                        statements = pool.readerStatements,
                        id = id,
                    )
                }
            }
        }
    }

    /**
     * Writes (or refreshes) `{baseDir}/cold-start-tail-v1.bin` for [id] using the authoritative
     * SQLite state under `writerMutex`. Returns `false` if [id] does not exist, is not a main
     * conversation, or storage is in read-only legacy fallback mode.
     */
    @Throws(Throwable::class)
    suspend fun refreshColdStartTailCache(
        id: Uuid,
        limit: Int = ColdStartTailCache.DEFAULT_TAIL_LIMIT,
    ): Boolean {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return false
        val idText = id.toString().lowercase()
        val effectiveLimit = limit.coerceAtLeast(1)
        return pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                writeColdStartTailCacheFromDbLocked(pool, idText, effectiveLimit)
            }
        }
    }

    /**
     * Deletes `{baseDir}/cold-start-tail-v1.bin` unconditionally (when [ifMatchesId] is `null`)
     * or only when it currently caches [ifMatchesId].
     */
    @Throws(Throwable::class)
    suspend fun invalidateColdStartTailCache(ifMatchesId: Uuid? = null) {
        val targetIdText = ifMatchesId?.toString()?.lowercase()
        val existingPool = poolRef
        if (existingPool != null) {
            existingPool.writerMutex.withLock {
                withContext(Dispatchers.Default) {
                    if (targetIdText == null || isColdStartCachedConversationLocked(targetIdText)) {
                        invalidateColdStartCacheLocked()
                    }
                }
            }
        } else {
            withContext(Dispatchers.Default) {
                if (targetIdText == null || isColdStartCachedConversationLocked(targetIdText)) {
                    invalidateColdStartCacheLocked()
                }
            }
        }
    }

    // ---- Window & paging API (§2.3 & §2.4) ----

    @Throws(Throwable::class)
    suspend fun loadHotWindow(
        id: Uuid,
        minTail: Int = 80,
        hardCap: Int = 400,
    ): ConversationWindow? {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            val full = legacy.loadConversation(id) ?: return null
            return ConversationWindow(
                conversation = full,
                windowStartSeq = Long.MIN_VALUE,
                hasOlder = false,
                totalNodeCount = full.messageNodes.size,
            )
        }
        val idText = id.toString().lowercase()
        val effectiveMinTail = minTail.coerceAtLeast(1)
        val effectiveHardCap = hardCap.coerceAtLeast(1)
        val cacheKey = HotWindowCacheKey(idText, effectiveMinTail, effectiveHardCap, lazyBlobHydration)

        pool.getCachedHotWindow(cacheKey)?.let { return it }

        return pool.readerMutex.withLock {
            pool.getCachedHotWindow(cacheKey)?.let { return@withLock it }
            val epochBefore = pool.currentWriteEpoch()

            data class HotWindowLoadResult(
                val window: ConversationWindow,
                val warmEntries: List<Pair<String, CachedNodeWrite>>,
                val cacheableWindow: Boolean,
            )

            val loaded: HotWindowLoadResult = withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) {
                    val row = readConversationMetaRow(pool.reader, pool.readerStatements, idText)
                        ?: return@inReadTransaction null
                    val header = row.header
                    val isExecutionLine = row.kind == ConversationSqlSchema.KIND_EXECUTION_LINE
                    val totalNodeCount = countMessages(pool.reader, pool.readerStatements, idText)
                    if (totalNodeCount == 0) {
                        val emptyWindow = ConversationWindow(
                            conversation = header.copy(messageNodes = emptyList(), newConversation = false),
                            windowStartSeq = Long.MIN_VALUE,
                            hasOlder = false,
                            totalNodeCount = 0,
                            isExecutionLine = isExecutionLine,
                        )
                        return@inReadTransaction HotWindowLoadResult(
                            window = emptyWindow,
                            warmEntries = emptyList(),
                            cacheableWindow = true,
                        )
                    }

                    // Tail start seq (smallest seq among the last minTail nodes)
                    var tailStartSeq = Long.MIN_VALUE
                    pool.readerStatements.use(SQL_SELECT_TAIL_SEQS) { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindInt(2, effectiveMinTail)
                        while (stmt.step()) {
                            tailStartSeq = stmt.getLong(0)
                        }
                    }

                    // Current Episode start seq = first message with seq > last episode's end_seq
                    val lastEpisodeEndSeq = ConversationEpisodeRows.lastEpisodeEndSeq(
                        pool.reader,
                        id,
                        pool.readerStatements,
                    )
                    val episodeStartSeq: Long? = if (lastEpisodeEndSeq != null) {
                        pool.readerStatements.use(SQL_SELECT_MIN_SEQ_AFTER) { stmt ->
                            stmt.bindText(1, idText)
                            stmt.bindLong(2, lastEpisodeEndSeq)
                            if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else null
                        }
                    } else null

                    val candidateStartSeq = if (episodeStartSeq != null) {
                        minOf(tailStartSeq, episodeStartSeq)
                    } else {
                        tailStartSeq
                    }

                    // Load rows >= candidateStartSeq capped to the latest hardCap rows, including content_hash for writeCache warmup.
                    val hydratedNodes = ArrayList<MessageNode>()
                    val warmEntries = ArrayList<Pair<String, CachedNodeWrite>>()
                    var actualStartSeq = Long.MIN_VALUE
                    var anyResolvedDiskRefs = false
                    var anyResolveFailures = false

                    pool.readerStatements.use(SQL_LOAD_HOT_WINDOW_ROWS) { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindLong(2, candidateStartSeq)
                        stmt.bindInt(3, effectiveHardCap)
                        while (stmt.step()) {
                            val nodeId = stmt.getText(0)
                            val seq = stmt.getLong(1)
                            val diskNode = JsonInstant.decodeFromString<MessageNode>(stmt.getText(2))
                            val contentHash = stmt.getText(3)
                            if (actualStartSeq == Long.MIN_VALUE) {
                                actualStartSeq = seq
                            }
                            if (lazyBlobHydration) {
                                val hydratedNode = blobCodec.hydrateLazyNode(id, diskNode)
                                hydratedNodes += hydratedNode
                                warmEntries += nodeId to CachedNodeWrite(hydratedNode, contentHash)
                            } else {
                                val resolved = blobCodec.resolveNode(id, diskNode)
                                hydratedNodes += resolved.node
                                if (resolved.diskRefs.isNotEmpty()) anyResolvedDiskRefs = true
                                if (resolved.hadFailures) {
                                    anyResolveFailures = true
                                } else {
                                    warmEntries += nodeId to CachedNodeWrite(resolved.node, contentHash)
                                }
                            }
                        }
                    }

                    val hasOlder = if (hydratedNodes.isEmpty()) {
                        false
                    } else {
                        hasMessagesBefore(pool.reader, pool.readerStatements, idText, actualStartSeq)
                    }

                    val window = ConversationWindow(
                        conversation = header.copy(
                            messageNodes = hydratedNodes,
                            newConversation = false,
                        ),
                        windowStartSeq = actualStartSeq,
                        hasOlder = hasOlder,
                        totalNodeCount = totalNodeCount,
                        isExecutionLine = isExecutionLine,
                    )
                    HotWindowLoadResult(
                        window = window,
                        warmEntries = warmEntries,
                        cacheableWindow = lazyBlobHydration || (!anyResolvedDiskRefs && !anyResolveFailures),
                    )
                }
            } ?: return@withLock null

            pool.recordHotWindowRead(
                expectedEpoch = epochBefore,
                conversationIdText = idText,
                cacheKey = cacheKey,
                window = if (loaded.cacheableWindow) loaded.window else null,
                warmEntries = loaded.warmEntries,
            )
            loaded.window
        }
    }

    @Throws(Throwable::class)
    suspend fun loadOlderNodes(
        id: Uuid,
        beforeSeq: Long,
        limit: Int = 60,
    ): NodePage {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null || limit <= 0 || beforeSeq == Long.MIN_VALUE) {
            return NodePage(emptyList(), firstSeq = Long.MIN_VALUE, hasOlder = false)
        }
        return pool.readerMutex.withLock {
            val epochBefore = pool.currentWriteEpoch()
            val idText = id.toString().lowercase()

            data class OlderLoadResult(
                val page: NodePage,
                val warmEntries: List<Pair<String, CachedNodeWrite>>,
            )

            val loaded = withContext(Dispatchers.Default) {
                val nodes = ArrayList<MessageNode>()
                val warmEntries = ArrayList<Pair<String, CachedNodeWrite>>()
                var firstSeq = Long.MIN_VALUE

                pool.readerStatements.use(SQL_LOAD_OLDER_NODES) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, beforeSeq)
                    stmt.bindInt(3, limit)
                    while (stmt.step()) {
                        val nodeId = stmt.getText(0)
                        val seq = stmt.getLong(1)
                        val diskNode = JsonInstant.decodeFromString<MessageNode>(stmt.getText(2))
                        val contentHash = stmt.getText(3)
                        if (firstSeq == Long.MIN_VALUE) {
                            firstSeq = seq
                        }
                        if (lazyBlobHydration) {
                            val hydratedNode = blobCodec.hydrateLazyNode(id, diskNode)
                            nodes += hydratedNode
                            warmEntries += nodeId to CachedNodeWrite(hydratedNode, contentHash)
                        } else {
                            val resolved = blobCodec.resolveNode(id, diskNode)
                            nodes += resolved.node
                            if (!resolved.hadFailures) {
                                warmEntries += nodeId to CachedNodeWrite(resolved.node, contentHash)
                            }
                        }
                    }
                }
                val hasOlder = if (nodes.isEmpty()) {
                    false
                } else {
                    hasMessagesBefore(pool.reader, pool.readerStatements, idText, firstSeq)
                }
                OlderLoadResult(
                    page = NodePage(nodes = nodes, firstSeq = firstSeq, hasOlder = hasOlder),
                    warmEntries = warmEntries,
                )
            }

            if (loaded.warmEntries.isNotEmpty()) {
                pool.warmWriteCacheIfEpochMatches(epochBefore, idText, loaded.warmEntries)
            }
            loaded.page
        }
    }

    @Throws(Throwable::class)
    suspend fun saveWindow(
        conversation: Conversation,
        windowStartSeq: Long,
    ): ConversationWindow {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writeUpdatingCaches {
            checkNotNull(saveWindowLocked(pool, conversation, windowStartSeq))
        }
    }

    // Session-only counters. Clients record the operations they own, especially TTS and model starts.
    private val collabCounts = MutableStateFlow(
        listOf("execute_start", "report_start", "delivery_commit", "final_visible_insert", "duplicate_suppressed",
            "stale_claim_rejected", "sync_export", "memory_source", "speak").associateWith { 0L },
    )

    fun recordCollabActivity(name: String) {
        if (name in collabCounts.value) collabCounts.update { it + (name to it.getValue(name) + 1L) }
    }

    fun collabDiagnostics(): String = collabJson.encodeToString(collabCounts.value)

    private suspend fun <T> collabTransaction(block: CollabLedger.() -> T): T {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writeUpdatingCaches {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) { CollabLedger(pool.writer).block() }
            }
        }
    }

    private suspend fun <T> collabRead(block: CollabLedger.() -> T): T {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) { CollabLedger(pool.reader).block() }
            }
        }
    }

    // Use the authenticated participant. Offset is local pagination only, never a sync cursor.
    // Task detail version 0 selects the latest version. View patches support unread, archived,
    // archivedAtMs and lastViewedAtMs. Null timestamps clear those fields.
    @Throws(Throwable::class)
    suspend fun collabCenter(realm: String, participantId: String, limit: Int = 50, offset: Int = 0): String =
        collabRead { center(realm, participantId, limit, offset) }

    @Throws(Throwable::class)
    suspend fun collabTaskDetail(realm: String, participantId: String, taskId: String, resultVersion: Int = 0): String? =
        collabRead { detail(realm, participantId, taskId, resultVersion) }

    @Throws(Throwable::class)
    suspend fun collabViewState(realm: String, participantId: String, taskId: String): String? =
        collabRead { view(realm, participantId, taskId)?.toString() }

    @Throws(Throwable::class)
    suspend fun updateCollabView(realm: String, participantId: String, taskId: String, json: String): String? =
        collabTransaction { updateView(realm, participantId, taskId, json) }

    @Throws(Throwable::class)
    suspend fun collabSyncCursor(realm: String, participantId: String, streamKey: String): Long =
        collabRead { cursor(realm, participantId, streamKey) }

    @Throws(Throwable::class)
    suspend fun advanceCollabSyncCursor(realm: String, participantId: String, streamKey: String, cursorValue: Long): Long =
        collabTransaction { advance(realm, participantId, streamKey, cursorValue) }

    @Throws(Throwable::class)
    suspend fun receiveCollabInboxEvent(
        json: String, verifiedRealm: String, verifiedOrigin: String, localDevice: String,
        verifiedConversation: String,
    ): String =
        collabTransaction {
            val result = receive(decodeCollabReceipt(json, verifiedRealm), verifiedOrigin, localDevice,
                verifiedConversation, committed = false, reconcile = false, inbox = true) { _, _ -> error("inbox insert") }
            collabJson.encodeToString(CollabProjectionResult.serializer(), result)
        }

    // Mirror successful authority claim/fail responses only. Only a true claim may start generation.
    @Throws(Throwable::class)
    suspend fun recordCollabSummaryClaim(
        realm: String, taskId: String, resultVersion: Int, deliveryId: String, owner: String,
        claimEpoch: Long, claimRequestId: String, leaseUntilMs: Long,
    ): Boolean =
        collabTransaction {
            claimSummary(realm, taskId, resultVersion, deliveryId, owner, claimEpoch, claimRequestId, leaseUntilMs)
        }

    @Throws(Throwable::class)
    suspend fun failCollabSummary(
        realm: String, taskId: String, resultVersion: Int, deliveryId: String, owner: String,
        claimEpoch: Long, claimRequestId: String,
    ): Boolean =
        collabTransaction {
            failSummary(realm, taskId, resultVersion, deliveryId, owner, claimEpoch, claimRequestId)
        }

    // Pass only expired references confirmed unused by the attachment owner. Never deletes files.
    @Throws(Throwable::class)
    suspend fun pruneCollabHistory(
        realm: String, bodyDays: Int = 30, historyDays: Int = 90, expiredAttachmentRefsJson: String = "[]",
    ): Int =
        collabTransaction { prune(realm, bodyDays, historyDays, expiredAttachmentRefsJson) }

    @Throws(Throwable::class)
    suspend fun bindCollabAlias(json: String): Boolean =
        collabTransaction { bind(collabJson.decodeFromString<CollabAlias>(json)) }

    @Throws(Throwable::class)
    suspend fun resolveCollabAlias(realm: String, type: String, value: String): String? =
        collabRead { resolve(realm, type, value)?.let { collabJson.encodeToString(CollabAlias.serializer(), it) } }

    @Throws(Throwable::class)
    suspend fun collabProjection(realm: String, taskId: String, resultVersion: Int): String? =
        collabRead {
            status(realm, taskId, resultVersion)?.let { collabJson.encodeToString(CollabProjectionResult.serializer(), it) }
        }

    @Throws(Throwable::class)
    suspend fun pendingCollabDeliveries(realm: String, limit: Int): String = collabRead { pending(realm, limit) }

    @Throws(Throwable::class)
    suspend fun acknowledgeCollabDelivery(realm: String, deliveryId: String) {
        collabTransaction { ack(realm, deliveryId) }
    }

    // Use the authenticated realm, paired participant, local identity and originating ledger, never wire values.
    @Throws(Throwable::class)
    suspend fun receiveCollabEvent(
        json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String,
    ): String = collabTransaction {
        val result = receive(decodeCollabReceipt(json, verifiedRealm), verifiedSource, localDevice, verifiedConversation,
            committed = false, reconcile = false) { _, _ -> error("uncommitted projection") }
        collabJson.encodeToString(CollabProjectionResult.serializer(), result)
    }

    @Throws(Throwable::class)
    suspend fun reconcileCollabDelivery(
        json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String,
    ): String = collabTransaction {
        val result = receive(decodeCollabReceipt(json, verifiedRealm), verifiedSource, localDevice, verifiedConversation,
            committed = true, reconcile = true) { _, _ -> error("historical insert") }
        collabJson.encodeToString(CollabProjectionResult.serializer(), result)
    }

    private class CollabWrite(
        val receipt: CollabReceipt, val source: String, val device: String, val conversation: String,
        val finalNode: MessageNode?, val cardNode: MessageNode?,
    ) {
        lateinit var result: CollabProjectionResult
    }

    /** Invoke only after authority commit. Append the fixed final ID to the current disk tail,
     * updating only the identified card. Never replace history with a stale caller window. */
    @Throws(Throwable::class)
    suspend fun projectCollabDelivery(
        json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String,
        finalNode: MessageNode?, cardNode: MessageNode?,
    ): String {
        val receipt = decodeCollabReceipt(json, verifiedRealm)
        require(receipt.deliveryMode != "silent" || finalNode == null)
        val pool = ensureReady()
        requireWritable(pool)
        val write = CollabWrite(receipt, verifiedSource, localDevice, verifiedConversation, finalNode, cardNode)
        pool.writeUpdatingCaches { saveWindowLocked(pool, collab = write) }
        if (write.result.inserted) recordCollabActivity("final_visible_insert")
        else if (!write.result.cardUpdated && write.result.status in setOf("projected", "acked") &&
            receipt.deliveryMode != "silent") recordCollabActivity("duplicate_suppressed")
        return collabJson.encodeToString(CollabProjectionResult.serializer(), write.result)
    }

    private suspend fun saveWindowLocked(
        pool: DbPool,
        incomingWindow: Conversation? = null,
        fromSeq: Long = Long.MIN_VALUE,
        collab: CollabWrite? = null,
    ): ConversationWindow? {
        var windowStartSeq = fromSeq
        val id = incomingWindow?.id ?: Uuid.parse(requireNotNull(collab).conversation)
        val idText = id.toString().lowercase()
        val (writeCacheSnapshot, previousMemo) = pool.readWriteCacheAndMemo(idText)
        val nextMemo = previousMemo ?: BlobRefMemo()

        data class SaveOutcome(
            val window: ConversationWindow,
            val deletedNodeIds: List<String>,
            val cacheDrops: Set<String>,
            val pendingCacheUpdates: Map<String, CachedNodeWrite>,
        )

        val outcome = withContext(Dispatchers.Default) {
            val blobCandidates = mutableSetOf<String>()
            var anyPlaceholder = false
            var returnedNodes: List<MessageNode> = emptyList()
            lateinit var mergedConversation: Conversation
            var newWindowStartSeq = Long.MIN_VALUE
            var hasOlder = false
            var isExecutionLine = false
            var totalNodeCount = 0
            var hasImageGen = false
            var committedNextSeq = 0L
            var committedAssignedSeqs = LongArray(0)
            var lastCommittedNodeId: String? = null
            var lastCommittedContentHash: String? = null
            var deletedNodeIds: List<String> = emptyList()
            val pendingCacheUpdates = LinkedHashMap<String, CachedNodeWrite>()
            val cacheDrops = mutableSetOf<String>()

            inImmediateTransaction(pool.writer) {
                val existingRow = readConversationMetaRow(pool.writer, pool.writerStatements, idText)
                val existingWindowRows = LinkedHashMap<String, ExistingNodeMeta>()
                if (collab != null) {
                    // Only the selected card belongs to this diff. Unrelated rows, including messages
                    // appended by other writers, must neither be rewritten nor be treated as deletions.
                    collab.result = CollabLedger(pool.writer).receive(collab.receipt, collab.source, collab.device,
                        collab.conversation, committed = true, reconcile = false) { insert, update ->
                        val header = checkNotNull(existingRow).header
                        val nodes = mutableListOf<MessageNode>()
                        windowStartSeq = existingRow.nextSeq
                        if (update) {
                            val replacement = requireNotNull(collab.cardNode)
                            val card = requireNotNull(collab.receipt.cardMessageId).lowercase()
                            require(replacement.messages.size == 1 && replacement.currentMessage.id.toString() == card)
                            pool.writer.prepare("""SELECT node_id,seq,content_hash,node_json FROM messages
                                WHERE conversation_id=? AND selected_message_id=?""").use { row ->
                                row.bindText(1, idText)
                                row.bindText(2, card)
                                require(row.step())
                                windowStartSeq = row.getLong(1)
                                val key = row.getText(0)
                                existingWindowRows[key] = ExistingNodeMeta(key, windowStartSeq, row.getText(2))
                                val original = JsonInstant.decodeFromString(MessageNode.serializer(), row.getText(3))
                                require(original.currentMessage.role == replacement.currentMessage.role)
                                nodes.add(original.copy(messages = original.messages.map {
                                    if (it.id == replacement.currentMessage.id) replacement.currentMessage else it
                                }))
                            }
                        }
                        if (insert) {
                            val final = requireNotNull(collab.finalNode)
                            require(final.messages.size == 1 && final.currentMessage.role == MessageRole.ASSISTANT &&
                                final.currentMessage.id.toString() == collab.receipt.visibleMessageId?.lowercase())
                            require(!pool.writer.prepare("SELECT 1 FROM messages WHERE conversation_id=? AND node_id=?").use {
                                it.bindText(1, idText)
                                it.bindText(2, final.id.toString())
                                it.step()
                            })
                            nodes.add(final)
                        }
                        mergedConversation = header.copy(messageNodes = nodes, updateAt = Clock.System.now())
                    }
                    if (!collab.result.inserted && !collab.result.cardUpdated) return@inImmediateTransaction
                } else {
                    val incoming = requireNotNull(incomingWindow)
                    mergedConversation = if (existingRow != null) {
                        mergeMessageWriteWithExistingMetadata(incoming, existingRow.header)
                    } else incoming
                    // Step 1: Read existing rows in window (seq >= windowStartSeq)
                    pool.writerStatements.use(SQL_SELECT_EXISTING_WINDOW_ROWS) { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindLong(2, windowStartSeq)
                        while (stmt.step()) {
                            val nodeId = stmt.getText(0)
                            existingWindowRows[nodeId] = ExistingNodeMeta(nodeId, stmt.getLong(1), stmt.getText(2))
                        }
                    }
                }
                val kind = existingRow?.kind ?: ConversationSqlSchema.KIND_MAIN
                isExecutionLine = kind == ConversationSqlSchema.KIND_EXECUTION_LINE
                val parentId = existingRow?.parentConversationId
                val currentNextSeq = existingRow?.nextSeq ?: 0L

                val incomingNodes = mergedConversation.messageNodes
                val incomingNodeIds = incomingNodes.map { it.id.toString().lowercase() }
                val incomingIdSet = incomingNodeIds.toHashSet()
                if (incomingIdSet.size != incomingNodeIds.size) {
                    throw ConversationStorageException("Duplicate MessageNode id in saveWindow for $id")
                }

                // Step 2: Stale window guard (§2.4 step 2)
                if (windowStartSeq > Long.MIN_VALUE && incomingNodeIds.isNotEmpty()) {
                    val unknownInWindow = incomingNodeIds.filter { it !in existingWindowRows }
                    if (unknownInWindow.isNotEmpty()
                        && anyNodeExistsBeforeSeq(pool.writer, idText, windowStartSeq, unknownInWindow)
                    ) {
                        throw ConversationStorageException("stale window")
                    }
                }

                // Ensure parent row exists in `conversations` before inserting child rows (FK constraint).
                if (existingRow == null) {
                    SqliteRowCodec.upsertConversationRow(
                        connection = pool.writer,
                        conversation = mergedConversation,
                        headerJson = SqliteRowCodec.encodeHeader(mergedConversation),
                        messageCount = 0,
                        hasImageGen = false,
                        kind = kind,
                        parentConversationId = parentId,
                        nextSeq = 0L,
                        cache = pool.writerStatements,
                    )
                }

                // Step 3: Delete window rows absent from incoming
                deletedNodeIds = existingWindowRows.keys.filter { it !in incomingIdSet }
                for (delNodeId in deletedNodeIds) {
                    collectBlobRefsForNode(pool.writer, pool.writerStatements, idText, delNodeId, blobCandidates)
                    SqliteRowCodec.deleteMessageRow(
                        connection = pool.writer,
                        conversationIdText = idText,
                        nodeIdText = delNodeId,
                        isFts5Available = pool.isFts5Available,
                        cache = pool.writerStatements,
                    )
                }

                // Step 4: Plan sequences & update episode cached seqs on renumber
                val seqPlan = ConversationNodeDiff.planSequences(
                    incomingNodeIds = incomingNodeIds,
                    existingByNodeId = existingWindowRows,
                    windowStartSeq = windowStartSeq,
                    currentNextSeq = currentNextSeq,
                )

                val renumberedSeqByNodeId = HashMap<String, Long>()
                if (seqPlan.didRenumber) {
                    for (i in incomingNodeIds.indices) {
                        val nodeId = incomingNodeIds[i]
                        val newSeq = seqPlan.assignedSeqs[i]
                        val oldSeq = existingWindowRows[nodeId]?.seq
                        if (oldSeq != null && oldSeq != newSeq) {
                            renumberedSeqByNodeId[nodeId] = newSeq
                        }
                    }
                }

                // Step 5: Per-node diff & upsert
                val resultNodes = ArrayList<MessageNode>(incomingNodes.size)
                for (i in incomingNodes.indices) {
                    val node = incomingNodes[i]
                    val nodeId = incomingNodeIds[i]
                    val targetSeq = seqPlan.assignedSeqs[i]
                    val existing = existingWindowRows[nodeId]
                    val cached = writeCacheSnapshot[nodeId]

                    if (existing != null && cached != null && cached.matches(node, existing.contentHash)) {
                        if (existing.seq != targetSeq) {
                            updateMessageSeq(pool.writer, pool.writerStatements, idText, nodeId, targetSeq)
                        }
                        resultNodes += node
                        pendingCacheUpdates[nodeId] = cached
                        lastCommittedNodeId = nodeId
                        lastCommittedContentHash = existing.contentHash
                        continue
                    }

                    val preparedNode = blobCodec.externalizeNode(
                        conversationId = id,
                        node = node,
                        previousMemo = previousMemo,
                        memo = nextMemo,
                    )
                    if (preparedNode.containsPlaceholder) {
                        anyPlaceholder = true
                    }
                    val diskNode = preparedNode.forDisk
                    val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), diskNode)
                    val contentHash = sha256Hex(nodeJson.encodeToByteArray())
                    // Preserve original `node` reference when it already has valid qualified
                    // `amber-blob://{convId}/{sha}` refs (no inline->blob externalization occurred),
                    // preventing permanent cache-miss ping-pong on image nodes.
                    val returnNode = if (lazyBlobHydration) {
                        if (!preparedNode.needsLazyRehydration) {
                            node
                        } else {
                            blobCodec.hydrateLazyNode(id, diskNode)
                        }
                    } else {
                        node
                    }

                    if (existing != null && existing.contentHash == contentHash) {
                        if (existing.seq != targetSeq) {
                            updateMessageSeq(pool.writer, pool.writerStatements, idText, nodeId, targetSeq)
                        }
                    } else {
                        if (existing != null) {
                            collectBlobRefsForNode(pool.writer, pool.writerStatements, idText, nodeId, blobCandidates)
                        }
                        val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(diskNode)
                        val searchText = ConversationSearchText.extract(diskNode)
                        SqliteRowCodec.upsertMessageRowWithFts(
                            connection = pool.writer,
                            conversationIdText = idText,
                            node = diskNode,
                            seq = targetSeq,
                            nodeJson = nodeJson,
                            contentHash = contentHash,
                            hasImageGen = nodeHasImageGen,
                            searchText = searchText,
                            isFts5Available = pool.isFts5Available,
                            rowMayAlreadyExist = existing != null,
                            cache = pool.writerStatements,
                        )
                        onMessageRowUpsertedForTesting?.invoke(nodeId)
                        SqliteRowCodec.replaceMessageAuxiliaryRows(
                            connection = pool.writer,
                            conversationIdText = idText,
                            node = diskNode,
                            blobNames = preparedNode.referenced,
                            deleteExisting = existing != null,
                            cache = pool.writerStatements,
                        )
                    }

                    resultNodes += returnNode
                    lastCommittedNodeId = nodeId
                    lastCommittedContentHash = contentHash
                    if (!preparedNode.containsPlaceholder) {
                        pendingCacheUpdates[nodeId] = CachedNodeWrite(returnNode, contentHash)
                    } else {
                        cacheDrops += nodeId
                    }
                }

                if (renumberedSeqByNodeId.isNotEmpty()) {
                    ConversationEpisodeRows.syncEpisodeSeqsForRenumberedNodes(
                        connection = pool.writer,
                        conversationIdText = idText,
                        newSeqByNodeId = renumberedSeqByNodeId,
                        cache = pool.writerStatements,
                    )
                }

                // Step 6: Update `conversations` header & aggregates
                totalNodeCount = countMessages(pool.writer, pool.writerStatements, idText)
                hasImageGen = hasAnyImageGenerationTool(pool.writer, pool.writerStatements, idText)
                committedNextSeq = seqPlan.nextSeq
                committedAssignedSeqs = seqPlan.assignedSeqs
                val headerJson = SqliteRowCodec.encodeHeader(mergedConversation)
                SqliteRowCodec.upsertConversationRow(
                    connection = pool.writer,
                    conversation = mergedConversation,
                    headerJson = headerJson,
                    messageCount = totalNodeCount,
                    hasImageGen = hasImageGen,
                    kind = kind,
                    parentConversationId = parentId,
                    nextSeq = seqPlan.nextSeq,
                    cache = pool.writerStatements,
                )

                newWindowStartSeq = when {
                    seqPlan.assignedSeqs.isNotEmpty() -> seqPlan.assignedSeqs[0]
                    totalNodeCount == 0 -> Long.MIN_VALUE
                    else -> windowStartSeq
                }
                hasOlder = if (totalNodeCount == 0 || newWindowStartSeq == Long.MIN_VALUE) {
                    false
                } else {
                    hasMessagesBefore(pool.writer, pool.writerStatements, idText, newWindowStartSeq)
                }
                returnedNodes = resultNodes
            }

            if (collab != null && !collab.result.inserted && !collab.result.cardUpdated) return@withContext null
            // Step 7: Post-commit blob pruning (§2.4 step 7)
            if (blobCandidates.isNotEmpty() && !anyPlaceholder) {
                val unreferenced = blobCandidates.filter { blobName ->
                    !isBlobReferenced(pool.writer, pool.writerStatements, idText, blobName)
                }
                if (unreferenced.isNotEmpty()) {
                    runCatching {
                        val legacyFile = baseDir.child("$idText.json")
                        val legacyRefs = if (legacyFile.exists()) {
                            JsonInstant.decodeFromString<Conversation>(legacyFile.readText() ?: return@runCatching)
                                .messageNodes.flatMapTo(mutableSetOf()) { extractNodeBlobNames(it, id) }
                        } else {
                            emptySet()
                        }
                        val hasRemaining = hasAnyBlobRefs(pool.writer, pool.writerStatements, idText)
                        blobCodec.deleteUnreferencedBlobs(id, unreferenced - legacyRefs, hasRemaining)
                    }
                }
            }

            // Step 8: Keep cold-start tail cache in sync when this conversation owns it.
            if (!isExecutionLine && isColdStartCachedConversationLocked(idText)) {
                val tailLimit = ColdStartTailCache.DEFAULT_TAIL_LIMIT
                if (collab == null && lazyBlobHydration && !anyPlaceholder && (returnedNodes.size >= tailLimit || !hasOlder)) {
                    val synced = runCatching {
                        val tailCount = minOf(returnedNodes.size, tailLimit)
                        val dropCount = returnedNodes.size - tailCount
                        val tailNodes = if (dropCount == 0) {
                            returnedNodes
                        } else {
                            returnedNodes.subList(dropCount, returnedNodes.size)
                        }
                        val tailWindowStartSeq = if (tailNodes.isEmpty()) {
                            Long.MIN_VALUE
                        } else {
                            committedAssignedSeqs[dropCount]
                        }
                        val tailHasOlder = if (tailNodes.isEmpty()) false else (hasOlder || dropCount > 0)
                        val branchId = readBranchIdentifierOnConnection(pool.writer, pool.writerStatements, idText)
                        val tailConv = mergedConversation.copy(messageNodes = tailNodes, newConversation = false)
                        val summary = ConversationSummary(
                            id = mergedConversation.id,
                            title = mergedConversation.title,
                            assistantId = mergedConversation.assistantId,
                            createAt = mergedConversation.createAt,
                            updateAt = mergedConversation.updateAt,
                            isPinned = mergedConversation.isPinned,
                            messageCount = totalNodeCount,
                            memoryMode = mergedConversation.memoryMode,
                            hasImageGenerationTool = hasImageGen,
                        )
                        ColdStartTailCache.write(
                            coldStartCacheFile,
                            ColdStartTailSnapshot(
                                window = ConversationWindow(
                                    conversation = tailConv,
                                    windowStartSeq = tailWindowStartSeq,
                                    hasOlder = tailHasOlder,
                                    totalNodeCount = totalNodeCount,
                                    isExecutionLine = false,
                                ),
                                summary = summary,
                                branchIdentifier = branchId,
                                dbNextSeq = committedNextSeq,
                                lastNodeId = if (tailNodes.isEmpty()) null else lastCommittedNodeId,
                                lastNodeContentHash = if (tailNodes.isEmpty()) null else lastCommittedContentHash,
                            ),
                        )
                        cachedColdStartConversationId = idText
                        coldStartCacheIdLoaded = true
                    }.isSuccess
                    if (!synced) {
                        invalidateColdStartCacheLocked()
                    }
                } else {
                    syncColdStartTailCacheFromDbLocked(pool, idText)
                }
            }

            val returnedConversation = mergedConversation.copy(
                messageNodes = returnedNodes,
                newConversation = false,
            )
            SaveOutcome(
                window = ConversationWindow(
                    conversation = returnedConversation,
                    windowStartSeq = newWindowStartSeq,
                    hasOlder = hasOlder,
                    totalNodeCount = totalNodeCount,
                    isExecutionLine = isExecutionLine,
                ),
                deletedNodeIds = deletedNodeIds,
                cacheDrops = cacheDrops,
                pendingCacheUpdates = pendingCacheUpdates,
            )
        }

        if (outcome == null) return null
        // Update write cache, blob memo, and invalidate summary/hot-window caches only after COMMIT succeeds.
        pool.commitSaveWindowCaches(
            conversationIdText = idText,
            deletedNodeIds = outcome.deletedNodeIds,
            cacheDrops = outcome.cacheDrops,
            pendingCacheUpdates = outcome.pendingCacheUpdates,
            memo = nextMemo,
        )
        return outcome.window
    }

    // ---- Search, direct lookup & branch identity (§2.3) ----

    @Throws(Throwable::class)
    suspend fun searchMessages(
        query: String,
        conversationId: Uuid? = null,
        limit: Int = 60,
    ): List<MessageSearchHit> {
        val trimmed = query.trim()
        if (trimmed.isEmpty() || limit <= 0) return emptyList()
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyList()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val useFts5 = pool.isFts5Available && trimmed.length >= 3
                val hits = ArrayList<MessageSearchHit>()
                if (conversationId != null) {
                    val convIdText = conversationId.toString().lowercase()
                    if (useFts5) {
                        pool.readerStatements.use(SQL_SEARCH_CONV_FTS5) { stmt ->
                            stmt.bindText(1, ConversationSearchText.toFts5PhraseQuery(trimmed))
                            stmt.bindText(2, convIdText)
                            stmt.bindInt(3, limit)
                            while (stmt.step()) {
                                hits += MessageSearchHit(
                                    conversationId = Uuid.parse(stmt.getText(0)),
                                    nodeId = Uuid.parse(stmt.getText(1)),
                                    seq = stmt.getLong(2),
                                    text = stmt.getText(3),
                                )
                            }
                        }
                    } else {
                        // Single-conversation <3-char LIKE directly scans messages(conversation_id, seq DESC)
                        // instead of full-scanning 220 conversations in message_fts.
                        pool.readerStatements.use(SQL_SEARCH_CONV_LIKE) { stmt ->
                            stmt.bindText(1, convIdText)
                            stmt.bindText(2, ConversationSearchText.toLikePattern(trimmed))
                            stmt.bindInt(3, limit)
                            while (stmt.step()) {
                                hits += MessageSearchHit(
                                    conversationId = Uuid.parse(stmt.getText(0)),
                                    nodeId = Uuid.parse(stmt.getText(1)),
                                    seq = stmt.getLong(2),
                                    text = stmt.getText(3),
                                )
                            }
                        }
                    }
                } else {
                    if (useFts5) {
                        pool.readerStatements.use(SQL_SEARCH_GLOBAL_FTS5) { stmt ->
                            stmt.bindText(1, ConversationSearchText.toFts5PhraseQuery(trimmed))
                            stmt.bindText(2, ConversationSqlSchema.KIND_MAIN)
                            stmt.bindInt(3, limit)
                            while (stmt.step()) {
                                hits += MessageSearchHit(
                                    conversationId = Uuid.parse(stmt.getText(0)),
                                    nodeId = Uuid.parse(stmt.getText(1)),
                                    seq = stmt.getLong(2),
                                    text = stmt.getText(3),
                                )
                            }
                        }
                    } else {
                        pool.readerStatements.use(SQL_SEARCH_GLOBAL_LIKE) { stmt ->
                            stmt.bindText(1, ConversationSqlSchema.KIND_MAIN)
                            stmt.bindText(2, ConversationSearchText.toLikePattern(trimmed))
                            stmt.bindInt(3, limit)
                            while (stmt.step()) {
                                hits += MessageSearchHit(
                                    conversationId = Uuid.parse(stmt.getText(0)),
                                    nodeId = Uuid.parse(stmt.getText(1)),
                                    seq = stmt.getLong(2),
                                    text = stmt.getText(3),
                                )
                            }
                        }
                    }
                }
                hits
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun fetchNodesByMessageId(
        id: Uuid,
        messageIds: List<String>,
    ): List<Pair<Long, MessageNode>> {
        if (messageIds.isEmpty()) return emptyList()
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            val conv = legacy.loadConversation(id) ?: return emptyList()
            val targetSet = messageIds.map { it.lowercase() }.toSet()
            return conv.messageNodes.mapIndexedNotNull { idx, node ->
                if (node.messages.any { it.id.toString().lowercase() in targetSet }) {
                    (idx.toLong() * ConversationSqlSchema.SEQ_STRIDE) to node
                } else null
            }
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val normalizedIds = messageIds.map { it.lowercase() }.distinct()
                val found = LinkedHashMap<String, Pair<Long, MessageNode>>()
                for (chunk in normalizedIds.chunked(400)) {
                    val placeholders = chunk.joinToString(",") { "?" }
                    pool.reader.prepare(
                        """
                        SELECT DISTINCT m.node_id, m.seq, m.node_json
                        FROM message_ids mi
                        JOIN messages m ON m.conversation_id = mi.conversation_id AND m.node_id = mi.node_id
                        WHERE mi.conversation_id = ? AND mi.message_id IN ($placeholders)
                        ORDER BY m.seq ASC
                        """.trimIndent(),
                    ).use { stmt ->
                        stmt.bindText(1, idText)
                        chunk.forEachIndexed { idx, msgId -> stmt.bindText(idx + 2, msgId) }
                        while (stmt.step()) {
                            val nodeId = stmt.getText(0)
                            if (nodeId !in found) {
                                val seq = stmt.getLong(1)
                                val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(2))
                                found[nodeId] = seq to hydrateNode(id, node)
                            }
                        }
                    }
                }
                found.values.sortedBy { it.first }
            }
        }
    }

    /** Batch-fetches nodes by canonical lowercase `node_id`, eliminating N+1 lookups. */
    @Throws(Throwable::class)
    suspend fun fetchNodesByNodeIds(
        id: Uuid,
        nodeIds: List<String>,
    ): Map<String, MessageNode> {
        if (nodeIds.isEmpty()) return emptyMap()
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            val conv = legacy.loadConversation(id) ?: return emptyMap()
            val targetSet = nodeIds.map { it.lowercase() }.toHashSet()
            val result = LinkedHashMap<String, MessageNode>()
            for (node in conv.messageNodes) {
                val key = node.id.toString().lowercase()
                if (key in targetSet) result[key] = node
            }
            return result
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val normalizedIds = nodeIds.map { it.lowercase() }.distinct()
                val result = LinkedHashMap<String, MessageNode>(normalizedIds.size)
                for (chunk in normalizedIds.chunked(400)) {
                    val placeholders = chunk.joinToString(",") { "?" }
                    pool.reader.prepare(
                        "SELECT node_id, node_json FROM messages WHERE conversation_id = ? AND node_id IN ($placeholders)",
                    ).use { stmt ->
                        stmt.bindText(1, idText)
                        chunk.forEachIndexed { idx, nodeId -> stmt.bindText(idx + 2, nodeId) }
                        while (stmt.step()) {
                            val nodeId = stmt.getText(0)
                            val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(1))
                            result[nodeId] = hydrateNode(id, node)
                        }
                    }
                }
                result
            }
        }
    }

    /** Lightweight existence check without decoding header_json or loading any message nodes. */
    @Throws(Throwable::class)
    suspend fun conversationExists(id: Uuid): Boolean {
        val pool = ensureReady()
        val idText = id.toString().lowercase()
        pool.fallbackLegacyStorage?.let {
            return baseDir.child("$idText.json").exists()
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                pool.readerStatements.use(SQL_CONVERSATION_EXISTS) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.step()
                }
            }
        }
    }

    /**
     * Pure index lookup mapping `message_id -> seq` for up to [limit] nodes starting at [fromSeq].
     * Zero JSON decoding.
     */
    @Throws(Throwable::class)
    suspend fun messageSeqsInRange(
        id: Uuid,
        fromSeq: Long,
        limit: Int,
    ): Map<String, Long> {
        if (limit <= 0) return emptyMap()
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyMap()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val result = LinkedHashMap<String, Long>(minOf(limit, 512))
                pool.readerStatements.use(SQL_MESSAGE_SEQS_IN_RANGE) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, fromSeq)
                    stmt.bindInt(3, limit)
                    stmt.bindText(4, idText)
                    while (stmt.step()) {
                        result[stmt.getText(0)] = stmt.getLong(1)
                    }
                }
                result
            }
        }
    }

    /**
     * Covering-index count and minimum seq for messages in `[fromSeq, toSeq]`.
     * Zero JSON decoding.
     */
    @Throws(Throwable::class)
    suspend fun countAndFirstSeqInRange(
        id: Uuid,
        fromSeq: Long,
        toSeq: Long,
    ): Pair<Long, Long?> {
        if (fromSeq > toSeq) return 0L to null
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return 0L to null
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                pool.readerStatements.use(SQL_COUNT_AND_FIRST_SEQ_IN_RANGE) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, fromSeq)
                    stmt.bindLong(3, toSeq)
                    if (stmt.step()) {
                        val count = stmt.getLong(0)
                        val firstSeq = if (stmt.isNull(1)) null else stmt.getLong(1)
                        count to firstSeq
                    } else {
                        0L to null
                    }
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun nodesInSeqRange(
        id: Uuid,
        fromSeq: Long,
        toSeq: Long,
        limit: Int,
    ): List<Pair<Long, MessageNode>> {
        if (limit <= 0 || fromSeq > toSeq) return emptyList()
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyList()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val result = ArrayList<Pair<Long, MessageNode>>()
                pool.readerStatements.use(SQL_NODES_IN_SEQ_RANGE) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, fromSeq)
                    stmt.bindLong(3, toSeq)
                    stmt.bindInt(4, limit)
                    while (stmt.step()) {
                        val seq = stmt.getLong(0)
                        val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(1))
                        result += seq to hydrateNode(id, node)
                    }
                }
                result
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun nodesAfterMessage(
        id: Uuid,
        messageId: String,
        limit: Int,
    ): List<Pair<Long, MessageNode>> {
        if (limit <= 0) return emptyList()
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            val conv = legacy.loadConversation(id) ?: return emptyList()
            val normalized = messageId.lowercase()
            val startIdx = conv.messageNodes.indexOfFirst { node ->
                node.messages.any { it.id.toString().lowercase() == normalized }
            }
            if (startIdx < 0) return emptyList()
            return conv.messageNodes.drop(startIdx + 1).take(limit).mapIndexed { offset, node ->
                ((startIdx + 1 + offset).toLong() * ConversationSqlSchema.SEQ_STRIDE) to node
            }
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val anchorSeq = pool.readerStatements.use(SQL_SELECT_ANCHOR_SEQ_BY_MESSAGE_ID) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindText(2, messageId.lowercase())
                    if (stmt.step()) stmt.getLong(0) else null
                } ?: return@withContext emptyList()

                val result = ArrayList<Pair<Long, MessageNode>>()
                pool.readerStatements.use(SQL_NODES_AFTER_SEQ) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, anchorSeq)
                    stmt.bindInt(3, limit)
                    while (stmt.step()) {
                        val seq = stmt.getLong(0)
                        val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(1))
                        result += seq to hydrateNode(id, node)
                    }
                }
                result
            }
        }
    }

    /**
     * Exact parity with `ConversationRecap.branchIdentifier(for:)` across ALL nodes of the conversation:
     * `"nodeId:selectedMessageId|..."` ordered by `seq ASC`, or `"main"` when no node has >1 variant.
     */
    @Throws(Throwable::class)
    suspend fun branchIdentifier(id: Uuid): String {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            val conv = legacy.loadConversation(id) ?: return "main"
            return branchIdentifierFromNodes(conv.messageNodes)
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val selections = ArrayList<String>()
                pool.readerStatements.use(SQL_BRANCH_IDENTIFIER) { stmt ->
                    stmt.bindText(1, idText)
                    while (stmt.step()) {
                        selections += "${stmt.getText(0)}:${stmt.getText(1)}"
                    }
                }
                if (selections.isEmpty()) "main" else selections.joinToString("|")
            }
        }
    }

    /**
     * Variant-snapshot-aware branch identifier: for any branched node whose variants overlap
     * [overrideMessageIds], picks the variant present in [overrideMessageIds]; for branched
     * nodes outside that snapshot (e.g. older than the loaded window), retains the persisted
     * `selected_message_id`. Matches `ConversationRecap.branchIdentifier(for:messages:)` while
     * staying window-independent.
     */
    @Throws(Throwable::class)
    suspend fun branchIdentifierForMessages(id: Uuid, overrideMessageIds: List<String>): String {
        val pool = ensureReady()
        val idSet = overrideMessageIds.map { it.lowercase() }.toSet()
        pool.fallbackLegacyStorage?.let { legacy ->
            val conv = legacy.loadConversation(id) ?: return "main"
            val selections = conv.messageNodes.mapNotNull { node ->
                if (node.messages.size <= 1) return@mapNotNull null
                val chosen = node.messages.firstOrNull { it.id.toString().lowercase() in idSet }
                    ?: node.messages.getOrNull(node.selectIndex)
                    ?: return@mapNotNull null
                "${node.id.toString().lowercase()}:${chosen.id.toString().lowercase()}"
            }
            return if (selections.isEmpty()) "main" else selections.joinToString("|")
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val overrideByNode = HashMap<String, String>()
                if (idSet.isNotEmpty()) {
                    for (chunk in idSet.toList().chunked(400)) {
                        val placeholders = chunk.joinToString(",") { "?" }
                        pool.reader.prepare(
                            """
                            SELECT node_id, message_id
                            FROM message_ids
                            WHERE conversation_id = ? AND message_id IN ($placeholders)
                            """.trimIndent(),
                        ).use { stmt ->
                            stmt.bindText(1, idText)
                            chunk.forEachIndexed { idx, msgId -> stmt.bindText(idx + 2, msgId) }
                            while (stmt.step()) {
                                val nodeId = stmt.getText(0)
                                if (nodeId !in overrideByNode) {
                                    overrideByNode[nodeId] = stmt.getText(1)
                                }
                            }
                        }
                    }
                }
                val selections = ArrayList<String>()
                pool.readerStatements.use(SQL_BRANCH_IDENTIFIER_ALL) { stmt ->
                    stmt.bindText(1, idText)
                    while (stmt.step()) {
                        val nodeId = stmt.getText(0)
                        val selected = overrideByNode[nodeId] ?: stmt.getText(1)
                        if (selected.isNotEmpty()) {
                            selections += "$nodeId:$selected"
                        }
                    }
                }
                if (selections.isEmpty()) "main" else selections.joinToString("|")
            }
        }
    }

    /**
     * Returns full canonical disk-form JSON (`amber-blob://` refs intact) for backup/export (§2.3).
     * Concatenates persisted `node_json` rows directly into `header_json` without decoding or re-encoding nodes.
     */
    @Throws(Throwable::class)
    suspend fun exportConversationDocument(id: Uuid): String? {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let {
            return baseDir.child("${id.toString().lowercase()}.json").readText()
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) {
                    val idText = id.toString().lowercase()
                    val headerJson = SqliteRowCodec.readHeaderJson(pool.reader, idText, pool.readerStatements)
                        ?: return@inReadTransaction null
                    val bracketRange = SqliteRowCodec.findTopLevelEmptyMessageNodesRange(headerJson)
                    if (bracketRange != null) {
                        val (openBracketIdx, closeBracketIdx) = bracketRange
                        val sb = StringBuilder(headerJson.length + 1024)
                        sb.append(headerJson, 0, openBracketIdx + 1)
                        var first = true
                        pool.readerStatements.use(SqliteRowCodec.SQL_SELECT_ALL_NODE_JSON) { stmt ->
                            stmt.bindText(1, idText)
                            while (stmt.step()) {
                                if (!first) sb.append(',')
                                first = false
                                sb.append(stmt.getText(0))
                            }
                        }
                        sb.append(headerJson, closeBracketIdx, headerJson.length)
                        sb.toString()
                    } else {
                        val disk = SqliteRowCodec.readFullConversationDiskForm(
                            pool.reader,
                            idText,
                            pool.readerStatements,
                        ) ?: return@inReadTransaction null
                        JsonInstant.encodeToString(disk)
                    }
                }
            }
        }
    }

    /** Returns all conversation IDs persisted in SQLite for backup export (§2.3). */
    @Throws(Throwable::class)
    suspend fun exportedConversationIds(): List<Uuid> {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { legacy ->
            return legacy.listSummaries().map { it.id }
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val ids = ArrayList<Uuid>()
                pool.readerStatements.use(SQL_EXPORTED_CONVERSATION_IDS) { stmt ->
                    while (stmt.step()) {
                        runCatching { Uuid.parse(stmt.getText(0)) }.getOrNull()?.let { ids += it }
                    }
                }
                ids
            }
        }
    }

    // ---- Execution lines (§2.3 / Phase 3) ----

    @Throws(Throwable::class)
    suspend fun createExecutionLine(
        id: Uuid,
        parentId: Uuid,
        title: String,
    ): Conversation {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writeUpdatingCaches {
            val idText = id.toString().lowercase()
            val result = withContext(Dispatchers.Default) {
                val parentIdText = parentId.toString().lowercase()
                val now = Clock.System.now()
                val conversation = Conversation(
                    id = id,
                    assistantId = DEFAULT_ASSISTANT_ID,
                    title = title,
                    messageNodes = emptyList(),
                    createAt = now,
                    updateAt = now,
                    newConversation = false,
                )
                inImmediateTransaction(pool.writer) {
                    val existing = SqliteRowCodec.readFullConversationDiskForm(
                        pool.writer,
                        idText,
                        pool.writerStatements,
                    )
                    if (existing != null) {
                        return@inImmediateTransaction existing
                    }
                    SqliteRowCodec.upsertConversationRow(
                        connection = pool.writer,
                        conversation = conversation,
                        headerJson = SqliteRowCodec.encodeHeader(conversation),
                        messageCount = 0,
                        hasImageGen = false,
                        kind = ConversationSqlSchema.KIND_EXECUTION_LINE,
                        parentConversationId = parentIdText,
                        nextSeq = 0L,
                        cache = pool.writerStatements,
                    )
                    conversation
                }
            }
            pool.invalidateMetadataMutation(idText)
            result
        }
    }

    @Throws(Throwable::class)
    suspend fun executionLineIds(parentId: Uuid): List<Uuid> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyList()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val result = ArrayList<Uuid>()
                pool.readerStatements.use(SQL_SELECT_EXECUTION_LINE_IDS_ORDERED) { stmt ->
                    stmt.bindText(1, parentId.toString().lowercase())
                    stmt.bindText(2, ConversationSqlSchema.KIND_EXECUTION_LINE)
                    while (stmt.step()) {
                        runCatching { Uuid.parse(stmt.getText(0)) }.getOrNull()?.let { result += it }
                    }
                }
                result
            }
        }
    }

    // ---- Episode CRUD & message timestamps (§2.3 / Phase 2) ----

    @Throws(Throwable::class)
    suspend fun episodes(id: Uuid): List<ConversationEpisodeRow> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyList()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationEpisodeRows.listEpisodes(pool.reader, id, pool.readerStatements)
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun insertEpisode(row: ConversationEpisodeRow) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.upsertEpisode(pool.writer, row, pool.writerStatements)
                }
            }
            // Hot-window boundary depends on lastEpisodeEndSeq.
            pool.invalidateEpisodeMutation(row.conversationId.toString().lowercase())
        }
    }

    @Throws(Throwable::class)
    suspend fun importEpisodeLedger(
        conversationId: Uuid,
        episodes: List<ConversationEpisodeRow>,
        timestamps: Map<String, Long>,
    ) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    for (episode in episodes) {
                        ConversationEpisodeRows.upsertEpisode(pool.writer, episode, pool.writerStatements)
                    }
                    ConversationEpisodeRows.recordMessageTimestamps(
                        pool.writer,
                        conversationId,
                        timestamps,
                        pool.writerStatements,
                    )
                }
            }
            pool.invalidateEpisodeMutation(conversationId.toString().lowercase())
        }
    }

    @Throws(Throwable::class)
    suspend fun updateEpisodeDigest(
        conversationId: Uuid,
        episodeId: String,
        title: String,
        summary: String,
        distillationStatus: String,
    ) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.updateEpisodeDigest(
                        pool.writer,
                        conversationId,
                        episodeId,
                        title,
                        summary,
                        distillationStatus,
                        pool.writerStatements,
                    )
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun deleteEpisodes(id: Uuid) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writeUpdatingCaches {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.deleteEpisodes(pool.writer, id, pool.writerStatements)
                }
            }
            pool.invalidateEpisodeMutation(id.toString().lowercase())
        }
    }

    @Throws(Throwable::class)
    suspend fun recordMessageTimestamp(
        conversationId: Uuid,
        messageId: String,
        timestampMillis: Long,
    ) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.recordMessageTimestamp(
                        pool.writer,
                        conversationId,
                        messageId,
                        timestampMillis,
                        pool.writerStatements,
                    )
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun recordMessageTimestamps(
        conversationId: Uuid,
        entries: Map<String, Long>,
    ) {
        if (entries.isEmpty()) return
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.recordMessageTimestamps(
                        pool.writer,
                        conversationId,
                        entries,
                        pool.writerStatements,
                    )
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun timestamps(id: Uuid, messageIds: List<String>): Map<String, Long> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyMap()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationEpisodeRows.readTimestamps(pool.reader, id, messageIds)
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun allTimestamps(id: Uuid): Map<String, Long> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyMap()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationEpisodeRows.readAllTimestamps(pool.reader, id, pool.readerStatements)
            }
        }
    }

    /** Reads message timestamps only for nodes with `seq >= fromSeq` (hot-window scoped). */
    @Throws(Throwable::class)
    suspend fun timestampsInSeqRange(id: Uuid, fromSeq: Long): Map<String, Long> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyMap()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationEpisodeRows.readTimestampsInSeqRange(pool.reader, id, fromSeq, pool.readerStatements)
            }
        }
    }

    // ---- Maintenance, orphan blob cleanup (§2.6) & compatibility ----

    /**
     * Reclaims `{id}.blobs/` directories only when ALL three conditions hold (§2.6):
     * 1) `id` is NOT in `conversations` table, AND
     * 2) `{id}.json` does NOT exist on disk, AND
     * 3) directory mtime is older than [minAgeSeconds] (default 30 min).
     * Scans under reader lock / background dispatcher, then revalidates under writer lock.
     */
    @Throws(Throwable::class)
    suspend fun cleanupOrphanBlobDirectories(
        minAgeSeconds: Long = ORPHAN_BLOB_DIRECTORY_MIN_AGE_SECONDS,
        nowEpochSeconds: Long = Clock.System.now().epochSeconds,
    ): Int = withContext(conversationMaintenanceDispatcher) {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return@withContext 0

        data class Candidate(val id: Uuid, val directory: ConversationFile, val version: ConversationFileVersion)

        val protectedIds = blobCodec.protectedConversationIds()
        val candidates = pool.readerMutex.withLock {
            val childNames = baseDir.listChildNames()
            if (childNames.isEmpty()) return@withLock emptyList<Candidate>()
            val existingJsonIds = HashSet<String>()
            val blobDirs = ArrayList<Pair<String, Uuid>>()
            for (name in childNames) {
                when {
                    name.endsWith(BLOB_DIRECTORY_SUFFIX) -> {
                        val idText = name.removeSuffix(BLOB_DIRECTORY_SUFFIX)
                        runCatching { Uuid.parse(idText) }.getOrNull()?.let { blobDirs += name to it }
                    }
                    name.endsWith(".json") -> {
                        existingJsonIds += name.removeSuffix(".json").lowercase()
                    }
                }
            }
            if (blobDirs.isEmpty()) return@withLock emptyList<Candidate>()

            val dbIds = HashSet<String>()
            pool.readerStatements.use(SQL_SELECT_ALL_CONVERSATION_IDS) { stmt ->
                while (stmt.step()) dbIds += stmt.getText(0).lowercase()
            }

            blobDirs.mapNotNull { (dirName, id) ->
                val idLower = id.toString().lowercase()
                if (idLower in dbIds || idLower in existingJsonIds || id in protectedIds) {
                    return@mapNotNull null
                }
                val dir = baseDir.child(dirName)
                val version = dir.fileVersion() ?: return@mapNotNull null
                if (nowEpochSeconds - version.modifiedSeconds < minAgeSeconds) return@mapNotNull null
                Candidate(id, dir, version)
            }
        }
        if (candidates.isEmpty()) return@withContext 0

        var deletedCount = 0
        pool.writerMutex.withLock {
            val freshProtected = blobCodec.protectedConversationIds()
            for (candidate in candidates) {
                val idLower = candidate.id.toString().lowercase()
                if (candidate.id in freshProtected) continue
                if (baseDir.child("$idLower.json").exists()) continue
                val existsInDb = pool.writerStatements.use(SQL_CONVERSATION_EXISTS) { stmt ->
                    stmt.bindText(1, idLower)
                    stmt.step()
                }
                if (existsInDb) continue
                if (candidate.directory.fileVersion() == candidate.version) {
                    if (runCatching { candidate.directory.deleteRecursively() }.getOrDefault(false)) {
                        deletedCount += 1
                    }
                }
            }
        }
        deletedCount
    }

    /** Replaces `JsonConversationStorage.reconcileIndex()` for background maintenance scheduling (§2.6). */
    @Throws(Throwable::class)
    suspend fun reconcileIndex(): Boolean {
        cleanupOrphanBlobDirectories()
        return false
    }

    /** No-op compatibility method for tests that previously flushed `summary-cache-v1.cache`. */
    @Throws(Throwable::class)
    suspend fun flushSummaryCache() {
        ensureReady()
    }

    @Throws(Throwable::class)
    suspend fun clearMemoryCache() {
        val pool = poolRef ?: return
        pool.writerMutex.withLock {
            pool.clearAllCaches()
        }
    }

    /** Diagnostics helper used in tests to confirm FTS5 compile option & virtual table status. */
    internal suspend fun inspectFts5Capabilities(): Pair<Boolean, Set<String>> {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                pool.isFts5Available to ConversationSqlSchema.readCompileOptions(pool.reader)
            }
        }
    }

    internal suspend fun inspectSchemaVersion(): String? {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationSqlSchema.getMeta(pool.reader, ConversationSqlSchema.META_SCHEMA_VERSION)
            }
        }
    }

    internal suspend fun inspectIndexNames(): Set<String> {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val names = HashSet<String>()
                pool.reader.prepare("SELECT name FROM sqlite_master WHERE type = 'index'").use { stmt ->
                    while (stmt.step()) {
                        names += stmt.getText(0)
                    }
                }
                names
            }
        }
    }

    internal suspend fun verifyFts5Integrity() {
        val pool = ensureReady()
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                if (pool.isFts5Available) {
                    pool.writer.execSQL("INSERT INTO message_fts(message_fts, rank) VALUES('integrity-check', 1)")
                }
            }
        }
    }

    internal suspend fun inspectCacheStats(conversationId: Uuid? = null): SqliteCacheStats {
        val pool = ensureReady()
        return pool.inspectCacheStats(conversationId?.toString()?.lowercase())
    }

    internal suspend fun readMigrationReport(): LegacyMigrationReport? {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val json = ConversationSqlSchema.getMeta(pool.reader, ConversationSqlSchema.META_MIGRATION_REPORT)
                    ?: return@withContext null
                runCatching { JsonInstant.decodeFromString<LegacyMigrationReport>(json) }.getOrNull()
            }
        }
    }

    internal suspend fun readMigrationState(): String? {
        val pool = ensureReady()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                ConversationSqlSchema.getMeta(pool.reader, ConversationSqlSchema.META_LEGACY_MIGRATION)
            }
        }
    }

    /** Closes the underlying pool for this DB path and evicts it from the process-wide registry (primarily for tests). */
    suspend fun close() {
        val path = dbFile.path
        val removed = poolRegistryMutex.withLock {
            poolsByPath.remove(path)
        }
        poolRef = null
        removed?.closeConnections()
    }

    // ---- Internal SQL helpers ----

    private fun hydrateConversation(disk: Conversation): Conversation =
        if (lazyBlobHydration) {
            blobCodec.hydrateLazy(disk).conversation
        } else {
            blobCodec.resolve(disk).conversation
        }

    private fun hydrateNode(conversationId: Uuid, diskNode: MessageNode): MessageNode =
        if (lazyBlobHydration) {
            blobCodec.hydrateLazyNode(conversationId, diskNode)
        } else {
            blobCodec.resolveNode(conversationId, diskNode).node
        }

    private fun readSummaries(
        connection: SQLiteConnection,
        statements: StatementCache,
        kindFilter: String,
    ): List<ConversationSummary> {
        val result = ArrayList<ConversationSummary>()
        connection.withCachedStatement(statements, SQL_LIST_SUMMARIES) { stmt ->
            stmt.bindText(1, kindFilter)
            while (stmt.step()) {
                val id = Uuid.parse(stmt.getText(0))
                val title = stmt.getText(1)
                val assistantId = Uuid.parse(stmt.getText(2))
                val createAt = Instant.fromEpochMilliseconds(stmt.getLong(3))
                val updateAt = Instant.fromEpochMilliseconds(stmt.getLong(4))
                val isPinned = stmt.getInt(5) != 0
                val messageCount = stmt.getInt(6)
                val memoryMode = runCatching {
                    ConversationMemoryMode.valueOf(stmt.getText(7))
                }.getOrDefault(ConversationMemoryMode.ENABLED)
                val hasImageGen = stmt.getInt(8) != 0
                result += ConversationSummary(
                    id = id,
                    title = title,
                    assistantId = assistantId,
                    createAt = createAt,
                    updateAt = updateAt,
                    isPinned = isPinned,
                    messageCount = messageCount,
                    memoryMode = memoryMode,
                    hasImageGenerationTool = hasImageGen,
                )
            }
        }
        return result
    }

    private data class ConversationMetaRow(
        val header: Conversation,
        val kind: String,
        val parentConversationId: String?,
        val nextSeq: Long,
    )

    private fun readConversationMetaRow(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
    ): ConversationMetaRow? =
        connection.withCachedStatement(statements, SQL_READ_CONVERSATION_META_ROW) { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) {
                val header = JsonInstant.decodeFromString<Conversation>(stmt.getText(0))
                ConversationMetaRow(
                    header = header,
                    kind = stmt.getText(1),
                    parentConversationId = if (stmt.isNull(2)) null else stmt.getText(2),
                    nextSeq = stmt.getLong(3),
                )
            } else null
        }

    private fun mergeMessageWriteWithExistingMetadata(
        incoming: Conversation,
        existing: Conversation,
    ): Conversation {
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
            memoryMode = existing.memoryMode,
        )
    }

    private fun updateHeaderColumns(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
        header: Conversation,
    ) {
        val headerJson = SqliteRowCodec.encodeHeader(header)
        connection.withCachedStatement(statements, SQL_UPDATE_HEADER_COLUMNS) { stmt ->
            stmt.bindText(1, headerJson)
            stmt.bindText(2, header.title)
            stmt.bindInt(3, if (header.isPinned) 1 else 0)
            stmt.bindText(4, header.memoryMode.name)
            stmt.bindText(5, idText)
            stmt.step()
        }
    }

    private fun countMessages(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
    ): Int =
        connection.withCachedStatement(statements, SQL_COUNT_MESSAGES) { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) stmt.getInt(0) else 0
        }

    private fun hasMessagesBefore(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
        seq: Long,
    ): Boolean =
        connection.withCachedStatement(statements, SQL_HAS_MESSAGES_BEFORE) { stmt ->
            stmt.bindText(1, idText)
            stmt.bindLong(2, seq)
            stmt.step()
        }

    private fun hasAnyImageGenerationTool(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
    ): Boolean =
        connection.withCachedStatement(statements, SQL_HAS_ANY_IMAGE_GEN) { stmt ->
            stmt.bindText(1, idText)
            stmt.step()
        }

    private fun anyNodeExistsBeforeSeq(
        connection: SQLiteConnection,
        idText: String,
        windowStartSeq: Long,
        nodeIds: List<String>,
    ): Boolean {
        for (chunk in nodeIds.chunked(400)) {
            val placeholders = chunk.joinToString(",") { "?" }
            val hit = connection.prepare(
                "SELECT 1 FROM messages WHERE conversation_id = ? AND seq < ? AND node_id IN ($placeholders) LIMIT 1",
            ).use { stmt ->
                stmt.bindText(1, idText)
                stmt.bindLong(2, windowStartSeq)
                chunk.forEachIndexed { idx, nodeId -> stmt.bindText(idx + 3, nodeId) }
                stmt.step()
            }
            if (hit) return true
        }
        return false
    }

    private fun updateMessageSeq(
        connection: SQLiteConnection,
        statements: StatementCache,
        conversationIdText: String,
        nodeId: String,
        newSeq: Long,
    ) {
        connection.withCachedStatement(statements, SQL_UPDATE_MESSAGE_SEQ) { stmt ->
            stmt.bindLong(1, newSeq)
            stmt.bindText(2, conversationIdText)
            stmt.bindText(3, nodeId)
            stmt.step()
        }
    }

    private fun collectBlobRefsForNode(
        connection: SQLiteConnection,
        statements: StatementCache,
        conversationIdText: String,
        nodeId: String,
        out: MutableSet<String>,
    ) {
        connection.withCachedStatement(statements, SQL_COLLECT_BLOB_REFS_FOR_NODE) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeId)
            while (stmt.step()) {
                out += stmt.getText(0)
            }
        }
    }

    private fun isBlobReferenced(
        connection: SQLiteConnection,
        statements: StatementCache,
        conversationIdText: String,
        blobName: String,
    ): Boolean = connection.withCachedStatement(statements, SQL_IS_BLOB_REFERENCED) { stmt ->
        stmt.bindText(1, conversationIdText)
        stmt.bindText(2, blobName)
        stmt.step()
    }

    private fun hasAnyBlobRefs(
        connection: SQLiteConnection,
        statements: StatementCache,
        conversationIdText: String,
    ): Boolean =
        connection.withCachedStatement(statements, SQL_HAS_ANY_BLOB_REFS) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }

    private fun branchIdentifierFromNodes(nodes: List<MessageNode>): String {
        val selections = nodes.mapNotNull { node ->
            if (node.messages.size <= 1) return@mapNotNull null
            val selected = node.messages.getOrNull(node.selectIndex) ?: return@mapNotNull null
            "${node.id.toString().lowercase()}:${selected.id.toString().lowercase()}"
        }
        return if (selections.isEmpty()) "main" else selections.joinToString("|")
    }

    // ---- Internal cold-start cache helpers ----

    private fun isColdStartCachedConversationLocked(idText: String): Boolean {
        if (!coldStartCacheIdLoaded) {
            cachedColdStartConversationId = ColdStartTailCache.peekConversationId(coldStartCacheFile)
            coldStartCacheIdLoaded = true
        }
        return cachedColdStartConversationId == idText
    }

    private fun invalidateColdStartCacheLocked() {
        ColdStartTailCache.delete(coldStartCacheFile)
        cachedColdStartConversationId = null
        coldStartCacheIdLoaded = true
    }

    private fun syncColdStartTailCacheFromDbLocked(
        pool: DbPool,
        idText: String,
        limit: Int = ColdStartTailCache.DEFAULT_TAIL_LIMIT,
    ) {
        val ok = runCatching {
            writeColdStartTailCacheFromDbLocked(pool, idText, limit)
        }.getOrDefault(false)
        if (!ok) {
            invalidateColdStartCacheLocked()
        }
    }

    private fun writeColdStartTailCacheFromDbLocked(
        pool: DbPool,
        idText: String,
        limit: Int,
    ): Boolean {
        val snapshot = inReadTransaction(pool.writer) {
            val row = readConversationMetaRow(pool.writer, pool.writerStatements, idText)
                ?: return@inReadTransaction null
            if (row.kind != ConversationSqlSchema.KIND_MAIN) {
                return@inReadTransaction null
            }
            val header = row.header
            val totalNodeCount = countMessages(pool.writer, pool.writerStatements, idText)
            val hasImageGen = hasAnyImageGenerationTool(pool.writer, pool.writerStatements, idText)
            val branchId = readBranchIdentifierOnConnection(pool.writer, pool.writerStatements, idText)

            val diskNodes = ArrayList<MessageNode>(minOf(totalNodeCount, limit))
            var actualStartSeq = Long.MIN_VALUE
            var lastNodeId: String? = null
            var lastNodeContentHash: String? = null

            if (totalNodeCount > 0) {
                pool.writerStatements.use(SQL_LOAD_COLD_START_TAIL_ROWS) { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindInt(2, limit)
                    while (stmt.step()) {
                        val nodeId = stmt.getText(0)
                        val seq = stmt.getLong(1)
                        val diskNode = JsonInstant.decodeFromString<MessageNode>(stmt.getText(2))
                        val contentHash = stmt.getText(3)
                        if (actualStartSeq == Long.MIN_VALUE) {
                            actualStartSeq = seq
                        }
                        lastNodeId = nodeId
                        lastNodeContentHash = contentHash
                        diskNodes += diskNode
                    }
                }
            }

            val hasOlder = if (diskNodes.isEmpty()) {
                false
            } else {
                hasMessagesBefore(pool.writer, pool.writerStatements, idText, actualStartSeq)
            }
            val tailConversation = header.copy(messageNodes = diskNodes, newConversation = false)
            val summary = ConversationSummary(
                id = header.id,
                title = header.title,
                assistantId = header.assistantId,
                createAt = header.createAt,
                updateAt = header.updateAt,
                isPinned = header.isPinned,
                messageCount = totalNodeCount,
                memoryMode = header.memoryMode,
                hasImageGenerationTool = hasImageGen,
            )
            ColdStartTailSnapshot(
                window = ConversationWindow(
                    conversation = tailConversation,
                    windowStartSeq = actualStartSeq,
                    hasOlder = hasOlder,
                    totalNodeCount = totalNodeCount,
                    isExecutionLine = false,
                ),
                summary = summary,
                branchIdentifier = branchId,
                dbNextSeq = row.nextSeq,
                lastNodeId = lastNodeId,
                lastNodeContentHash = lastNodeContentHash,
            )
        } ?: return false

        ColdStartTailCache.write(coldStartCacheFile, snapshot)
        cachedColdStartConversationId = idText
        coldStartCacheIdLoaded = true
        return true
    }

    private fun readBranchIdentifierOnConnection(
        connection: SQLiteConnection,
        statements: StatementCache,
        idText: String,
    ): String {
        val selections = ArrayList<String>()
        connection.withCachedStatement(statements, SQL_BRANCH_IDENTIFIER) { stmt ->
            stmt.bindText(1, idText)
            while (stmt.step()) {
                selections += "${stmt.getText(0)}:${stmt.getText(1)}"
            }
        }
        return if (selections.isEmpty()) "main" else selections.joinToString("|")
    }

    private fun readColdStartValidationStampOnConnection(
        connection: SQLiteConnection,
        statements: StatementCache,
        id: Uuid,
    ): ColdStartValidationStamp? {
        val idText = id.toString().lowercase()
        var title = ""
        var updateAtMillis = 0L
        var isPinned = false
        var memoryMode = ConversationMemoryMode.ENABLED
        var messageCount = 0
        var nextSeq = 0L
        var hasImageGen = false
        var found = false

        connection.withCachedStatement(statements, SQL_READ_COLD_START_VALIDATION_ROW) { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) {
                found = true
                title = stmt.getText(0)
                updateAtMillis = stmt.getLong(1)
                isPinned = stmt.getInt(2) != 0
                memoryMode = runCatching {
                    ConversationMemoryMode.valueOf(stmt.getText(3))
                }.getOrDefault(ConversationMemoryMode.ENABLED)
                messageCount = stmt.getInt(4)
                nextSeq = stmt.getLong(5)
                hasImageGen = stmt.getInt(6) != 0
            }
        }
        if (!found) return null

        var lastNodeId: String? = null
        var lastNodeContentHash: String? = null
        if (messageCount > 0) {
            connection.withCachedStatement(statements, SQL_READ_LAST_MESSAGE_STAMP) { stmt ->
                stmt.bindText(1, idText)
                if (stmt.step()) {
                    lastNodeId = stmt.getText(0)
                    lastNodeContentHash = stmt.getText(1)
                }
            }
        }
        return ColdStartValidationStamp(
            conversationId = id,
            title = title,
            updateAtMillis = updateAtMillis,
            isPinned = isPinned,
            memoryMode = memoryMode,
            messageCount = messageCount,
            nextSeq = nextSeq,
            hasImageGenerationTool = hasImageGen,
            lastNodeId = lastNodeId,
            lastNodeContentHash = lastNodeContentHash,
        )
    }

    // ---- Process-wide dual-connection pool registry (§2.1) ----

    private data class HotWindowCacheKey(
        val conversationIdText: String,
        val minTail: Int,
        val hardCap: Int,
        val lazyBlobHydration: Boolean,
    )

    private class DbPool(
        val path: String,
        val writer: SQLiteConnection,
        val reader: SQLiteConnection,
        val isFts5Available: Boolean,
    ) {
        val writerMutex = Mutex()
        val readerMutex = Mutex()
        val writerStatements = StatementCache(writer)
        val readerStatements = StatementCache(reader)

        @Volatile
        var migrationReady: Boolean = false
        @Volatile
        var fallbackLegacyStorage: JsonConversationStorage? = null

        private val cacheMutex = Mutex()
        private var writeEpoch: Long = 0L
        private var summariesCache: List<ConversationSummary>? = null
        private val hotWindowCache = LruMap<HotWindowCacheKey, ConversationWindow>(MAX_HOT_WINDOW_ENTRIES)
        private val writeCaches = LruMap<String, LruMap<String, CachedNodeWrite>>(MAX_CACHED_CONVERSATIONS)
        private val blobMemos = LruMap<String, BlobRefMemo>(MAX_CACHED_CONVERSATIONS)

        suspend fun <T> writeUpdatingCaches(write: suspend () -> T): T = writerMutex.withLock {
            try {
                write()
            } catch (cancelled: CancellationException) {
                // SQLite can already have committed when the dispatcher delivers cancellation.
                withContext(NonCancellable) { clearAllCaches() }
                throw cancelled
            }
        }

        suspend fun currentWriteEpoch(): Long = cacheMutex.withLock { writeEpoch }

        suspend fun getCachedSummaries(): List<ConversationSummary>? = cacheMutex.withLock { summariesCache }

        suspend fun putCachedSummariesIfEpochMatches(
            expectedEpoch: Long,
            summaries: List<ConversationSummary>,
        ) {
            cacheMutex.withLock {
                if (writeEpoch == expectedEpoch) {
                    summariesCache = summaries
                }
            }
        }

        suspend fun getCachedHotWindow(key: HotWindowCacheKey): ConversationWindow? =
            cacheMutex.withLock { hotWindowCache[key] }

        suspend fun recordHotWindowRead(
            expectedEpoch: Long,
            conversationIdText: String,
            cacheKey: HotWindowCacheKey,
            window: ConversationWindow?,
            warmEntries: List<Pair<String, CachedNodeWrite>>,
        ) {
            cacheMutex.withLock {
                if (writeEpoch != expectedEpoch) return
                if (warmEntries.isNotEmpty()) {
                    val convCache = writeCaches.getOrPut(conversationIdText) {
                        LruMap(MAX_WRITE_CACHE_NODES_PER_CONV)
                    }
                    for ((nodeId, entry) in warmEntries) {
                        convCache[nodeId] = entry
                    }
                }
                if (window != null) {
                    hotWindowCache[cacheKey] = window
                }
            }
        }

        suspend fun warmWriteCacheIfEpochMatches(
            expectedEpoch: Long,
            conversationIdText: String,
            warmEntries: List<Pair<String, CachedNodeWrite>>,
        ) {
            cacheMutex.withLock {
                if (writeEpoch != expectedEpoch) return
                val convCache = writeCaches.getOrPut(conversationIdText) {
                    LruMap(MAX_WRITE_CACHE_NODES_PER_CONV)
                }
                for ((nodeId, entry) in warmEntries) {
                    convCache[nodeId] = entry
                }
            }
        }

        suspend fun readWriteCacheAndMemo(
            conversationIdText: String,
        ): Pair<Map<String, CachedNodeWrite>, BlobRefMemo?> = cacheMutex.withLock {
            val cacheSnapshot = writeCaches[conversationIdText]?.snapshot() ?: emptyMap()
            val memo = blobMemos[conversationIdText]
            cacheSnapshot to memo
        }

        suspend fun commitSaveWindowCaches(
            conversationIdText: String,
            deletedNodeIds: List<String>,
            cacheDrops: Set<String>,
            pendingCacheUpdates: Map<String, CachedNodeWrite>,
            memo: BlobRefMemo,
        ) {
            cacheMutex.withLock {
                writeEpoch += 1
                summariesCache = null
                hotWindowCache.removeWhere { it.conversationIdText == conversationIdText }
                val convCache = writeCaches.getOrPut(conversationIdText) {
                    LruMap(MAX_WRITE_CACHE_NODES_PER_CONV)
                }
                for (delId in deletedNodeIds) convCache.remove(delId)
                for (dropId in cacheDrops) convCache.remove(dropId)
                for ((nodeId, entry) in pendingCacheUpdates) {
                    convCache[nodeId] = entry
                }
                blobMemos[conversationIdText] = memo
            }
        }

        suspend fun invalidateMetadataMutation(conversationIdText: String) {
            cacheMutex.withLock {
                writeEpoch += 1
                summariesCache = null
                hotWindowCache.removeWhere { it.conversationIdText == conversationIdText }
            }
        }

        suspend fun invalidateEpisodeMutation(conversationIdText: String) {
            cacheMutex.withLock {
                writeEpoch += 1
                hotWindowCache.removeWhere { it.conversationIdText == conversationIdText }
            }
        }

        suspend fun invalidateSummariesAndHotWindows() {
            cacheMutex.withLock {
                writeEpoch += 1
                summariesCache = null
                hotWindowCache.clear()
            }
        }

        suspend fun invalidateConversationsFully(conversationIdTexts: Collection<String>) {
            cacheMutex.withLock {
                writeEpoch += 1
                summariesCache = null
                val idSet = conversationIdTexts.toHashSet()
                hotWindowCache.removeWhere { it.conversationIdText in idSet }
                for (idText in conversationIdTexts) {
                    writeCaches.remove(idText)
                    blobMemos.remove(idText)
                }
            }
        }

        suspend fun clearAllCaches() {
            cacheMutex.withLock {
                writeEpoch += 1
                summariesCache = null
                hotWindowCache.clear()
                writeCaches.clear()
                blobMemos.clear()
            }
        }

        suspend fun inspectCacheStats(conversationIdText: String?): SqliteCacheStats {
            val writerStmts = writerMutex.withLock { writerStatements.size }
            val readerStmts = readerMutex.withLock { readerStatements.size }
            return cacheMutex.withLock {
                val nodeCount = if (conversationIdText != null) {
                    writeCaches.peek(conversationIdText)?.size ?: 0
                } else {
                    0
                }
                val memoEntries = if (conversationIdText != null) {
                    blobMemos.peek(conversationIdText)?.size ?: 0
                } else {
                    0
                }
                SqliteCacheStats(
                    writeCacheConversations = writeCaches.size,
                    writeCacheNodeCount = nodeCount,
                    blobMemoConversations = blobMemos.size,
                    blobMemoEntryCount = memoEntries,
                    hotWindowEntries = hotWindowCache.size,
                    hasSummariesCache = summariesCache != null,
                    writerStatementCount = writerStmts,
                    readerStatementCount = readerStmts,
                )
            }
        }

        suspend fun closeConnections() {
            writerMutex.withLock {
                readerMutex.withLock {
                    clearAllCaches()
                    withContext(Dispatchers.Default) {
                        readerStatements.closeAll()
                        writerStatements.closeAll()
                        runCatching { reader.close() }
                        runCatching { writer.close() }
                    }
                }
            }
        }
    }

    companion object {
        const val ORPHAN_BLOB_DIRECTORY_MIN_AGE_SECONDS = 30L * 60L

        internal const val MAX_CACHED_CONVERSATIONS = 3
        internal const val MAX_WRITE_CACHE_NODES_PER_CONV = 500
        internal const val MAX_HOT_WINDOW_ENTRIES = 2

        private const val SQL_LIST_SUMMARIES = """
            SELECT id, title, assistant_id, create_at, update_at, is_pinned,
                   message_count, memory_mode, has_image_generation_tool
            FROM conversations
            WHERE kind = ?
            ORDER BY is_pinned DESC, update_at DESC
        """

        private const val SQL_READ_CONVERSATION_META_ROW =
            "SELECT header_json, kind, parent_conversation_id, next_seq FROM conversations WHERE id = ?"

        private const val SQL_UPDATE_HEADER_COLUMNS = """
            UPDATE conversations
            SET header_json = ?, title = ?, is_pinned = ?, memory_mode = ?
            WHERE id = ?
        """

        private const val SQL_SET_CONV_HAS_IMAGE_GEN =
            "UPDATE conversations SET has_image_generation_tool = 1 WHERE id = ?"

        private const val SQL_SELECT_CHILD_EXECUTION_LINE_IDS =
            "SELECT id FROM conversations WHERE parent_conversation_id = ? AND kind = ?"

        private const val SQL_SELECT_EXECUTION_LINE_IDS_ORDERED =
            "SELECT id FROM conversations WHERE parent_conversation_id = ? AND kind = ? ORDER BY create_at ASC"

        private const val SQL_SELECT_ALL_CONVERSATION_IDS =
            "SELECT id FROM conversations"

        private const val SQL_CONVERSATION_EXISTS =
            "SELECT 1 FROM conversations WHERE id = ? LIMIT 1"

        private const val SQL_EXPORTED_CONVERSATION_IDS =
            "SELECT id FROM conversations ORDER BY is_pinned DESC, update_at DESC"

        private const val SQL_COUNT_MESSAGES =
            "SELECT COUNT(*) FROM messages WHERE conversation_id = ?"

        private const val SQL_HAS_MESSAGES_BEFORE =
            "SELECT 1 FROM messages WHERE conversation_id = ? AND seq < ? LIMIT 1"

        private const val SQL_HAS_ANY_IMAGE_GEN =
            "SELECT 1 FROM messages WHERE conversation_id = ? AND has_image_gen = 1 LIMIT 1"

        private const val SQL_SELECT_TAIL_SEQS =
            "SELECT seq FROM messages WHERE conversation_id = ? ORDER BY seq DESC LIMIT ?"

        private const val SQL_SELECT_MIN_SEQ_AFTER =
            "SELECT MIN(seq) FROM messages WHERE conversation_id = ? AND seq > ?"

        private const val SQL_LOAD_HOT_WINDOW_ROWS = """
            SELECT node_id, seq, node_json, content_hash FROM (
              SELECT node_id, seq, node_json, content_hash
              FROM messages
              WHERE conversation_id = ? AND seq >= ?
              ORDER BY seq DESC
              LIMIT ?
            ) ORDER BY seq ASC
        """

        private const val SQL_LOAD_COLD_START_TAIL_ROWS = """
            SELECT node_id, seq, node_json, content_hash FROM (
              SELECT node_id, seq, node_json, content_hash
              FROM messages
              WHERE conversation_id = ?
              ORDER BY seq DESC
              LIMIT ?
            ) ORDER BY seq ASC
        """

        private const val SQL_READ_COLD_START_VALIDATION_ROW = """
            SELECT title, update_at, is_pinned, memory_mode, message_count, next_seq, has_image_generation_tool
            FROM conversations
            WHERE id = ?
        """

        private const val SQL_READ_LAST_MESSAGE_STAMP = """
            SELECT node_id, content_hash
            FROM messages
            WHERE conversation_id = ?
            ORDER BY seq DESC
            LIMIT 1
        """

        private const val SQL_LOAD_OLDER_NODES = """
            SELECT node_id, seq, node_json, content_hash FROM (
              SELECT node_id, seq, node_json, content_hash
              FROM messages
              WHERE conversation_id = ? AND seq < ?
              ORDER BY seq DESC
              LIMIT ?
            ) ORDER BY seq ASC
        """

        private const val SQL_SELECT_EXISTING_WINDOW_ROWS =
            "SELECT node_id, seq, content_hash FROM messages WHERE conversation_id = ? AND seq >= ? ORDER BY seq ASC"

        private const val SQL_UPDATE_MESSAGE_SEQ =
            "UPDATE messages SET seq = ? WHERE conversation_id = ? AND node_id = ?"

        private const val SQL_COLLECT_BLOB_REFS_FOR_NODE =
            "SELECT blob_name FROM blob_refs WHERE conversation_id = ? AND node_id = ?"

        private const val SQL_IS_BLOB_REFERENCED =
            "SELECT 1 FROM blob_refs WHERE conversation_id = ? AND blob_name = ? LIMIT 1"

        private const val SQL_HAS_ANY_BLOB_REFS =
            "SELECT 1 FROM blob_refs WHERE conversation_id = ? LIMIT 1"

        private const val SQL_SEARCH_CONV_FTS5 = """
            SELECT m.conversation_id, m.node_id, m.seq, m.search_text
            FROM message_fts f
            CROSS JOIN messages m ON m.rowid = f.rowid
            WHERE f.search_text MATCH ? AND m.conversation_id = ?
            ORDER BY m.seq DESC
            LIMIT ?
        """

        private const val SQL_SEARCH_CONV_LIKE = """
            SELECT conversation_id, node_id, seq, search_text
            FROM messages
            WHERE conversation_id = ? AND search_text LIKE ? ESCAPE '\'
            ORDER BY seq DESC
            LIMIT ?
        """

        private const val SQL_SEARCH_GLOBAL_FTS5 = """
            SELECT m.conversation_id, m.node_id, m.seq, m.search_text
            FROM message_fts f
            CROSS JOIN messages m ON m.rowid = f.rowid
            CROSS JOIN conversations c ON c.id = m.conversation_id
            WHERE f.search_text MATCH ? AND c.kind = ?
            ORDER BY c.is_pinned DESC, c.update_at DESC, m.seq DESC
            LIMIT ?
        """

        private const val SQL_SEARCH_GLOBAL_LIKE = """
            SELECT m.conversation_id, m.node_id, m.seq, m.search_text
            FROM messages m
            JOIN conversations c ON c.id = m.conversation_id
            WHERE c.kind = ? AND m.search_text LIKE ? ESCAPE '\'
            ORDER BY c.is_pinned DESC, c.update_at DESC, m.seq DESC
            LIMIT ?
        """

        private const val SQL_MESSAGE_SEQS_IN_RANGE = """
            SELECT mi.message_id, m.seq
            FROM (
              SELECT node_id, seq
              FROM messages
              WHERE conversation_id = ? AND seq >= ?
              ORDER BY seq ASC
              LIMIT ?
            ) m
            CROSS JOIN message_ids mi ON mi.conversation_id = ? AND mi.node_id = m.node_id
        """

        private const val SQL_COUNT_AND_FIRST_SEQ_IN_RANGE =
            "SELECT COUNT(*), MIN(seq) FROM messages WHERE conversation_id = ? AND seq >= ? AND seq <= ?"

        private const val SQL_NODES_IN_SEQ_RANGE = """
            SELECT seq, node_json
            FROM messages
            WHERE conversation_id = ? AND seq >= ? AND seq <= ?
            ORDER BY seq ASC
            LIMIT ?
        """

        private const val SQL_SELECT_ANCHOR_SEQ_BY_MESSAGE_ID = """
            SELECT m.seq
            FROM message_ids mi
            JOIN messages m ON m.conversation_id = mi.conversation_id AND m.node_id = mi.node_id
            WHERE mi.conversation_id = ? AND mi.message_id = ?
            LIMIT 1
        """

        private const val SQL_NODES_AFTER_SEQ = """
            SELECT seq, node_json
            FROM messages
            WHERE conversation_id = ? AND seq > ?
            ORDER BY seq ASC
            LIMIT ?
        """

        private const val SQL_BRANCH_IDENTIFIER = """
            SELECT node_id, selected_message_id
            FROM messages
            WHERE conversation_id = ? AND variant_count > 1 AND selected_message_id != ''
            ORDER BY seq ASC
        """

        private const val SQL_BRANCH_IDENTIFIER_ALL = """
            SELECT node_id, selected_message_id
            FROM messages
            WHERE conversation_id = ? AND variant_count > 1
            ORDER BY seq ASC
        """

        private val poolRegistryMutex = Mutex()
        private val poolsByPath = HashMap<String, DbPool>()

        private suspend fun getOrCreatePool(dbPath: String): DbPool = poolRegistryMutex.withLock {
            poolsByPath[dbPath]?.let { return@withLock it }
            val created = withContext(Dispatchers.Default) {
                val driver = BundledSQLiteDriver()
                val writer = driver.open(dbPath)
                try {
                    ConversationSqlSchema.configureConnection(writer, setWalMode = true)
                    val isFts5 = ConversationSqlSchema.initializeSchema(writer)
                    val reader = driver.open(dbPath)
                    try {
                        ConversationSqlSchema.configureConnection(reader, setWalMode = false)
                        DbPool(
                            path = dbPath,
                            writer = writer,
                            reader = reader,
                            isFts5Available = isFts5,
                        )
                    } catch (readerError: Throwable) {
                        runCatching { reader.close() }
                        throw readerError
                    }
                } catch (writerError: Throwable) {
                    runCatching { writer.close() }
                    throw writerError
                }
            }
            poolsByPath[dbPath] = created
            created
        }
    }
}

/** Shared SQL row encoding/decoding helpers used by both [SqliteConversationStorage] and [LegacyJsonMigration]. */
internal object SqliteRowCodec {
    private const val IMAGE_GENERATION_TOOL_NAME = "generate_image"

    const val SQL_SELECT_HEADER_JSON =
        "SELECT header_json FROM conversations WHERE id = ?"

    const val SQL_SELECT_ALL_NODE_JSON =
        "SELECT node_json FROM messages WHERE conversation_id = ? ORDER BY seq ASC"

    private const val SQL_UPSERT_CONVERSATION = """
        INSERT INTO conversations (
          id, header_json, title, assistant_id, create_at, update_at,
          is_pinned, memory_mode, message_count, has_image_generation_tool,
          kind, parent_conversation_id, next_seq
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          header_json = excluded.header_json,
          title = excluded.title,
          assistant_id = excluded.assistant_id,
          create_at = excluded.create_at,
          update_at = excluded.update_at,
          is_pinned = excluded.is_pinned,
          memory_mode = excluded.memory_mode,
          message_count = excluded.message_count,
          has_image_generation_tool = excluded.has_image_generation_tool,
          kind = excluded.kind,
          parent_conversation_id = excluded.parent_conversation_id,
          next_seq = excluded.next_seq
    """

    private const val SQL_SELECT_MESSAGE_ROWID_AND_TEXT =
        "SELECT rowid, search_text FROM messages WHERE conversation_id = ? AND node_id = ?"

    private const val SQL_SELECT_CONV_ROWIDS_AND_TEXT =
        "SELECT rowid, search_text FROM messages WHERE conversation_id = ?"

    private const val SQL_UPSERT_MESSAGE_RETURNING_ROWID = """
        INSERT INTO messages (
          conversation_id, node_id, seq, node_json, content_hash,
          role, selected_message_id, variant_count, created_at, has_image_gen, search_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(conversation_id, node_id) DO UPDATE SET
          seq = excluded.seq,
          node_json = excluded.node_json,
          content_hash = excluded.content_hash,
          role = excluded.role,
          selected_message_id = excluded.selected_message_id,
          variant_count = excluded.variant_count,
          created_at = excluded.created_at,
          has_image_gen = excluded.has_image_gen,
          search_text = excluded.search_text
        RETURNING rowid
    """

    private const val SQL_UPSERT_MESSAGE = """
        INSERT INTO messages (
          conversation_id, node_id, seq, node_json, content_hash,
          role, selected_message_id, variant_count, created_at, has_image_gen, search_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(conversation_id, node_id) DO UPDATE SET
          seq = excluded.seq,
          node_json = excluded.node_json,
          content_hash = excluded.content_hash,
          role = excluded.role,
          selected_message_id = excluded.selected_message_id,
          variant_count = excluded.variant_count,
          created_at = excluded.created_at,
          has_image_gen = excluded.has_image_gen,
          search_text = excluded.search_text
    """

    private const val SQL_INSERT_MIGRATED_MESSAGE = """
        INSERT INTO messages (
          conversation_id, node_id, seq, node_json, content_hash,
          role, selected_message_id, variant_count, created_at, has_image_gen, search_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

    private const val SQL_FTS5_INSERT =
        "INSERT INTO message_fts(rowid, search_text) VALUES (?, ?)"

    private const val SQL_FTS5_DELETE =
        "INSERT INTO message_fts(message_fts, rowid, search_text) VALUES('delete', ?, ?)"

    private const val SQL_DELETE_MESSAGE_IDS_FOR_NODE =
        "DELETE FROM message_ids WHERE conversation_id = ? AND node_id = ?"

    private const val SQL_UPSERT_MESSAGE_ID = """
        INSERT INTO message_ids (conversation_id, message_id, node_id)
        VALUES (?, ?, ?)
        ON CONFLICT(conversation_id, message_id) DO UPDATE SET node_id = excluded.node_id
    """

    private const val SQL_DELETE_BLOB_REFS_FOR_NODE =
        "DELETE FROM blob_refs WHERE conversation_id = ? AND node_id = ?"

    private const val SQL_INSERT_BLOB_REF =
        "INSERT OR IGNORE INTO blob_refs (conversation_id, node_id, blob_name) VALUES (?, ?, ?)"

    private const val SQL_DELETE_MESSAGE_ROW =
        "DELETE FROM messages WHERE conversation_id = ? AND node_id = ?"

    private const val SQL_DELETE_CONV_MESSAGE_IDS =
        "DELETE FROM message_ids WHERE conversation_id = ?"

    private const val SQL_DELETE_CONV_BLOB_REFS =
        "DELETE FROM blob_refs WHERE conversation_id = ?"

    private const val SQL_DELETE_CONV_TIMESTAMPS =
        "DELETE FROM message_timestamps WHERE conversation_id = ?"

    private const val SQL_DELETE_CONV_EPISODES =
        "DELETE FROM episodes WHERE conversation_id = ?"

    private const val SQL_DELETE_CONV_MESSAGES =
        "DELETE FROM messages WHERE conversation_id = ?"

    private const val SQL_DELETE_CONVERSATION =
        "DELETE FROM conversations WHERE id = ?"

    fun encodeHeader(conversation: Conversation): String =
        JsonInstant.encodeToString(
            conversation.copy(
                messageNodes = emptyList(),
                newConversation = false,
            ),
        )

    fun readHeaderJson(
        connection: SQLiteConnection,
        idText: String,
        cache: StatementCache? = null,
    ): String? =
        connection.withCachedStatement(cache, SQL_SELECT_HEADER_JSON) { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) stmt.getText(0) else null
        }

    fun readHeader(
        connection: SQLiteConnection,
        idText: String,
        cache: StatementCache? = null,
    ): Conversation? =
        readHeaderJson(connection, idText, cache)?.let { JsonInstant.decodeFromString<Conversation>(it) }

    fun readFullConversationDiskForm(
        connection: SQLiteConnection,
        idText: String,
        cache: StatementCache? = null,
    ): Conversation? {
        val header = readHeader(connection, idText, cache) ?: return null
        val nodes = ArrayList<MessageNode>()
        connection.withCachedStatement(cache, SQL_SELECT_ALL_NODE_JSON) { stmt ->
            stmt.bindText(1, idText)
            while (stmt.step()) {
                nodes += JsonInstant.decodeFromString<MessageNode>(stmt.getText(0))
            }
        }
        return header.copy(messageNodes = nodes, newConversation = false)
    }

    /**
     * Finds the `[` and `]` indices of the top-level `"messageNodes":[]` property in [headerJson].
     * String- and nesting-aware so a title/suggestion containing `"messageNodes":[]` can never match.
     */
    fun findTopLevelEmptyMessageNodesRange(headerJson: String): Pair<Int, Int>? {
        val n = headerJson.length
        var i = 0
        var depth = 0
        while (i < n) {
            when (headerJson[i]) {
                '{' -> {
                    depth += 1
                    i += 1
                }
                '}' -> {
                    depth -= 1
                    i += 1
                }
                '[' -> {
                    depth += 1
                    i += 1
                }
                ']' -> {
                    depth -= 1
                    i += 1
                }
                '"' -> {
                    val strStart = i
                    i += 1
                    while (i < n) {
                        val c = headerJson[i]
                        if (c == '\\') {
                            i += 2
                        } else if (c == '"') {
                            break
                        } else {
                            i += 1
                        }
                    }
                    if (i >= n) return null
                    val strEnd = i
                    i += 1
                    if (depth == 1
                        && strEnd - strStart - 1 == 12
                        && headerJson.regionMatches(strStart + 1, "messageNodes", 0, 12)
                    ) {
                        var j = i
                        while (j < n && headerJson[j].isWhitespace()) j += 1
                        if (j < n && headerJson[j] == ':') {
                            j += 1
                            while (j < n && headerJson[j].isWhitespace()) j += 1
                            if (j + 1 < n && headerJson[j] == '[' && headerJson[j + 1] == ']') {
                                return j to (j + 1)
                            }
                        }
                    }
                }
                else -> i += 1
            }
        }
        return null
    }

    fun hasImageGenerationTool(node: MessageNode): Boolean {
        val selected = node.messages.getOrNull(node.selectIndex) ?: return false
        return selected.role == MessageRole.ASSISTANT && selected.parts.any { part ->
            part is UIMessagePart.Tool && part.toolName == IMAGE_GENERATION_TOOL_NAME
        }
    }

    fun upsertConversationRow(
        connection: SQLiteConnection,
        conversation: Conversation,
        headerJson: String,
        messageCount: Int,
        hasImageGen: Boolean,
        kind: String,
        parentConversationId: String?,
        nextSeq: Long,
        cache: StatementCache? = null,
    ) {
        // NEVER use INSERT OR REPLACE on `conversations`: it fires ON DELETE CASCADE on messages/episodes!
        connection.withCachedStatement(cache, SQL_UPSERT_CONVERSATION) { stmt ->
            stmt.bindText(1, conversation.id.toString().lowercase())
            stmt.bindText(2, headerJson)
            stmt.bindText(3, conversation.title)
            stmt.bindText(4, conversation.assistantId.toString().lowercase())
            stmt.bindLong(5, conversation.createAt.toEpochMilliseconds())
            stmt.bindLong(6, conversation.updateAt.toEpochMilliseconds())
            stmt.bindInt(7, if (conversation.isPinned) 1 else 0)
            stmt.bindText(8, conversation.memoryMode.name)
            stmt.bindInt(9, messageCount)
            stmt.bindInt(10, if (hasImageGen) 1 else 0)
            stmt.bindText(11, kind)
            stmt.bindOptionalText(12, parentConversationId)
            stmt.bindLong(13, nextSeq)
            stmt.step()
        }
    }

    /**
     * Upserts a message row and keeps External Content FTS5 (`message_fts`) in sync in O(log N)
     * by `messages.rowid`.
     */
    fun upsertMessageRowWithFts(
        connection: SQLiteConnection,
        conversationIdText: String,
        node: MessageNode,
        seq: Long,
        nodeJson: String,
        contentHash: String,
        hasImageGen: Boolean,
        searchText: String,
        isFts5Available: Boolean,
        rowMayAlreadyExist: Boolean,
        cache: StatementCache? = null,
    ) {
        val nodeIdText = node.id.toString().lowercase()
        val selected = node.messages.getOrNull(node.selectIndex)
        val role = (selected?.role ?: node.role).name
        val selectedMessageId = selected?.id?.toString()?.lowercase() ?: ""
        val createdAtMs = selected?.createdAt?.toInstant(TimeZone.UTC)?.toEpochMilliseconds() ?: 0L

        if (!isFts5Available) {
            connection.withCachedStatement(cache, SQL_UPSERT_MESSAGE) { stmt ->
                stmt.bindText(1, conversationIdText)
                stmt.bindText(2, nodeIdText)
                stmt.bindLong(3, seq)
                stmt.bindText(4, nodeJson)
                stmt.bindText(5, contentHash)
                stmt.bindText(6, role)
                stmt.bindText(7, selectedMessageId)
                stmt.bindInt(8, node.messages.size)
                stmt.bindLong(9, createdAtMs)
                stmt.bindInt(10, if (hasImageGen) 1 else 0)
                stmt.bindText(11, searchText)
                stmt.step()
            }
            return
        }

        var oldRowid: Long? = null
        var oldSearchText: String? = null
        if (rowMayAlreadyExist) {
            connection.withCachedStatement(cache, SQL_SELECT_MESSAGE_ROWID_AND_TEXT) { stmt ->
                stmt.bindText(1, conversationIdText)
                stmt.bindText(2, nodeIdText)
                if (stmt.step()) {
                    oldRowid = stmt.getLong(0)
                    oldSearchText = stmt.getText(1)
                }
            }
            val existingRowid = oldRowid
            val existingSearchText = oldSearchText
            if (existingRowid != null && existingSearchText != searchText) {
                connection.withCachedStatement(cache, SQL_FTS5_DELETE) { stmt ->
                    stmt.bindLong(1, existingRowid)
                    stmt.bindText(2, existingSearchText ?: "")
                    stmt.step()
                }
            }
        }

        val newRowid = connection.withCachedStatement(cache, SQL_UPSERT_MESSAGE_RETURNING_ROWID) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.bindLong(3, seq)
            stmt.bindText(4, nodeJson)
            stmt.bindText(5, contentHash)
            stmt.bindText(6, role)
            stmt.bindText(7, selectedMessageId)
            stmt.bindInt(8, node.messages.size)
            stmt.bindLong(9, createdAtMs)
            stmt.bindInt(10, if (hasImageGen) 1 else 0)
            stmt.bindText(11, searchText)
            if (stmt.step()) stmt.getLong(0) else -1L
        }

        if (newRowid >= 0L && (oldRowid == null || oldRowid != newRowid || oldSearchText != searchText)) {
            connection.withCachedStatement(cache, SQL_FTS5_INSERT) { stmt ->
                stmt.bindLong(1, newRowid)
                stmt.bindText(2, searchText)
                stmt.step()
            }
        }
    }

    /**
     * Direct bulk-insert helper for [LegacyJsonMigration] (skips FTS5 per-row writes; caller runs a
     * single `INSERT INTO message_fts(message_fts) VALUES('rebuild')` at migration completion).
     */
    fun insertMigratedMessageRow(
        connection: SQLiteConnection,
        conversationIdText: String,
        node: MessageNode,
        seq: Long,
        nodeJson: String,
        contentHash: String,
        hasImageGen: Boolean,
        searchText: String,
        cache: StatementCache? = null,
    ) {
        val selected = node.messages.getOrNull(node.selectIndex)
        val role = (selected?.role ?: node.role).name
        val selectedMessageId = selected?.id?.toString()?.lowercase() ?: ""
        val createdAtMs = selected?.createdAt?.toInstant(TimeZone.UTC)?.toEpochMilliseconds() ?: 0L

        connection.withCachedStatement(cache, SQL_INSERT_MIGRATED_MESSAGE) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, node.id.toString().lowercase())
            stmt.bindLong(3, seq)
            stmt.bindText(4, nodeJson)
            stmt.bindText(5, contentHash)
            stmt.bindText(6, role)
            stmt.bindText(7, selectedMessageId)
            stmt.bindInt(8, node.messages.size)
            stmt.bindLong(9, createdAtMs)
            stmt.bindInt(10, if (hasImageGen) 1 else 0)
            stmt.bindText(11, searchText)
            stmt.step()
        }
    }

    fun replaceMessageAuxiliaryRows(
        connection: SQLiteConnection,
        conversationIdText: String,
        node: MessageNode,
        blobNames: Set<String>,
        deleteExisting: Boolean = true,
        cache: StatementCache? = null,
    ) {
        val nodeIdText = node.id.toString().lowercase()

        if (deleteExisting) {
            connection.withCachedStatement(cache, SQL_DELETE_MESSAGE_IDS_FOR_NODE) { stmt ->
                stmt.bindText(1, conversationIdText)
                stmt.bindText(2, nodeIdText)
                stmt.step()
            }
        }
        if (node.messages.isNotEmpty()) {
            connection.withCachedStatement(cache, SQL_UPSERT_MESSAGE_ID) { stmt ->
                for (msg in node.messages) {
                    stmt.reset()
                    stmt.clearBindings()
                    stmt.bindText(1, conversationIdText)
                    stmt.bindText(2, msg.id.toString().lowercase())
                    stmt.bindText(3, nodeIdText)
                    stmt.step()
                }
            }
        }

        if (deleteExisting) {
            connection.withCachedStatement(cache, SQL_DELETE_BLOB_REFS_FOR_NODE) { stmt ->
                stmt.bindText(1, conversationIdText)
                stmt.bindText(2, nodeIdText)
                stmt.step()
            }
        }
        if (blobNames.isNotEmpty()) {
            connection.withCachedStatement(cache, SQL_INSERT_BLOB_REF) { stmt ->
                for (blobName in blobNames) {
                    stmt.reset()
                    stmt.clearBindings()
                    stmt.bindText(1, conversationIdText)
                    stmt.bindText(2, nodeIdText)
                    stmt.bindText(3, blobName)
                    stmt.step()
                }
            }
        }
    }

    fun deleteMessageRow(
        connection: SQLiteConnection,
        conversationIdText: String,
        nodeIdText: String,
        isFts5Available: Boolean,
        cache: StatementCache? = null,
    ) {
        if (isFts5Available) {
            var oldRowid: Long? = null
            var oldSearchText: String? = null
            connection.withCachedStatement(cache, SQL_SELECT_MESSAGE_ROWID_AND_TEXT) { stmt ->
                stmt.bindText(1, conversationIdText)
                stmt.bindText(2, nodeIdText)
                if (stmt.step()) {
                    oldRowid = stmt.getLong(0)
                    oldSearchText = stmt.getText(1)
                }
            }
            val existingRowid = oldRowid
            if (existingRowid != null) {
                connection.withCachedStatement(cache, SQL_FTS5_DELETE) { stmt ->
                    stmt.bindLong(1, existingRowid)
                    stmt.bindText(2, oldSearchText ?: "")
                    stmt.step()
                }
            }
        }
        connection.withCachedStatement(cache, SQL_DELETE_MESSAGE_IDS_FOR_NODE) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_BLOB_REFS_FOR_NODE) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_MESSAGE_ROW) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
    }

    fun deleteConversationRows(
        connection: SQLiteConnection,
        conversationIdText: String,
        isFts5Available: Boolean,
        cache: StatementCache? = null,
    ) {
        if (isFts5Available) {
            val ftsRows = ArrayList<Pair<Long, String>>()
            connection.withCachedStatement(cache, SQL_SELECT_CONV_ROWIDS_AND_TEXT) { stmt ->
                stmt.bindText(1, conversationIdText)
                while (stmt.step()) {
                    ftsRows += stmt.getLong(0) to stmt.getText(1)
                }
            }
            if (ftsRows.isNotEmpty()) {
                connection.withCachedStatement(cache, SQL_FTS5_DELETE) { stmt ->
                    for ((rowid, searchText) in ftsRows) {
                        stmt.reset()
                        stmt.clearBindings()
                        stmt.bindLong(1, rowid)
                        stmt.bindText(2, searchText)
                        stmt.step()
                    }
                }
            }
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONV_MESSAGE_IDS) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONV_BLOB_REFS) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONV_TIMESTAMPS) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONV_EPISODES) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONV_MESSAGES) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.withCachedStatement(cache, SQL_DELETE_CONVERSATION) { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
    }
}

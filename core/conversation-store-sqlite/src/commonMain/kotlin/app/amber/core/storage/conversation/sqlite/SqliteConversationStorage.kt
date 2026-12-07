package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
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
import kotlinx.coroutines.Dispatchers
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

/**
 * SQLite WAL implementation of [ConversationStorageInterface] (§2.1–§2.6).
 *
 * - File: `{baseDir}/amber-conversations.db` (+ `-wal` / `-shm`)
 * - One process-wide dual-connection pool per DB path (serialized writer + serialized reader)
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
    private val blobCodec = ConversationBlobCodec(baseDir)

    /** True when legacy JSON migration hit `verify_failed` and this session fell back to read-only JSON. */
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
                        .filter { it.status == LegacyJsonMigration.STATUS_VERIFY_FAILED }
                        .joinToString("; ") { "${it.fileName}: ${it.detail}" }
                        .ifEmpty { "校验未通过（${outcome.report.verifyFailedFiles} 个文件），已降级为只读兼容模式" }
                    failedSummary
                }
            }
            if (fallbackDetail != null) {
                onMigrationFallback?.invoke(fallbackDetail)
            }
        }
        return pool
    }

    private fun requireWritable(pool: DbPool) {
        if (pool.fallbackLegacyStorage != null) {
            throw ConversationStorageException(
                "Legacy JSON migration verification failed; storage is in read-only fallback mode until next launch.",
            )
        }
    }

    // ---- ConversationStorageInterface ----

    @Throws(Throwable::class)
    override suspend fun listSummaries(): List<ConversationSummary> {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { return it.listSummaries() }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                readSummaries(pool.reader, kindFilter = ConversationSqlSchema.KIND_MAIN)
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun loadConversation(id: Uuid): Conversation? {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let { return it.loadConversation(id) }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val disk = inReadTransaction(pool.reader) {
                    SqliteRowCodec.readFullConversationDiskForm(pool.reader, id.toString().lowercase())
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
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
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
                if (lastById.isEmpty()) return@withContext

                // Externalize all blobs durably before mutating the database.
                // Imports never prune blobs so a rolled-back transaction leaves existing blobs intact.
                val preparedById = lastById.mapValues { (_, conversation) ->
                    blobCodec.externalize(conversation, previousMemo = null)
                }

                inImmediateTransaction(pool.writer) {
                    for ((id, prepared) in preparedById) {
                        val convIdText = id.toString().lowercase()
                        val diskConv = prepared.forDisk.copy(newConversation = false)
                        SqliteRowCodec.deleteConversationRows(pool.writer, convIdText)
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
                        )
                        diskConv.messageNodes.forEachIndexed { nodeIndex, node ->
                            val seq = nodeIndex.toLong() * ConversationSqlSchema.SEQ_STRIDE
                            val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), node)
                            val contentHash = sha256Hex(nodeJson.encodeToByteArray())
                            val blobNames = extractNodeBlobNames(node, id)
                            val searchText = ConversationSearchText.extract(node)
                            val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(node)
                            if (nodeHasImageGen) hasImageGen = true
                            SqliteRowCodec.upsertMessageRow(
                                connection = pool.writer,
                                conversationIdText = convIdText,
                                node = node,
                                seq = seq,
                                nodeJson = nodeJson,
                                contentHash = contentHash,
                                hasImageGen = nodeHasImageGen,
                            )
                            SqliteRowCodec.replaceMessageAuxiliaryRows(
                                connection = pool.writer,
                                conversationIdText = convIdText,
                                node = node,
                                blobNames = blobNames,
                                searchText = searchText,
                            )
                        }
                        if (hasImageGen) {
                            pool.writer.prepare(
                                "UPDATE conversations SET has_image_generation_tool = 1 WHERE id = ?",
                            ).use { stmt ->
                                stmt.bindText(1, convIdText)
                                stmt.step()
                            }
                        }
                    }
                }

                for (id in preparedById.keys) {
                    pool.invalidateCache(id.toString().lowercase())
                }
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun deleteConversation(id: Uuid) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val childLineIds = mutableListOf<Uuid>()
                inImmediateTransaction(pool.writer) {
                    // Cascade delete any execution lines owned by this conversation (§2.3 / §2.7).
                    pool.writer.prepare(
                        "SELECT id FROM conversations WHERE parent_conversation_id = ? AND kind = ?",
                    ).use { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindText(2, ConversationSqlSchema.KIND_EXECUTION_LINE)
                        while (stmt.step()) {
                            runCatching { Uuid.parse(stmt.getText(0)) }.getOrNull()?.let { childLineIds += it }
                        }
                    }
                    for (childId in childLineIds) {
                        SqliteRowCodec.deleteConversationRows(pool.writer, childId.toString().lowercase())
                    }
                    SqliteRowCodec.deleteConversationRows(pool.writer, idText)
                }
                pool.invalidateCache(idText)
                for (childId in childLineIds) {
                    pool.invalidateCache(childId.toString().lowercase())
                    runCatching { blobCodec.deleteAll(childId) }
                }
                // The frozen JSON still owns its attachments for read-only recovery.
                if (!baseDir.child("$idText.json").exists()) {
                    runCatching { blobCodec.deleteAll(id) }
                }
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun updateMetadata(id: Uuid, title: String?, isPinned: Boolean?) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText) ?: return@inImmediateTransaction
                    val updated = header.copy(
                        title = title ?: header.title,
                        isPinned = isPinned ?: header.isPinned,
                    )
                    updateHeaderColumns(pool.writer, idText, updated)
                }
                pool.invalidateCache(idText)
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
        return pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val updated = inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText) ?: return@inImmediateTransaction false
                    if (header.title != expectedTitle) return@inImmediateTransaction false
                    updateHeaderColumns(pool.writer, idText, header.copy(title = title))
                    true
                }
                if (updated) pool.invalidateCache(idText)
                updated
            }
        }
    }

    @Throws(Throwable::class)
    override suspend fun updateMemoryMode(id: Uuid, memoryMode: ConversationMemoryMode): Boolean {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val changed = inImmediateTransaction(pool.writer) {
                    val header = SqliteRowCodec.readHeader(pool.writer, idText) ?: return@inImmediateTransaction false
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
                    updateHeaderColumns(pool.writer, idText, header.copy(memoryMode = effective))
                    true
                }
                if (changed) pool.invalidateCache(idText)
                changed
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
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                inReadTransaction(pool.reader) {
                    val row = readConversationMetaRow(pool.reader, idText) ?: return@inReadTransaction null
                    val header = row.header
                    val isExecutionLine = row.kind == ConversationSqlSchema.KIND_EXECUTION_LINE
                    val totalNodeCount = countMessages(pool.reader, idText)
                    if (totalNodeCount == 0) {
                        return@inReadTransaction ConversationWindow(
                            conversation = header.copy(messageNodes = emptyList(), newConversation = false),
                            windowStartSeq = Long.MIN_VALUE,
                            hasOlder = false,
                            totalNodeCount = 0,
                            isExecutionLine = isExecutionLine,
                        )
                    }

                    val effectiveMinTail = minTail.coerceAtLeast(1)
                    val effectiveHardCap = hardCap.coerceAtLeast(1)

                    // Tail start seq (smallest seq among the last minTail nodes)
                    var tailStartSeq = Long.MIN_VALUE
                    pool.reader.prepare(
                        "SELECT seq FROM messages WHERE conversation_id = ? ORDER BY seq DESC LIMIT ?",
                    ).use { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindInt(2, effectiveMinTail)
                        while (stmt.step()) {
                            tailStartSeq = stmt.getLong(0)
                        }
                    }

                    // Current Episode start seq = first message with seq > last episode's end_seq
                    val lastEpisodeEndSeq = ConversationEpisodeRows.lastEpisodeEndSeq(pool.reader, id)
                    val episodeStartSeq: Long? = if (lastEpisodeEndSeq != null) {
                        pool.reader.prepare(
                            "SELECT MIN(seq) FROM messages WHERE conversation_id = ? AND seq > ?",
                        ).use { stmt ->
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

                    // Load rows >= candidateStartSeq capped to the latest hardCap rows.
                    val windowRows = ArrayList<Pair<Long, MessageNode>>()
                    pool.reader.prepare(
                        """
                        SELECT seq, node_json FROM (
                          SELECT seq, node_json
                          FROM messages
                          WHERE conversation_id = ? AND seq >= ?
                          ORDER BY seq DESC
                          LIMIT ?
                        ) ORDER BY seq ASC
                        """.trimIndent(),
                    ).use { stmt ->
                        stmt.bindText(1, idText)
                        stmt.bindLong(2, candidateStartSeq)
                        stmt.bindInt(3, effectiveHardCap)
                        while (stmt.step()) {
                            val seq = stmt.getLong(0)
                            val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(1))
                            windowRows += seq to node
                        }
                    }

                    val actualStartSeq = windowRows.firstOrNull()?.first ?: Long.MIN_VALUE
                    val hasOlder = if (windowRows.isEmpty()) {
                        false
                    } else {
                        hasMessagesBefore(pool.reader, idText, actualStartSeq)
                    }

                    val diskConv = header.copy(
                        messageNodes = windowRows.map { it.second },
                        newConversation = false,
                    )
                    val hydrated = hydrateConversation(diskConv)
                    ConversationWindow(
                        conversation = hydrated,
                        windowStartSeq = actualStartSeq,
                        hasOlder = hasOlder,
                        totalNodeCount = totalNodeCount,
                        isExecutionLine = isExecutionLine,
                    )
                }
            }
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
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
                val rows = ArrayList<Pair<Long, MessageNode>>()
                pool.reader.prepare(
                    """
                    SELECT seq, node_json FROM (
                      SELECT seq, node_json
                      FROM messages
                      WHERE conversation_id = ? AND seq < ?
                      ORDER BY seq DESC
                      LIMIT ?
                    ) ORDER BY seq ASC
                    """.trimIndent(),
                ).use { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindLong(2, beforeSeq)
                    stmt.bindInt(3, limit)
                    while (stmt.step()) {
                        val seq = stmt.getLong(0)
                        val node = JsonInstant.decodeFromString<MessageNode>(stmt.getText(1))
                        rows += seq to hydrateNode(id, node)
                    }
                }
                val firstSeq = rows.firstOrNull()?.first ?: Long.MIN_VALUE
                val hasOlder = if (rows.isEmpty()) false else hasMessagesBefore(pool.reader, idText, firstSeq)
                NodePage(
                    nodes = rows.map { it.second },
                    firstSeq = firstSeq,
                    hasOlder = hasOlder,
                )
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun saveWindow(
        conversation: Conversation,
        windowStartSeq: Long,
    ): ConversationWindow {
        val pool = ensureReady()
        requireWritable(pool)
        return pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                saveWindowLocked(pool, conversation, windowStartSeq)
            }
        }
    }

    private fun saveWindowLocked(
        pool: DbPool,
        incoming: Conversation,
        windowStartSeq: Long,
    ): ConversationWindow {
        val id = incoming.id
        val idText = id.toString().lowercase()
        val blobCandidates = mutableSetOf<String>()
        var anyPlaceholder = false
        val previousMemo = pool.blobMemos[idText]
        val nextMemo = previousMemo ?: BlobRefMemo()
        val writeCache = pool.writeCacheFor(idText)

        var returnedNodes: List<MessageNode> = emptyList()
        var mergedConversation: Conversation = incoming
        var newWindowStartSeq = Long.MIN_VALUE
        var hasOlder = false
        var isExecutionLine = false
        var totalNodeCount = 0
        var deletedNodeIds: List<String> = emptyList()
        val pendingCacheUpdates = HashMap<String, CachedNodeWrite>()
        val cacheDrops = mutableSetOf<String>()

        inImmediateTransaction(pool.writer) {
            val existingRow = readConversationMetaRow(pool.writer, idText)
            mergedConversation = if (existingRow != null) {
                mergeMessageWriteWithExistingMetadata(incoming, existingRow.header)
            } else {
                incoming
            }
            val kind = existingRow?.kind ?: ConversationSqlSchema.KIND_MAIN
            isExecutionLine = kind == ConversationSqlSchema.KIND_EXECUTION_LINE
            val parentId = existingRow?.parentConversationId
            val currentNextSeq = existingRow?.nextSeq ?: 0L

            // Step 1: Read existing rows in window (seq >= windowStartSeq)
            val existingWindowRows = LinkedHashMap<String, ExistingNodeMeta>()
            pool.writer.prepare(
                "SELECT node_id, seq, content_hash FROM messages WHERE conversation_id = ? AND seq >= ? ORDER BY seq ASC",
            ).use { stmt ->
                stmt.bindText(1, idText)
                stmt.bindLong(2, windowStartSeq)
                while (stmt.step()) {
                    val nodeId = stmt.getText(0)
                    existingWindowRows[nodeId] = ExistingNodeMeta(
                        nodeId = nodeId,
                        seq = stmt.getLong(1),
                        contentHash = stmt.getText(2),
                    )
                }
            }

            val incomingNodes = mergedConversation.messageNodes
            val incomingNodeIds = incomingNodes.map { it.id.toString().lowercase() }
            val incomingIdSet = incomingNodeIds.toHashSet()
            if (incomingIdSet.size != incomingNodeIds.size) {
                throw ConversationStorageException("Duplicate MessageNode id in saveWindow for $id")
            }

            // Step 2: Stale window guard (§2.4 step 2)
            if (windowStartSeq > Long.MIN_VALUE && incomingNodeIds.isNotEmpty()) {
                val unknownInWindow = incomingNodeIds.filter { it !in existingWindowRows }
                if (unknownInWindow.isNotEmpty() && anyNodeExistsBeforeSeq(pool.writer, idText, windowStartSeq, unknownInWindow)) {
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
                )
            }

            // Step 3: Delete window rows absent from incoming
            deletedNodeIds = existingWindowRows.keys.filter { it !in incomingIdSet }
            for (delNodeId in deletedNodeIds) {
                collectBlobRefsForNode(pool.writer, idText, delNodeId, blobCandidates)
                SqliteRowCodec.deleteMessageRow(pool.writer, idText, delNodeId)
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
                val cached = writeCache[nodeId]

                if (existing != null && cached != null && cached.nodeRef === node && existing.contentHash == cached.contentHash) {
                    if (existing.seq != targetSeq) {
                        updateMessageSeq(pool.writer, idText, nodeId, targetSeq)
                    }
                    resultNodes += node
                    pendingCacheUpdates[nodeId] = CachedNodeWrite(node, targetSeq, existing.contentHash)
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
                val returnNode = if (lazyBlobHydration) {
                    blobCodec.hydrateLazyNode(id, diskNode)
                } else {
                    node
                }

                if (existing != null && existing.contentHash == contentHash) {
                    if (existing.seq != targetSeq) {
                        updateMessageSeq(pool.writer, idText, nodeId, targetSeq)
                    }
                } else {
                    if (existing != null) {
                        collectBlobRefsForNode(pool.writer, idText, nodeId, blobCandidates)
                    }
                    val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(diskNode)
                    SqliteRowCodec.upsertMessageRow(
                        connection = pool.writer,
                        conversationIdText = idText,
                        node = diskNode,
                        seq = targetSeq,
                        nodeJson = nodeJson,
                        contentHash = contentHash,
                        hasImageGen = nodeHasImageGen,
                    )
                    onMessageRowUpsertedForTesting?.invoke(nodeId)
                    SqliteRowCodec.replaceMessageAuxiliaryRows(
                        connection = pool.writer,
                        conversationIdText = idText,
                        node = diskNode,
                        blobNames = preparedNode.referenced,
                        searchText = ConversationSearchText.extract(diskNode),
                    )
                }

                resultNodes += returnNode
                if (!preparedNode.containsPlaceholder) {
                    pendingCacheUpdates[nodeId] = CachedNodeWrite(returnNode, targetSeq, contentHash)
                } else {
                    cacheDrops += nodeId
                }
            }

            if (renumberedSeqByNodeId.isNotEmpty()) {
                ConversationEpisodeRows.syncEpisodeSeqsForRenumberedNodes(
                    connection = pool.writer,
                    conversationIdText = idText,
                    newSeqByNodeId = renumberedSeqByNodeId,
                )
            }

            // Step 6: Update `conversations` header & aggregates
            totalNodeCount = countMessages(pool.writer, idText)
            val hasImageGen = hasAnyImageGenerationTool(pool.writer, idText)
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
            )

            newWindowStartSeq = when {
                seqPlan.assignedSeqs.isNotEmpty() -> seqPlan.assignedSeqs[0]
                totalNodeCount == 0 -> Long.MIN_VALUE
                else -> windowStartSeq
            }
            hasOlder = if (totalNodeCount == 0 || newWindowStartSeq == Long.MIN_VALUE) {
                false
            } else {
                hasMessagesBefore(pool.writer, idText, newWindowStartSeq)
            }
            returnedNodes = resultNodes
        }

        // Update write cache only after COMMIT succeeds.
        for (delId in deletedNodeIds) writeCache.remove(delId)
        for (dropId in cacheDrops) writeCache.remove(dropId)
        writeCache.putAll(pendingCacheUpdates)
        pool.blobMemos[idText] = nextMemo

        // Step 7: Post-commit blob pruning (§2.4 step 7)
        if (blobCandidates.isNotEmpty() && !anyPlaceholder) {
            val unreferenced = blobCandidates.filter { blobName ->
                !isBlobReferenced(pool.writer, idText, blobName)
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
                    val hasRemaining = hasAnyBlobRefs(pool.writer, idText)
                    blobCodec.deleteUnreferencedBlobs(id, unreferenced - legacyRefs, hasRemaining)
                }
            }
        }

        val returnedConversation = mergedConversation.copy(
            messageNodes = returnedNodes,
            newConversation = false,
        )
        return ConversationWindow(
            conversation = returnedConversation,
            windowStartSeq = newWindowStartSeq,
            hasOlder = hasOlder,
            totalNodeCount = totalNodeCount,
            isExecutionLine = isExecutionLine,
        )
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
                    val sql = if (useFts5) {
                        """
                        SELECT f.conversation_id, f.node_id, m.seq, f.text
                        FROM message_fts f
                        JOIN messages m ON m.conversation_id = f.conversation_id AND m.node_id = f.node_id
                        WHERE f.conversation_id = ? AND f.text MATCH ?
                        ORDER BY m.seq DESC
                        LIMIT ?
                        """.trimIndent()
                    } else {
                        """
                        SELECT f.conversation_id, f.node_id, m.seq, f.text
                        FROM message_fts f
                        JOIN messages m ON m.conversation_id = f.conversation_id AND m.node_id = f.node_id
                        WHERE f.conversation_id = ? AND f.text LIKE ? ESCAPE '\'
                        ORDER BY m.seq DESC
                        LIMIT ?
                        """.trimIndent()
                    }
                    pool.reader.prepare(sql).use { stmt ->
                        stmt.bindText(1, convIdText)
                        stmt.bindText(
                            2,
                            if (useFts5) ConversationSearchText.toFts5PhraseQuery(trimmed)
                            else ConversationSearchText.toLikePattern(trimmed),
                        )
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
                    val sql = if (useFts5) {
                        """
                        SELECT f.conversation_id, f.node_id, m.seq, f.text
                        FROM message_fts f
                        JOIN messages m ON m.conversation_id = f.conversation_id AND m.node_id = f.node_id
                        JOIN conversations c ON c.id = f.conversation_id
                        WHERE c.kind = ? AND f.text MATCH ?
                        ORDER BY c.is_pinned DESC, c.update_at DESC, m.seq DESC
                        LIMIT ?
                        """.trimIndent()
                    } else {
                        """
                        SELECT f.conversation_id, f.node_id, m.seq, f.text
                        FROM message_fts f
                        JOIN messages m ON m.conversation_id = f.conversation_id AND m.node_id = f.node_id
                        JOIN conversations c ON c.id = f.conversation_id
                        WHERE c.kind = ? AND f.text LIKE ? ESCAPE '\'
                        ORDER BY c.is_pinned DESC, c.update_at DESC, m.seq DESC
                        LIMIT ?
                        """.trimIndent()
                    }
                    pool.reader.prepare(sql).use { stmt ->
                        stmt.bindText(1, ConversationSqlSchema.KIND_MAIN)
                        stmt.bindText(
                            2,
                            if (useFts5) ConversationSearchText.toFts5PhraseQuery(trimmed)
                            else ConversationSearchText.toLikePattern(trimmed),
                        )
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
                pool.reader.prepare(
                    """
                    SELECT seq, node_json
                    FROM messages
                    WHERE conversation_id = ? AND seq >= ? AND seq <= ?
                    ORDER BY seq ASC
                    LIMIT ?
                    """.trimIndent(),
                ).use { stmt ->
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
                val anchorSeq = pool.reader.prepare(
                    """
                    SELECT m.seq
                    FROM message_ids mi
                    JOIN messages m ON m.conversation_id = mi.conversation_id AND m.node_id = mi.node_id
                    WHERE mi.conversation_id = ? AND mi.message_id = ?
                    LIMIT 1
                    """.trimIndent(),
                ).use { stmt ->
                    stmt.bindText(1, idText)
                    stmt.bindText(2, messageId.lowercase())
                    if (stmt.step()) stmt.getLong(0) else null
                } ?: return@withContext emptyList()

                val result = ArrayList<Pair<Long, MessageNode>>()
                pool.reader.prepare(
                    """
                    SELECT seq, node_json
                    FROM messages
                    WHERE conversation_id = ? AND seq > ?
                    ORDER BY seq ASC
                    LIMIT ?
                    """.trimIndent(),
                ).use { stmt ->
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
                pool.reader.prepare(
                    """
                    SELECT node_id, selected_message_id
                    FROM messages
                    WHERE conversation_id = ? AND variant_count > 1 AND selected_message_id != ''
                    ORDER BY seq ASC
                    """.trimIndent(),
                ).use { stmt ->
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
                pool.reader.prepare(
                    """
                    SELECT node_id, selected_message_id
                    FROM messages
                    WHERE conversation_id = ? AND variant_count > 1
                    ORDER BY seq ASC
                    """.trimIndent(),
                ).use { stmt ->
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

    /** Returns full canonical disk-form JSON (`amber-blob://` refs intact) for backup/export (§2.3). */
    @Throws(Throwable::class)
    suspend fun exportConversationDocument(id: Uuid): String? {
        val pool = ensureReady()
        pool.fallbackLegacyStorage?.let {
            return baseDir.child("${id.toString().lowercase()}.json").readText()
        }
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                inReadTransaction(pool.reader) {
                    val disk = SqliteRowCodec.readFullConversationDiskForm(pool.reader, id.toString().lowercase())
                        ?: return@inReadTransaction null
                    JsonInstant.encodeToString(disk)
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
                pool.reader.prepare(
                    "SELECT id FROM conversations ORDER BY is_pinned DESC, update_at DESC",
                ).use { stmt ->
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
        return pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                val idText = id.toString().lowercase()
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
                    val existing = SqliteRowCodec.readFullConversationDiskForm(pool.writer, idText)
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
                    )
                    conversation
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun executionLineIds(parentId: Uuid): List<Uuid> {
        val pool = ensureReady()
        if (pool.fallbackLegacyStorage != null) return emptyList()
        return pool.readerMutex.withLock {
            withContext(Dispatchers.Default) {
                val result = ArrayList<Uuid>()
                pool.reader.prepare(
                    "SELECT id FROM conversations WHERE parent_conversation_id = ? AND kind = ? ORDER BY create_at ASC",
                ).use { stmt ->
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
                ConversationEpisodeRows.listEpisodes(pool.reader, id)
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun insertEpisode(row: ConversationEpisodeRow) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.upsertEpisode(pool.writer, row)
                }
            }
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
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    for (episode in episodes) {
                        ConversationEpisodeRows.upsertEpisode(pool.writer, episode)
                    }
                    ConversationEpisodeRows.recordMessageTimestamps(pool.writer, conversationId, timestamps)
                }
            }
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
                    )
                }
            }
        }
    }

    @Throws(Throwable::class)
    suspend fun deleteEpisodes(id: Uuid) {
        val pool = ensureReady()
        requireWritable(pool)
        pool.writerMutex.withLock {
            withContext(Dispatchers.Default) {
                inImmediateTransaction(pool.writer) {
                    ConversationEpisodeRows.deleteEpisodes(pool.writer, id)
                }
            }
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
                    ConversationEpisodeRows.recordMessageTimestamp(pool.writer, conversationId, messageId, timestampMillis)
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
                    ConversationEpisodeRows.recordMessageTimestamps(pool.writer, conversationId, entries)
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
                ConversationEpisodeRows.readAllTimestamps(pool.reader, id)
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
            pool.reader.prepare("SELECT id FROM conversations").use { stmt ->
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
                val existsInDb = pool.writer.prepare("SELECT 1 FROM conversations WHERE id = ? LIMIT 1").use { stmt ->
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

    private fun readSummaries(connection: SQLiteConnection, kindFilter: String): List<ConversationSummary> {
        val result = ArrayList<ConversationSummary>()
        connection.prepare(
            """
            SELECT id, title, assistant_id, create_at, update_at, is_pinned,
                   message_count, memory_mode, has_image_generation_tool
            FROM conversations
            WHERE kind = ?
            ORDER BY is_pinned DESC, update_at DESC
            """.trimIndent(),
        ).use { stmt ->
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

    private fun readConversationMetaRow(connection: SQLiteConnection, idText: String): ConversationMetaRow? =
        connection.prepare(
            "SELECT header_json, kind, parent_conversation_id, next_seq FROM conversations WHERE id = ?",
        ).use { stmt ->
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

    private fun updateHeaderColumns(connection: SQLiteConnection, idText: String, header: Conversation) {
        val headerJson = SqliteRowCodec.encodeHeader(header)
        connection.prepare(
            """
            UPDATE conversations
            SET header_json = ?, title = ?, is_pinned = ?, memory_mode = ?
            WHERE id = ?
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, headerJson)
            stmt.bindText(2, header.title)
            stmt.bindInt(3, if (header.isPinned) 1 else 0)
            stmt.bindText(4, header.memoryMode.name)
            stmt.bindText(5, idText)
            stmt.step()
        }
    }

    private fun countMessages(connection: SQLiteConnection, idText: String): Int =
        connection.prepare("SELECT COUNT(*) FROM messages WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) stmt.getInt(0) else 0
        }

    private fun hasMessagesBefore(connection: SQLiteConnection, idText: String, seq: Long): Boolean =
        connection.prepare(
            "SELECT 1 FROM messages WHERE conversation_id = ? AND seq < ? LIMIT 1",
        ).use { stmt ->
            stmt.bindText(1, idText)
            stmt.bindLong(2, seq)
            stmt.step()
        }

    private fun hasAnyImageGenerationTool(connection: SQLiteConnection, idText: String): Boolean =
        connection.prepare(
            "SELECT 1 FROM messages WHERE conversation_id = ? AND has_image_gen = 1 LIMIT 1",
        ).use { stmt ->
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
        conversationIdText: String,
        nodeId: String,
        newSeq: Long,
    ) {
        connection.prepare(
            "UPDATE messages SET seq = ? WHERE conversation_id = ? AND node_id = ?",
        ).use { stmt ->
            stmt.bindLong(1, newSeq)
            stmt.bindText(2, conversationIdText)
            stmt.bindText(3, nodeId)
            stmt.step()
        }
    }

    private fun collectBlobRefsForNode(
        connection: SQLiteConnection,
        conversationIdText: String,
        nodeId: String,
        out: MutableSet<String>,
    ) {
        connection.prepare(
            "SELECT blob_name FROM blob_refs WHERE conversation_id = ? AND node_id = ?",
        ).use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeId)
            while (stmt.step()) {
                out += stmt.getText(0)
            }
        }
    }

    private fun isBlobReferenced(
        connection: SQLiteConnection,
        conversationIdText: String,
        blobName: String,
    ): Boolean = connection.prepare(
        "SELECT 1 FROM blob_refs WHERE conversation_id = ? AND blob_name = ? LIMIT 1",
    ).use { stmt ->
        stmt.bindText(1, conversationIdText)
        stmt.bindText(2, blobName)
        stmt.step()
    }

    private fun hasAnyBlobRefs(connection: SQLiteConnection, conversationIdText: String): Boolean =
        connection.prepare(
            "SELECT 1 FROM blob_refs WHERE conversation_id = ? LIMIT 1",
        ).use { stmt ->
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

    // ---- Process-wide dual-connection pool registry (§2.1) ----

    private class DbPool(
        val path: String,
        val writer: SQLiteConnection,
        val reader: SQLiteConnection,
        val isFts5Available: Boolean,
    ) {
        val writerMutex = Mutex()
        val readerMutex = Mutex()
        @Volatile
        var migrationReady: Boolean = false
        @Volatile
        var fallbackLegacyStorage: JsonConversationStorage? = null

        private val writeCaches = HashMap<String, MutableMap<String, CachedNodeWrite>>()
        val blobMemos = HashMap<String, BlobRefMemo>()

        fun writeCacheFor(conversationIdText: String): MutableMap<String, CachedNodeWrite> =
            writeCaches.getOrPut(conversationIdText) { HashMap() }

        fun invalidateCache(conversationIdText: String) {
            writeCaches.remove(conversationIdText)
            blobMemos.remove(conversationIdText)
        }

        fun clearAllCaches() {
            writeCaches.clear()
            blobMemos.clear()
        }

        suspend fun closeConnections() {
            writerMutex.withLock {
                readerMutex.withLock {
                    withContext(Dispatchers.Default) {
                        clearAllCaches()
                        runCatching { reader.close() }
                        runCatching { writer.close() }
                    }
                }
            }
        }
    }

    companion object {
        const val ORPHAN_BLOB_DIRECTORY_MIN_AGE_SECONDS = 30L * 60L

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

    fun encodeHeader(conversation: Conversation): String =
        JsonInstant.encodeToString(
            conversation.copy(
                messageNodes = emptyList(),
                newConversation = false,
            ),
        )

    fun readHeader(connection: SQLiteConnection, idText: String): Conversation? =
        connection.prepare("SELECT header_json FROM conversations WHERE id = ?").use { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step()) JsonInstant.decodeFromString<Conversation>(stmt.getText(0)) else null
        }

    fun readFullConversationDiskForm(connection: SQLiteConnection, idText: String): Conversation? {
        val header = readHeader(connection, idText) ?: return null
        val nodes = ArrayList<MessageNode>()
        connection.prepare(
            "SELECT node_json FROM messages WHERE conversation_id = ? ORDER BY seq ASC",
        ).use { stmt ->
            stmt.bindText(1, idText)
            while (stmt.step()) {
                nodes += JsonInstant.decodeFromString<MessageNode>(stmt.getText(0))
            }
        }
        return header.copy(messageNodes = nodes, newConversation = false)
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
    ) {
        // NEVER use INSERT OR REPLACE on `conversations`: it fires ON DELETE CASCADE on messages/episodes!
        connection.prepare(
            """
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
            """.trimIndent(),
        ).use { stmt ->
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

    fun upsertMessageRow(
        connection: SQLiteConnection,
        conversationIdText: String,
        node: MessageNode,
        seq: Long,
        nodeJson: String,
        contentHash: String,
        hasImageGen: Boolean,
    ) {
        val selected = node.messages.getOrNull(node.selectIndex)
        val role = (selected?.role ?: node.role).name
        val selectedMessageId = selected?.id?.toString()?.lowercase() ?: ""
        val createdAtMs = selected?.createdAt?.toInstant(TimeZone.UTC)?.toEpochMilliseconds() ?: 0L

        connection.prepare(
            """
            INSERT INTO messages (
              conversation_id, node_id, seq, node_json, content_hash,
              role, selected_message_id, variant_count, created_at, has_image_gen
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id, node_id) DO UPDATE SET
              seq = excluded.seq,
              node_json = excluded.node_json,
              content_hash = excluded.content_hash,
              role = excluded.role,
              selected_message_id = excluded.selected_message_id,
              variant_count = excluded.variant_count,
              created_at = excluded.created_at,
              has_image_gen = excluded.has_image_gen
            """.trimIndent(),
        ).use { stmt ->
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
            stmt.step()
        }
    }

    fun replaceMessageAuxiliaryRows(
        connection: SQLiteConnection,
        conversationIdText: String,
        node: MessageNode,
        blobNames: Set<String>,
        searchText: String,
    ) {
        val nodeIdText = node.id.toString().lowercase()

        connection.prepare(
            "DELETE FROM message_ids WHERE conversation_id = ? AND node_id = ?",
        ).use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        if (node.messages.isNotEmpty()) {
            connection.prepare(
                """
                INSERT INTO message_ids (conversation_id, message_id, node_id)
                VALUES (?, ?, ?)
                ON CONFLICT(conversation_id, message_id) DO UPDATE SET node_id = excluded.node_id
                """.trimIndent(),
            ).use { stmt ->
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

        connection.prepare(
            "DELETE FROM blob_refs WHERE conversation_id = ? AND node_id = ?",
        ).use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        if (blobNames.isNotEmpty()) {
            connection.prepare(
                "INSERT OR IGNORE INTO blob_refs (conversation_id, node_id, blob_name) VALUES (?, ?, ?)",
            ).use { stmt ->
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

        connection.prepare(
            "DELETE FROM message_fts WHERE conversation_id = ? AND node_id = ?",
        ).use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        if (searchText.isNotEmpty()) {
            connection.prepare(
                "INSERT INTO message_fts (text, conversation_id, node_id) VALUES (?, ?, ?)",
            ).use { stmt ->
                stmt.bindText(1, searchText)
                stmt.bindText(2, conversationIdText)
                stmt.bindText(3, nodeIdText)
                stmt.step()
            }
        }
    }

    fun deleteMessageRow(connection: SQLiteConnection, conversationIdText: String, nodeIdText: String) {
        connection.prepare("DELETE FROM message_fts WHERE conversation_id = ? AND node_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM message_ids WHERE conversation_id = ? AND node_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM blob_refs WHERE conversation_id = ? AND node_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM messages WHERE conversation_id = ? AND node_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.bindText(2, nodeIdText)
            stmt.step()
        }
    }

    fun deleteConversationRows(connection: SQLiteConnection, conversationIdText: String) {
        connection.prepare("DELETE FROM message_fts WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM message_ids WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM blob_refs WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM message_timestamps WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM episodes WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM messages WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
        connection.prepare("DELETE FROM conversations WHERE id = ?").use { stmt ->
            stmt.bindText(1, conversationIdText)
            stmt.step()
        }
    }
}

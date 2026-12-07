package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.execSQL
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.extractNodeBlobNames
import app.amber.core.storage.conversation.readBytesOrNull
import app.amber.core.storage.conversation.separatorChar
import app.amber.core.storage.conversation.sha256Hex
import kotlinx.serialization.Serializable
import kotlin.time.Clock
import kotlin.uuid.Uuid

@Serializable
data class LegacyMigrationFailureEntry(
    val fileName: String,
    val status: String,
    val detail: String,
)

@Serializable
data class LegacyMigrationReport(
    val totalFiles: Int,
    val verifiedFiles: Int,
    val decodeFailedFiles: Int,
    val verifyFailedFiles: Int,
    val totalNodes: Int,
    val elapsedMs: Long,
    val failures: List<LegacyMigrationFailureEntry> = emptyList(),
)

internal data class LegacyMigrationOutcome(
    val completed: Boolean,
    val report: LegacyMigrationReport,
)

private class MigrationVerificationException(message: String) : IllegalStateException(message)

internal object LegacyJsonMigration {

    const val STATUS_VERIFIED = "verified"
    const val STATUS_DECODE_FAILED = "decode_failed"
    const val STATUS_VERIFY_FAILED = "verify_failed"
    const val DEFAULT_BATCH_SIZE = 50

    private const val SQL_SET_CONV_HAS_IMAGE_GEN =
        "UPDATE conversations SET has_image_generation_tool = 1 WHERE id = ?"

    private const val SQL_VERIFY_MESSAGE_HASHES =
        "SELECT node_id, content_hash FROM messages WHERE conversation_id = ? ORDER BY seq ASC"

    private const val SQL_UPSERT_LEGACY_IMPORT = """
        INSERT INTO legacy_import (file_name, sha256, byte_size, node_count, status, detail, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_name) DO UPDATE SET
          sha256 = excluded.sha256,
          byte_size = excluded.byte_size,
          node_count = excluded.node_count,
          status = excluded.status,
          detail = excluded.detail,
          updated_at = excluded.updated_at
    """

    fun run(
        connection: SQLiteConnection,
        baseDir: ConversationFile,
        isFts5Available: Boolean = true,
        statements: StatementCache? = null,
        batchSize: Int = DEFAULT_BATCH_SIZE,
        onProgress: ((completed: Int, total: Int) -> Unit)? = null,
        beforeFileCommitForTesting: ((fileName: String) -> Unit)? = null,
        failVerificationForTesting: ((fileName: String) -> Boolean)? = null,
    ): LegacyMigrationOutcome {
        val startedAtMs = Clock.System.now().toEpochMilliseconds()
        val files = baseDir.listFilesByExtension("json")
            .filter { file ->
                val baseName = file.path.substringAfterLast(separatorChar()).removeSuffix(".json")
                runCatching { Uuid.parse(baseName) }.isSuccess
            }
            .sortedBy { it.path.substringAfterLast(separatorChar()) }

        val total = files.size
        if (total == 0) {
            val elapsedMs = maxOf(0L, Clock.System.now().toEpochMilliseconds() - startedAtMs)
            val report = LegacyMigrationReport(
                totalFiles = 0,
                verifiedFiles = 0,
                decodeFailedFiles = 0,
                verifyFailedFiles = 0,
                totalNodes = 0,
                elapsedMs = elapsedMs,
            )
            inImmediateTransaction(connection) {
                ConversationSqlSchema.setMeta(
                    connection,
                    ConversationSqlSchema.META_MIGRATION_REPORT,
                    JsonInstant.encodeToString(report),
                )
                ConversationSqlSchema.setMeta(
                    connection,
                    ConversationSqlSchema.META_LEGACY_MIGRATION,
                    ConversationSqlSchema.MIGRATION_COMPLETE,
                )
            }
            println("[AA-STORE-MIGRATION] files=0 verified=0 decodeFailed=0 nodes=0 ms=$elapsedMs")
            return LegacyMigrationOutcome(completed = true, report = report)
        }

        onProgress?.invoke(0, total)

        // Pre-load existing import checkpoints and conversation IDs in two tiny queries
        // so fresh-DB migration performs zero redundant per-conversation / per-row DELETEs.
        val existingImports = loadAllImportRows(connection)
        val existingConvIds = loadExistingConversationIds(connection)

        var verifiedCount = 0
        var decodeFailedCount = 0
        var verifyFailedCount = 0
        var totalNodes = 0
        val failures = mutableListOf<LegacyMigrationFailureEntry>()

        // Use 50-file batched commits in production; drop to 1 when per-file crash hook is installed by tests.
        val effectiveBatchSize = if (beforeFileCommitForTesting != null) 1 else batchSize.coerceAtLeast(1)
        var processedCount = 0

        for (batch in files.chunked(effectiveBatchSize)) {
            inImmediateTransaction(connection) {
                for (file in batch) {
                    val fileName = file.path.substringAfterLast(separatorChar())
                    val rawBytes = file.readBytesOrNull()
                    if (rawBytes == null) {
                        val detail = "Unreadable legacy JSON file"
                        upsertImportRowInTransaction(
                            connection = connection,
                            statements = statements,
                            fileName = fileName,
                            sha256 = "",
                            byteSize = 0L,
                            nodeCount = null,
                            status = STATUS_DECODE_FAILED,
                            detail = detail,
                        )
                        decodeFailedCount += 1
                        failures += LegacyMigrationFailureEntry(fileName, STATUS_DECODE_FAILED, detail)
                        processedCount += 1
                        onProgress?.invoke(processedCount, total)
                        continue
                    }

                    val sha = sha256Hex(rawBytes)
                    val byteSize = rawBytes.size.toLong()
                    val existingImport = existingImports[fileName]
                    if (existingImport != null
                        && existingImport.sha256 == sha
                        && existingImport.status == STATUS_VERIFIED
                    ) {
                        verifiedCount += 1
                        totalNodes += existingImport.nodeCount ?: 0
                        processedCount += 1
                        onProgress?.invoke(processedCount, total)
                        continue
                    }

                    val decoded = runCatching {
                        val text = rawBytes.decodeToString()
                        JsonInstant.decodeFromString<Conversation>(text)
                    }.getOrElse { error ->
                        val detail = error.message ?: error::class.simpleName ?: "decode error"
                        upsertImportRowInTransaction(
                            connection = connection,
                            statements = statements,
                            fileName = fileName,
                            sha256 = sha,
                            byteSize = byteSize,
                            nodeCount = null,
                            status = STATUS_DECODE_FAILED,
                            detail = detail,
                        )
                        decodeFailedCount += 1
                        failures += LegacyMigrationFailureEntry(fileName, STATUS_DECODE_FAILED, detail)
                        processedCount += 1
                        onProgress?.invoke(processedCount, total)
                        continue
                    }

                    val convIdText = decoded.id.toString().lowercase()
                    val nodeCount = decoded.messageNodes.size

                    connection.execSQL("SAVEPOINT legacy_file")
                    try {
                        beforeFileCommitForTesting?.invoke(fileName)

                        // Only delete leftover rows if this conversation already exists in SQLite.
                        // On a fresh empty DB this branch is skipped completely.
                        if (convIdText in existingConvIds) {
                            SqliteRowCodec.deleteConversationRows(
                                connection = connection,
                                conversationIdText = convIdText,
                                isFts5Available = false,
                                cache = statements,
                            )
                        }

                        val headerJson = SqliteRowCodec.encodeHeader(decoded)
                        val nextSeq = nodeCount.toLong() * ConversationSqlSchema.SEQ_STRIDE
                        var hasImageGen = false

                        SqliteRowCodec.upsertConversationRow(
                            connection = connection,
                            conversation = decoded,
                            headerJson = headerJson,
                            messageCount = nodeCount,
                            hasImageGen = false,
                            kind = ConversationSqlSchema.KIND_MAIN,
                            parentConversationId = null,
                            nextSeq = nextSeq,
                            cache = statements,
                        )

                        val expectedNodeIds = Array(nodeCount) { "" }
                        val expectedHashes = Array(nodeCount) { "" }

                        decoded.messageNodes.forEachIndexed { nodeIndex, node ->
                            val seq = nodeIndex.toLong() * ConversationSqlSchema.SEQ_STRIDE
                            val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), node)
                            val contentHash = sha256Hex(nodeJson.encodeToByteArray())
                            val blobNames = extractNodeBlobNames(node, decoded.id)
                            val searchText = ConversationSearchText.extract(node)
                            val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(node)
                            if (nodeHasImageGen) hasImageGen = true

                            expectedNodeIds[nodeIndex] = node.id.toString().lowercase()
                            expectedHashes[nodeIndex] = contentHash

                            SqliteRowCodec.insertMigratedMessageRow(
                                connection = connection,
                                conversationIdText = convIdText,
                                node = node,
                                seq = seq,
                                nodeJson = nodeJson,
                                contentHash = contentHash,
                                hasImageGen = nodeHasImageGen,
                                searchText = searchText,
                                cache = statements,
                            )
                            SqliteRowCodec.replaceMessageAuxiliaryRows(
                                connection = connection,
                                conversationIdText = convIdText,
                                node = node,
                                blobNames = blobNames,
                                deleteExisting = false,
                                cache = statements,
                            )
                        }

                        if (hasImageGen) {
                            connection.withCachedStatement(statements, SQL_SET_CONV_HAS_IMAGE_GEN) { stmt ->
                                stmt.bindText(1, convIdText)
                                stmt.step()
                            }
                        }

                        // In-transaction zero-loss verification:
                        // (1) Stored header_json equals expected headerJson
                        val storedHeader = SqliteRowCodec.readHeaderJson(connection, convIdText, statements)
                        if (storedHeader != headerJson) {
                            throw MigrationVerificationException("Header verification failed for $fileName")
                        }

                        // (2) Exact row count, order, node_id, and SHA-256 content_hash for every node
                        var actualCount = 0
                        connection.withCachedStatement(statements, SQL_VERIFY_MESSAGE_HASHES) { stmt ->
                            stmt.bindText(1, convIdText)
                            while (stmt.step()) {
                                if (actualCount >= nodeCount) {
                                    throw MigrationVerificationException(
                                        "Row count exceeded for $fileName: expected=$nodeCount",
                                    )
                                }
                                val storedNodeId = stmt.getText(0)
                                val storedHash = stmt.getText(1)
                                if (storedNodeId != expectedNodeIds[actualCount]
                                    || storedHash != expectedHashes[actualCount]
                                ) {
                                    throw MigrationVerificationException(
                                        "Node hash verification mismatch at index $actualCount for $fileName",
                                    )
                                }
                                actualCount += 1
                            }
                        }
                        if (actualCount != nodeCount || failVerificationForTesting?.invoke(fileName) == true) {
                            throw MigrationVerificationException(
                                "Node count/hash verification failed for $fileName: expected=$nodeCount, actual=$actualCount",
                            )
                        }

                        upsertImportRowInTransaction(
                            connection = connection,
                            statements = statements,
                            fileName = fileName,
                            sha256 = sha,
                            byteSize = byteSize,
                            nodeCount = nodeCount,
                            status = STATUS_VERIFIED,
                            detail = null,
                        )
                        connection.execSQL("RELEASE SAVEPOINT legacy_file")
                        existingConvIds.add(convIdText)
                        verifiedCount += 1
                        totalNodes += nodeCount
                    } catch (verificationError: MigrationVerificationException) {
                        runCatching { connection.execSQL("ROLLBACK TO SAVEPOINT legacy_file") }
                        runCatching { connection.execSQL("RELEASE SAVEPOINT legacy_file") }
                        val detail = verificationError.message ?: "verification failed"
                        upsertImportRowInTransaction(
                            connection = connection,
                            statements = statements,
                            fileName = fileName,
                            sha256 = sha,
                            byteSize = byteSize,
                            nodeCount = nodeCount,
                            status = STATUS_VERIFY_FAILED,
                            detail = detail,
                        )
                        verifyFailedCount += 1
                        failures += LegacyMigrationFailureEntry(fileName, STATUS_VERIFY_FAILED, detail)
                    }
                    processedCount += 1
                    onProgress?.invoke(processedCount, total)
                }
            }
        }

        val completed = (verifiedCount + decodeFailedCount + verifyFailedCount == total) && verifyFailedCount == 0
        val outcome = inImmediateTransaction(connection) {
            // Single External Content FTS5 rebuild over all migrated messages.
            if (isFts5Available && verifiedCount > 0) {
                connection.execSQL("INSERT INTO message_fts(message_fts) VALUES('rebuild')")
            }
            val elapsedMs = maxOf(0L, Clock.System.now().toEpochMilliseconds() - startedAtMs)
            val report = LegacyMigrationReport(
                totalFiles = total,
                verifiedFiles = verifiedCount,
                decodeFailedFiles = decodeFailedCount,
                verifyFailedFiles = verifyFailedCount,
                totalNodes = totalNodes,
                elapsedMs = elapsedMs,
                failures = failures,
            )
            ConversationSqlSchema.setMeta(
                connection,
                ConversationSqlSchema.META_MIGRATION_REPORT,
                JsonInstant.encodeToString(report),
            )
            ConversationSqlSchema.setMeta(
                connection,
                ConversationSqlSchema.META_LEGACY_MIGRATION,
                if (completed) ConversationSqlSchema.MIGRATION_COMPLETE else ConversationSqlSchema.MIGRATION_PENDING,
            )
            println(
                "[AA-STORE-MIGRATION] files=$total verified=$verifiedCount decodeFailed=$decodeFailedCount nodes=$totalNodes ms=$elapsedMs",
            )
            LegacyMigrationOutcome(completed = completed, report = report)
        }
        return outcome
    }

    private data class ExistingImportRow(
        val sha256: String,
        val nodeCount: Int?,
        val status: String,
    )

    private fun loadAllImportRows(connection: SQLiteConnection): Map<String, ExistingImportRow> {
        val result = HashMap<String, ExistingImportRow>()
        connection.prepare(
            "SELECT file_name, sha256, node_count, status FROM legacy_import",
        ).use { stmt ->
            while (stmt.step()) {
                result[stmt.getText(0)] = ExistingImportRow(
                    sha256 = stmt.getText(1),
                    nodeCount = if (stmt.isNull(2)) null else stmt.getInt(2),
                    status = stmt.getText(3),
                )
            }
        }
        return result
    }

    private fun loadExistingConversationIds(connection: SQLiteConnection): MutableSet<String> {
        val result = HashSet<String>()
        connection.prepare("SELECT id FROM conversations").use { stmt ->
            while (stmt.step()) {
                result += stmt.getText(0)
            }
        }
        return result
    }

    private fun upsertImportRowInTransaction(
        connection: SQLiteConnection,
        statements: StatementCache?,
        fileName: String,
        sha256: String,
        byteSize: Long,
        nodeCount: Int?,
        status: String,
        detail: String?,
    ) {
        connection.withCachedStatement(statements, SQL_UPSERT_LEGACY_IMPORT) { stmt ->
            stmt.bindText(1, fileName)
            stmt.bindText(2, sha256)
            stmt.bindLong(3, byteSize)
            stmt.bindOptionalLong(4, nodeCount?.toLong())
            stmt.bindText(5, status)
            stmt.bindOptionalText(6, detail)
            stmt.bindLong(7, Clock.System.now().toEpochMilliseconds())
            stmt.step()
        }
    }
}

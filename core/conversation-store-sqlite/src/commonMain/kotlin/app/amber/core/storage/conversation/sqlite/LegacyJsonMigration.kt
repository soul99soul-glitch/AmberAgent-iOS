package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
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

    fun run(
        connection: SQLiteConnection,
        baseDir: ConversationFile,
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

        var verifiedCount = 0
        var decodeFailedCount = 0
        var verifyFailedCount = 0
        var totalNodes = 0
        val failures = mutableListOf<LegacyMigrationFailureEntry>()

        for ((index, file) in files.withIndex()) {
            val fileName = file.path.substringAfterLast(separatorChar())
            val rawBytes = file.readBytesOrNull()
            if (rawBytes == null) {
                val detail = "Unreadable legacy JSON file"
                recordImportRow(
                    connection = connection,
                    fileName = fileName,
                    sha256 = "",
                    byteSize = 0L,
                    nodeCount = null,
                    status = STATUS_DECODE_FAILED,
                    detail = detail,
                )
                decodeFailedCount += 1
                failures += LegacyMigrationFailureEntry(fileName, STATUS_DECODE_FAILED, detail)
                onProgress?.invoke(index + 1, total)
                continue
            }

            val sha = sha256Hex(rawBytes)
            val byteSize = rawBytes.size.toLong()
            val existingImport = readImportRow(connection, fileName)
            if (existingImport != null && existingImport.sha256 == sha && existingImport.status == STATUS_VERIFIED) {
                verifiedCount += 1
                totalNodes += existingImport.nodeCount ?: 0
                onProgress?.invoke(index + 1, total)
                continue
            }

            val decoded = runCatching {
                val text = rawBytes.decodeToString()
                JsonInstant.decodeFromString<Conversation>(text)
            }.getOrElse { error ->
                val detail = error.message ?: error::class.simpleName ?: "decode error"
                recordImportRow(
                    connection = connection,
                    fileName = fileName,
                    sha256 = sha,
                    byteSize = byteSize,
                    nodeCount = null,
                    status = STATUS_DECODE_FAILED,
                    detail = detail,
                )
                decodeFailedCount += 1
                failures += LegacyMigrationFailureEntry(fileName, STATUS_DECODE_FAILED, detail)
                onProgress?.invoke(index + 1, total)
                continue
            }

            val expectedCanonicalJson = JsonInstant.encodeToString(decoded)
            val convIdText = decoded.id.toString().lowercase()

            try {
                inImmediateTransaction(connection) {
                    beforeFileCommitForTesting?.invoke(fileName)

                    // Clear any leftover partial rows for this conversation id.
                    SqliteRowCodec.deleteConversationRows(connection, convIdText)

                    val headerJson = SqliteRowCodec.encodeHeader(decoded)
                    val nextSeq = decoded.messageNodes.size.toLong() * ConversationSqlSchema.SEQ_STRIDE
                    var hasImageGen = false

                    SqliteRowCodec.upsertConversationRow(
                        connection = connection,
                        conversation = decoded,
                        headerJson = headerJson,
                        messageCount = decoded.messageNodes.size,
                        hasImageGen = false,
                        kind = ConversationSqlSchema.KIND_MAIN,
                        parentConversationId = null,
                        nextSeq = nextSeq,
                    )

                    decoded.messageNodes.forEachIndexed { nodeIndex, node ->
                        val seq = nodeIndex.toLong() * ConversationSqlSchema.SEQ_STRIDE
                        val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), node)
                        val contentHash = sha256Hex(nodeJson.encodeToByteArray())
                        val blobNames = extractNodeBlobNames(node, decoded.id)
                        val searchText = ConversationSearchText.extract(node)
                        val nodeHasImageGen = SqliteRowCodec.hasImageGenerationTool(node)
                        if (nodeHasImageGen) hasImageGen = true

                        SqliteRowCodec.upsertMessageRow(
                            connection = connection,
                            conversationIdText = convIdText,
                            node = node,
                            seq = seq,
                            nodeJson = nodeJson,
                            contentHash = contentHash,
                            hasImageGen = nodeHasImageGen,
                        )
                        SqliteRowCodec.replaceMessageAuxiliaryRows(
                            connection = connection,
                            conversationIdText = convIdText,
                            node = node,
                            blobNames = blobNames,
                            searchText = searchText,
                        )
                    }

                    if (hasImageGen) {
                        connection.prepare(
                            "UPDATE conversations SET has_image_generation_tool = 1 WHERE id = ?",
                        ).use { stmt ->
                            stmt.bindText(1, convIdText)
                            stmt.step()
                        }
                    }

                    // In-transaction verification (§2.5 step 5):
                    // (1) COUNT(messages) == messageNodes.size
                    val rowCount = connection.prepare(
                        "SELECT COUNT(*) FROM messages WHERE conversation_id = ?",
                    ).use { stmt ->
                        stmt.bindText(1, convIdText)
                        if (stmt.step()) stmt.getInt(0) else -1
                    }
                    if (rowCount != decoded.messageNodes.size) {
                        throw MigrationVerificationException(
                            "Row count mismatch for $fileName: expected=${decoded.messageNodes.size}, actual=$rowCount",
                        )
                    }

                    // (2) Rebuilt Conversation encoded with JsonInstant equals expected byte-for-byte
                    val rebuilt = SqliteRowCodec.readFullConversationDiskForm(connection, convIdText)
                        ?: throw MigrationVerificationException("Failed to read back conversation $fileName")
                    val rebuiltJson = JsonInstant.encodeToString(rebuilt)
                    if (rebuiltJson != expectedCanonicalJson || failVerificationForTesting?.invoke(fileName) == true) {
                        throw MigrationVerificationException(
                            "Byte-exact round-trip verification failed for $fileName",
                        )
                    }

                    upsertImportRowInTransaction(
                        connection = connection,
                        fileName = fileName,
                        sha256 = sha,
                        byteSize = byteSize,
                        nodeCount = decoded.messageNodes.size,
                        status = STATUS_VERIFIED,
                        detail = null,
                    )
                }

                verifiedCount += 1
                totalNodes += decoded.messageNodes.size
            } catch (verificationError: MigrationVerificationException) {
                val detail = verificationError.message ?: "verification failed"
                recordImportRow(
                    connection = connection,
                    fileName = fileName,
                    sha256 = sha,
                    byteSize = byteSize,
                    nodeCount = decoded.messageNodes.size,
                    status = STATUS_VERIFY_FAILED,
                    detail = detail,
                )
                verifyFailedCount += 1
                failures += LegacyMigrationFailureEntry(fileName, STATUS_VERIFY_FAILED, detail)
            }
            onProgress?.invoke(index + 1, total)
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
        val completed = (verifiedCount + decodeFailedCount + verifyFailedCount == total) && verifyFailedCount == 0
        inImmediateTransaction(connection) {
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
        }
        println(
            "[AA-STORE-MIGRATION] files=$total verified=$verifiedCount decodeFailed=$decodeFailedCount nodes=$totalNodes ms=$elapsedMs",
        )
        return LegacyMigrationOutcome(completed = completed, report = report)
    }

    private data class ExistingImportRow(
        val sha256: String,
        val nodeCount: Int?,
        val status: String,
    )

    private fun readImportRow(connection: SQLiteConnection, fileName: String): ExistingImportRow? =
        connection.prepare(
            "SELECT sha256, node_count, status FROM legacy_import WHERE file_name = ?",
        ).use { stmt ->
            stmt.bindText(1, fileName)
            if (stmt.step()) {
                ExistingImportRow(
                    sha256 = stmt.getText(0),
                    nodeCount = if (stmt.isNull(1)) null else stmt.getInt(1),
                    status = stmt.getText(2),
                )
            } else null
        }

    private fun recordImportRow(
        connection: SQLiteConnection,
        fileName: String,
        sha256: String,
        byteSize: Long,
        nodeCount: Int?,
        status: String,
        detail: String?,
    ) {
        inImmediateTransaction(connection) {
            upsertImportRowInTransaction(connection, fileName, sha256, byteSize, nodeCount, status, detail)
        }
    }

    private fun upsertImportRowInTransaction(
        connection: SQLiteConnection,
        fileName: String,
        sha256: String,
        byteSize: Long,
        nodeCount: Int?,
        status: String,
        detail: String?,
    ) {
        connection.prepare(
            """
            INSERT INTO legacy_import (file_name, sha256, byte_size, node_count, status, detail, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(file_name) DO UPDATE SET
              sha256 = excluded.sha256,
              byte_size = excluded.byte_size,
              node_count = excluded.node_count,
              status = excluded.status,
              detail = excluded.detail,
              updated_at = excluded.updated_at
            """.trimIndent(),
        ).use { stmt ->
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

package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.ConversationStorageException
import app.amber.core.storage.conversation.JsonConversationStorage
import app.amber.core.storage.conversation.sha256Hex
import kotlinx.coroutines.test.runTest
import java.io.File
import java.nio.file.Files
import kotlin.io.encoding.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlin.time.Instant
import kotlin.uuid.Uuid

class LegacyJsonMigrationTest {

    private fun tempDir(prefix: String): File =
        Files.createTempDirectory(prefix).toFile()

    @Test
    fun unreadableDirectoryIsPendingUntilEnumerationSucceeds() {
        val dir = tempDir("sqlite-list-failure")
        val db = BundledSQLiteDriver().open(":memory:")
        try {
            ConversationSqlSchema.initializeSchema(db)
            val missing = ConversationFile(File(dir, "legacy").absolutePath)
            val failed = LegacyJsonMigration.run(db, missing)
            assertFalse(failed.completed)
            assertEquals("read_failed", failed.report.failures.single().status)
            assertEquals(ConversationSqlSchema.MIGRATION_PENDING,
                ConversationSqlSchema.getMeta(db, ConversationSqlSchema.META_LEGACY_MIGRATION))
            missing.mkdirs()
            val conversation = Conversation(assistantId = DEFAULT_ASSISTANT_ID, messageNodes = emptyList())
            File(missing.path, "${conversation.id}.json").writeText(JsonInstant.encodeToString(conversation))
            val resumed = LegacyJsonMigration.run(db, missing)
            assertTrue(resumed.completed)
            assertEquals(1, resumed.report.verifiedFiles)
        } finally {
            db.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun unreadableFileKeepsFallbackAndImportsOnceAfterRecovery() = runTest {
        val dir = tempDir("sqlite-read-failure")
        val base = ConversationFile(dir.absolutePath)
        val ids = List(2) { Uuid.random() }
        val json = JsonConversationStorage(base)
        ids.forEach { json.saveConversation(Conversation(id = it, assistantId = DEFAULT_ASSISTANT_ID, messageNodes = emptyList())) }
        val file = File(dir, "${ids.last()}.json")
        val backup = File(dir, "offline")
        assertTrue(file.renameTo(backup))
        assertTrue(file.mkdir())
        var notified = false
        val first = SqliteConversationStorage(base, onMigrationFallback = { notified = true })
        try {
            assertEquals(ConversationSqlSchema.MIGRATION_PENDING, first.readMigrationState())
            assertTrue(notified && first.isReadOnlyLegacyFallback)
            val report = assertNotNull(first.readMigrationReport())
            assertEquals(0, report.decodeFailedFiles)
            assertEquals("read_failed", report.failures.single().status)
        } finally {
            first.close()
        }
        assertTrue(file.delete())
        assertTrue(backup.renameTo(file))
        val reopened = SqliteConversationStorage(base)
        try {
            assertEquals(ids.toSet(), reopened.listSummaries().map { it.id }.toSet())
            assertEquals(2, reopened.readMigrationReport()?.verifiedFiles)
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, reopened.readMigrationState())
        } finally {
            reopened.close()
            dir.deleteRecursively()
        }
    }

    private fun makePngDataUrl(seed: Int): String {
        val bytes = ByteArray(24_000) { idx -> ((idx * 19 + seed * 13) and 0xFF).toByte() }
        return "data:image/png;base64,${Base64.encode(bytes)}"
    }

    @Test
    fun migratesLegacyJsonsWithBranchesBlobsAndCorruptFileByteExactAndPreservesOriginals() = runTest {
        val dir = tempDir("sqlite-mig-3files")
        val baseDir = ConversationFile(dir.absolutePath)
        val jsonStorage = JsonConversationStorage(baseDir)

        // 1) Conversation with branches
        val branchConvId = Uuid.random()
        val m1 = UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("question")))
        val m2a = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text("answer A")))
        val m2b = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text("answer B")))
        val branchConv = Conversation(
            id = branchConvId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "Branched Chat",
            messageNodes = listOf(
                MessageNode.of(m1),
                MessageNode(messages = listOf(m2a, m2b), selectIndex = 1),
            ),
            isPinned = true,
            createAt = Instant.fromEpochMilliseconds(1_700_000_001_000L),
            updateAt = Instant.fromEpochMilliseconds(1_700_000_002_000L),
        )
        jsonStorage.saveConversation(branchConv)

        // 2) Conversation with externalized blob
        val blobConvId = Uuid.random()
        val dataUrl = makePngDataUrl(42)
        val blobConv = Conversation(
            id = blobConvId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "Screenshot Chat",
            messageNodes = listOf(
                MessageNode.of(
                    UIMessage(
                        role = MessageRole.ASSISTANT,
                        parts = listOf(UIMessagePart.Image(url = dataUrl)),
                    ),
                ),
            ),
            createAt = Instant.fromEpochMilliseconds(1_700_000_003_000L),
            updateAt = Instant.fromEpochMilliseconds(1_700_000_004_000L),
        )
        jsonStorage.saveConversation(blobConv)

        // 3) Corrupt JSON file with valid UUID name
        val corruptId = Uuid.random()
        val corruptFile = File(dir, "$corruptId.json")
        corruptFile.writeText("{not valid json!!!")

        // Snapshot exact original hashes & canonical re-encoded strings before migration
        val jsonFiles = listOf(
            File(dir, "$branchConvId.json"),
            File(dir, "$blobConvId.json"),
            corruptFile,
        )
        val originalHashes = jsonFiles.associate { it.name to sha256Hex(it.readBytes()) }
        val expectedBranchDiskJson = JsonInstant.encodeToString(
            JsonInstant.decodeFromString<Conversation>(File(dir, "$branchConvId.json").readText()),
        )
        val expectedBlobDiskJson = JsonInstant.encodeToString(
            JsonInstant.decodeFromString<Conversation>(File(dir, "$blobConvId.json").readText()),
        )

        val progressEvents = mutableListOf<Pair<Int, Int>>()
        val sqliteStorage = SqliteConversationStorage(
            baseDir = baseDir,
            lazyBlobHydration = false,
            migrationProgress = { done, total -> progressEvents += done to total },
        )
        try {
            val summaries = sqliteStorage.listSummaries()
            assertEquals(2, summaries.size)
            assertEquals(branchConvId, summaries[0].id) // pinned first
            assertEquals(blobConvId, summaries[1].id)

            val report = sqliteStorage.readMigrationReport()
            assertNotNull(report)
            assertEquals(3, report.totalFiles)
            assertEquals(2, report.verifiedFiles)
            assertEquals(1, report.decodeFailedFiles)
            assertEquals(0, report.verifyFailedFiles)
            assertEquals(3, report.totalNodes)
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, sqliteStorage.readMigrationState())
            assertTrue(progressEvents.isNotEmpty())
            assertEquals(3 to 3, progressEvents.last())

            // Byte-exact preservation of ALL original JSON files (never modified, moved, or deleted)
            for (file in jsonFiles) {
                assertTrue(file.exists(), "Original JSON ${file.name} must remain in place")
                assertEquals(originalHashes[file.name], sha256Hex(file.readBytes()))
            }

            // Byte-exact round-trip equality of exported disk-form JSON vs original decode->encode
            assertEquals(expectedBranchDiskJson, sqliteStorage.exportConversationDocument(branchConvId))
            assertEquals(expectedBlobDiskJson, sqliteStorage.exportConversationDocument(blobConvId))

            // Resolved load reproduces the exact inline screenshot data URL
            val loadedBlob = sqliteStorage.loadConversation(blobConvId)
            assertNotNull(loadedBlob)
            val loadedUrl = (loadedBlob.currentMessages.first().parts.first() as UIMessagePart.Image).url
            assertEquals(dataUrl, loadedUrl)
        } finally {
            sqliteStorage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun midMigrationCrashResumesIdempotentlyFromCheckpoint() = runTest {
        val dir = tempDir("sqlite-mig-crash")
        val baseDir = ConversationFile(dir.absolutePath)
        val jsonStorage = JsonConversationStorage(baseDir)

        val ids = (1..3).map { idx ->
            val id = Uuid.random()
            jsonStorage.saveConversation(
                Conversation(
                    id = id,
                    assistantId = DEFAULT_ASSISTANT_ID,
                    title = "Conv $idx",
                    messageNodes = listOf(
                        MessageNode.of(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("msg $idx")))),
                    ),
                ),
            )
            id
        }

        // First attempt crashes on the 2nd file
        val crashingStorage = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        var seenCount = 0
        crashingStorage.beforeLegacyFileCommitForTesting = {
            seenCount += 1
            if (seenCount == 2) throw RuntimeException("simulated crash")
        }
        try {
            assertFailsWith<RuntimeException> {
                crashingStorage.listSummaries()
            }
        } finally {
            crashingStorage.close()
        }

        // Second attempt resumes from checkpoint and verifies all 3 files cleanly
        val resumedStorage = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        var processedOnResume = 0
        resumedStorage.beforeLegacyFileCommitForTesting = {
            processedOnResume += 1
        }
        try {
            val summaries = resumedStorage.listSummaries()
            assertEquals(3, summaries.size)
            assertEquals(ids.toSet(), summaries.map { it.id }.toSet())
            // File #1 was already verified before crash -> skipped on resume! Only 2 remaining files processed.
            assertEquals(2, processedOnResume)
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, resumedStorage.readMigrationState())
        } finally {
            resumedStorage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun verifyFailureRollsBackKeepsPendingAndFallsBackToReadOnlyJson() = runTest {
        val dir = tempDir("sqlite-mig-verify-fail")
        val baseDir = ConversationFile(dir.absolutePath)
        val jsonStorage = JsonConversationStorage(baseDir)

        val id = Uuid.random()
        jsonStorage.saveConversation(
            Conversation(
                id = id,
                assistantId = DEFAULT_ASSISTANT_ID,
                title = "Legacy Intact",
                messageNodes = listOf(
                    MessageNode.of(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("precious data")))),
                ),
            ),
        )

        var fallbackNotified: String? = null
        val failingStorage = SqliteConversationStorage(
            baseDir = baseDir,
            lazyBlobHydration = true,
            onMigrationFallback = { detail -> fallbackNotified = detail },
        )
        failingStorage.failLegacyVerificationForTesting = { true }
        try {
            // Read still works via read-only legacy fallback
            val summaries = failingStorage.listSummaries()
            assertEquals(1, summaries.size)
            assertEquals("Legacy Intact", summaries[0].title)
            assertTrue(failingStorage.isReadOnlyLegacyFallback)
            assertNotNull(fallbackNotified)
            assertEquals(ConversationSqlSchema.MIGRATION_PENDING, failingStorage.readMigrationState())

            val report = failingStorage.readMigrationReport()
            assertNotNull(report)
            assertEquals(1, report.verifyFailedFiles)

            // Writes are blocked while in read-only fallback mode
            assertFailsWith<ConversationStorageException> {
                failingStorage.saveConversation(
                    Conversation(id = Uuid.random(), assistantId = DEFAULT_ASSISTANT_ID, messageNodes = emptyList()),
                )
            }
        } finally {
            failingStorage.close()
        }

        // Next launch without verification failure succeeds cleanly
        val healthyStorage = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        try {
            val summaries = healthyStorage.listSummaries()
            assertEquals(1, summaries.size)
            assertFalse(healthyStorage.isReadOnlyLegacyFallback)
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, healthyStorage.readMigrationState())
        } finally {
            healthyStorage.close()
            dir.deleteRecursively()
        }
    }
}

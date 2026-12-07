package app.amber.core.storage.conversation

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.core.MessageRole
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.MessageNode
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.nio.file.Files
import kotlin.io.encoding.Base64
import kotlin.random.Random
import kotlin.system.measureNanoTime
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlin.time.Instant
import kotlin.uuid.Uuid

class JsonConversationStorageTest {

    private lateinit var tempDir: ConversationFile
    private lateinit var storage: JsonConversationStorage

    @BeforeTest
    fun setup() {
        // jvmMain target：用 JVM 临时目录做真实文件 IO（jvmMain actual = java.io.File）。
        // commonTest 在 JVM 上执行时实际跑的就是 jvmMain 的 actual。
        val tmp = kotlin.io.path.createTempDirectory(prefix = "conv-storage-test").toFile()
        tempDir = ConversationFile(tmp.absolutePath)
        storage = JsonConversationStorage(tempDir)
    }

    @AfterTest
    fun teardown() {
        File(tempDir.path).deleteRecursively()
    }

    @Test
    fun emptyStorageAndMissingConversationOperationsAreNoops() = runTest {
        val missingId = Uuid.parse("00000000-0000-0000-0000-000000000099")

        assertEquals(emptyList(), storage.listSummaries())
        assertNull(storage.loadConversation(missingId))
        storage.deleteConversation(missingId)
        storage.updateMetadata(missingId, title = "ignored")
        assertEquals(emptyList(), storage.listSummaries())
    }

    @Test
    fun saveAndLoadRoundTripsConversationWithMessages() = runTest {
        val conv = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000001"),
            title = "hello",
            userText = "hi",
        )
        storage.saveConversation(conv)

        val loaded = storage.loadConversation(conv.id)
        assertNotNull(loaded)
        assertEquals(conv.id, loaded.id)
        assertEquals("hello", loaded.title)
        assertEquals(1, loaded.messageNodes.size)
        // 通过 UIMessage.toText() 校验文本内容，避免直接依赖 UIMessagePart 抽象——
        // 后者在 commonTest sourceSet 解析不可靠（api 透传链在该 sourceSet 上不稳）。
        assertEquals("hi", loaded.currentMessages.first().toText())
    }

    @Test
    fun loadUsesDefaultDispatcherAndReusesUnchangedDecodedSnapshot() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000008")
        val conversation = sampleConversation(id = id, title = "cached")
        storage.saveConversation(conversation)
        // The writing instance keeps what it wrote cached; a fresh instance must decode.
        storage = JsonConversationStorage(tempDir)

        var decodeCount = 0
        var decodeThread: Thread? = null
        storage.beforeConversationDecodeForTesting = {
            decodeCount += 1
            decodeThread = Thread.currentThread()
        }
        val callerThread = Thread.currentThread()

        val first = storage.loadConversation(id)
        assertNotNull(first)
        val resolvedDecodeThread = assertNotNull(decodeThread)
        assertNotEquals(
            callerThread.threadId(),
            resolvedDecodeThread.threadId(),
            "会话文件读取和 JSON 解码必须离开调用方线程",
        )

        val second = storage.loadConversation(id)
        assertSame(first, second, "文件指纹未变化时应复用已解码的完整会话")
        assertEquals(1, decodeCount, "稳定文件不应重复 JSON 解码")

        tempDir.child("${id}.json").writeText(
            JsonInstant.encodeToString(conversation.copy(title = "changed externally"))
        )

        val changed = storage.loadConversation(id)
        assertNotNull(changed)
        assertEquals("changed externally", changed.title)
        assertEquals(2, decodeCount, "外部文件指纹变化后必须重新解码")
    }

    @Test
    fun snapshotCacheUsesFourSlotsAndPromotesRecentlyLoadedEntries() = runTest {
        val conversations = List(5) { sampleConversation(id = Uuid.random()) }
        conversations.take(4).forEach { storage.saveConversation(it) }
        var decodes = 0
        storage.beforeConversationDecodeForTesting = { decodes++ }
        storage.loadConversation(conversations[0].id)
        storage.saveConversation(conversations[4])
        for (index in listOf(0, 2, 3, 4)) storage.loadConversation(conversations[index].id)
        assertEquals(0, decodes)
        storage.loadConversation(conversations[1].id)
        assertEquals(1, decodes)
        storage.clearMemoryCache()
        storage.loadConversation(conversations[1].id)
        assertEquals(2, decodes)
    }

    @Test
    fun cacheEvictsByPayloadBytesBeforeReachingItsCountLimit() = runTest {
        val conversations = List(3) {
            sampleConversation(id = Uuid.random(), userText = "x".repeat(5 * 1024 * 1024))
        }
        conversations.forEach { storage.saveConversation(it) }
        var decodes = 0
        storage.beforeConversationDecodeForTesting = { decodes++ }
        storage.loadConversation(conversations[1].id)
        storage.loadConversation(conversations[2].id)
        assertEquals(0, decodes)
        storage.loadConversation(conversations[0].id)
        assertEquals(1, decodes, "Three 10 MiB UTF-16 payloads exceed the 24 MiB budget")
    }

    @Test
    fun aSingleEntryOverBudgetStaysCachedForTheNextSave() = runTest {
        val large = sampleConversation(id = Uuid.random(), userText = "x".repeat(13 * 1024 * 1024))
        storage.saveConversation(large)
        var decodes = 0
        storage.beforeConversationDecodeForTesting = { decodes++ }
        storage.loadConversation(large.id)
        storage.saveConversation(large)
        assertEquals(0, decodes)
    }

    @Test
    fun reconciliationAndWritesByAnotherOwnerRefreshTheWarmIndex() = runTest {
        val first = sampleConversation(id = Uuid.random(), title = "first")
        storage.saveConversation(first)
        val other = JsonConversationStorage(tempDir)
        assertEquals(listOf(first.toSummary()), other.listSummaries())
        val second = sampleConversation(id = Uuid.random(), title = "second")
        storage.saveConversation(second)
        other.updateMetadata(first.id, title = "renamed", isPinned = true)
        assertEquals(listOf("renamed", "second"), storage.listSummaries().map { it.title })
        val reads = storage.listSummaries()
        assertSame(reads, storage.listSummaries())
        other.deleteConversation(second.id)
        assertEquals(listOf("renamed"), storage.listSummaries().map { it.title })
    }

    @Test
    fun firstListingCanRecoverInterruptedWritesOnceForSynchronousStartupConsumers() = runTest {
        val conversation = sampleConversation(id = Uuid.random(), title = "recovered")
        storage.saveConversation(conversation)
        tempDir.child("index.json").writeText("[]")
        val reopened = JsonConversationStorage(tempDir, reconcileOnFirstList = true)
        assertEquals(listOf(conversation.toSummary()), reopened.listSummaries())
        assertTrue(tempDir.child("${conversation.id}.json").delete())
        assertEquals(listOf(conversation.toSummary()), reopened.listSummaries())
        assertTrue(reopened.reconcileIndex())
        assertTrue(reopened.listSummaries().isEmpty())
    }

    @Test
    fun derivedIndexWriteFailureDoesNotFailCanonicalConversationSave() = runTest {
        tempDir.child("index.json").mkdirs()
        val conversation = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000007"),
            title = "canonical",
            userText = "persisted despite index failure",
        )

        storage.saveConversation(conversation)

        val loaded = storage.loadConversation(conversation.id)
        assertNotNull(loaded)
        assertEquals("persisted despite index failure", loaded.currentMessages.single().toText())
    }

    @Test
    fun reconcileRecoversConcurrentCanonicalSaveAfterIndexWriteFailure() = runTest {
        val conversation = sampleConversation(id = Uuid.random(), title = "saved during scan")
        val index = tempDir.child("index.json")
        storage.beforeReconcileMergeForTesting = {
            assertTrue(index.mkdirs())
            storage.saveConversation(conversation)
            assertTrue(index.delete())
        }

        assertTrue(storage.reconcileIndex())
        assertEquals(listOf(conversation.toSummary()), storage.listSummaries())
    }

    @Test
    fun failedDerivedWriteCannotResurrectAnOldIndexAfterMemoryPressure() = runTest {
        val original = sampleConversation(id = Uuid.random())
        val added = sampleConversation(id = Uuid.random())
        storage.saveConversation(original)
        val index = tempDir.child("index.json")
        val stale = index.readText()!!
        assertTrue(index.delete())
        assertTrue(index.mkdirs())
        val blocker = index.child("keep")
        blocker.writeText("A nonempty directory blocks both atomic and fallback replacement")
        storage.saveConversation(added)
        assertTrue(blocker.delete(), "the failed write must leave the obstruction intact")
        assertTrue(index.delete())
        index.writeText(stale)
        storage.clearMemoryCache()

        val expected = setOf(original.id, added.id)
        assertEquals(expected, storage.listSummaries().map { it.id }.toSet())
        assertEquals(expected, JsonConversationStorage(tempDir).listSummaries().map { it.id }.toSet())
    }

    @Test
    fun bulkImportValidatesTheWholeBatchBeforeWritingAnyConversation() = runTest {
        val existingId = Uuid.parse("00000000-0000-0000-0000-000000000003")
        val importId = Uuid.parse("00000000-0000-0000-0000-000000000004")
        storage.saveConversation(sampleConversation(id = existingId, title = "existing"))
        val validImport = JsonInstant.encodeToString(
            sampleConversation(id = importId, title = "must not be written")
        )

        val failure = runCatching {
            storage.importConversations(listOf(validImport, "{ broken"))
        }.exceptionOrNull()

        assertTrue(failure is ConversationStorageException)
        assertNull(storage.loadConversation(importId))
        assertEquals("existing", storage.loadConversation(existingId)?.title)
        assertEquals(setOf(existingId), storage.listSummaries().mapTo(mutableSetOf()) { it.id })
    }

    @Test
    fun bulkImportBlockedDestinationPreservesEarlierConversationAndIndex() = runTest {
        val existingId = Uuid.parse("00000000-0000-0000-0000-000000000063")
        val blockedId = Uuid.parse("00000000-0000-0000-0000-000000000064")
        val unrelatedId = Uuid.parse("00000000-0000-0000-0000-000000000065")
        storage.saveConversation(sampleConversation(id = existingId, title = "original"))
        storage.saveConversation(sampleConversation(id = unrelatedId, title = "unrelated"))
        storage.loadConversation(existingId)
        storage.listSummaries()
        val originalText = tempDir.child("${existingId}.json").readText()
        val originalIndex = tempDir.child("index.json").readText()
        val blocked = File(tempDir.child("${blockedId}.json").path)
        assertTrue(blocked.mkdir())
        File(blocked, "keep.txt").writeText("must survive")

        val failure = runCatching {
            storage.importConversations(listOf(
                JsonInstant.encodeToString(sampleConversation(id = existingId, title = "replacement")),
                JsonInstant.encodeToString(sampleConversation(id = blockedId, title = "blocked")),
            ))
        }.exceptionOrNull()

        assertNotNull(failure)
        assertEquals(originalText, tempDir.child("${existingId}.json").readText())
        assertEquals(originalIndex, tempDir.child("index.json").readText())
        assertEquals("original", storage.loadConversation(existingId)?.title)
        assertEquals("unrelated", storage.loadConversation(unrelatedId)?.title)
        assertEquals("must survive", File(blocked, "keep.txt").readText())
        assertEquals(setOf(existingId, unrelatedId), storage.listSummaries().mapTo(mutableSetOf()) { it.id })
        assertTrue(File(tempDir.path).listFiles().orEmpty().none {
            it.extension == "import" || it.extension == "backup"
        })
    }

    @Test
    fun bulkImportCommitFailureRestoresReplacementsAndRemovesNewEntries() = runTest {
        val existingId = Uuid.parse("00000000-0000-0000-0000-000000000066")
        val newId = Uuid.parse("00000000-0000-0000-0000-000000000067")
        val failingId = Uuid.parse("00000000-0000-0000-0000-000000000068")
        val unrelatedId = Uuid.parse("00000000-0000-0000-0000-000000000069")
        storage.saveConversation(sampleConversation(id = existingId, title = "original", userText = "old message"))
        storage.saveConversation(sampleConversation(id = failingId, title = "not replaced"))
        storage.saveConversation(sampleConversation(id = unrelatedId, title = "unrelated"))
        storage.loadConversation(existingId)
        storage.listSummaries()
        val originalText = tempDir.child("${existingId}.json").readText()
        val originalIndex = tempDir.child("index.json").readText()
        storage.beforeImportCommitForTesting = { index ->
            if (index == 2) throw java.io.IOException("injected commit failure")
        }

        val failure = runCatching {
            storage.importConversations(listOf(
                JsonInstant.encodeToString(sampleConversation(id = existingId, title = "replacement")),
                JsonInstant.encodeToString(sampleConversation(id = newId, title = "new")),
                JsonInstant.encodeToString(sampleConversation(id = failingId, title = "never committed")),
            ))
        }.exceptionOrNull()

        assertTrue(failure is ConversationStorageException)
        assertEquals(originalText, tempDir.child("${existingId}.json").readText())
        assertEquals(originalIndex, tempDir.child("index.json").readText())
        assertEquals("original", storage.loadConversation(existingId)?.title)
        assertEquals("old message", storage.loadConversation(existingId)?.currentMessages?.single()?.toText())
        assertFalse(tempDir.child("${newId}.json").exists())
        assertNull(storage.loadConversation(newId))
        assertEquals("not replaced", storage.loadConversation(failingId)?.title)
        assertEquals("unrelated", storage.loadConversation(unrelatedId)?.title)
        assertEquals(setOf(existingId, failingId, unrelatedId), storage.listSummaries().mapTo(mutableSetOf()) { it.id })
        assertTrue(File(tempDir.path).listFiles().orEmpty().none {
            it.extension == "import" || it.extension == "backup"
        })
    }

    @Test
    fun bulkImportIndexWriteFailureStillReportsSuccessfulCanonicalImport() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000070")
        tempDir.child("index.json").mkdirs()

        storage.importConversations(listOf(
            JsonInstant.encodeToString(sampleConversation(id = id, title = "imported"))
        ))

        assertEquals("imported", storage.loadConversation(id)?.title)
        assertEquals("imported", storage.listSummaries().single().title)
        assertTrue(tempDir.child("index.json").delete())
        assertEquals("imported", storage.listSummaries().single().title)
    }

    @Test
    fun missingIndexRebuildWriteFailureStillReturnsCanonicalSummaries() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000072")
        tempDir.child("${id}.json").writeText(
            JsonInstant.encodeToString(sampleConversation(id = id, title = "canonical"))
        )
        tempDir.child("index.json").mkdirs()

        assertEquals("canonical", storage.listSummaries().single().title)
        assertEquals("canonical", storage.listSummaries().single().title)
        assertEquals("canonical", storage.loadConversation(id)?.title)
    }

    @Test
    fun bulkImportDuplicateIdsUseTheLastPayloadAndInvalidateCachedSnapshot() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000071")
        storage.saveConversation(sampleConversation(id = id, title = "original"))
        storage.loadConversation(id)
        storage.listSummaries()

        storage.importConversations(listOf(
            JsonInstant.encodeToString(sampleConversation(id = id, title = "first")),
            JsonInstant.encodeToString(sampleConversation(id = id, title = "last", userText = "last message")),
        ))

        assertEquals("last", storage.loadConversation(id)?.title)
        assertEquals("last message", storage.loadConversation(id)?.currentMessages?.single()?.toText())
        assertEquals("last", storage.listSummaries().single().title)
        assertTrue(File(tempDir.path).listFiles().orEmpty().none {
            it.extension == "import" || it.extension == "backup"
        })
    }

    @Test
    fun bulkImportOverwritesMatchingEntriesAndPreservesTheRestOfTheDataset() = runTest {
        val overwrittenId = Uuid.parse("00000000-0000-0000-0000-000000000005")
        val preservedId = Uuid.parse("00000000-0000-0000-0000-000000000006")
        storage.saveConversation(
            sampleConversation(id = overwrittenId, title = "local title", userText = "local message")
        )
        assertNotNull(storage.loadConversation(overwrittenId))
        storage.saveConversation(
            sampleConversation(id = preservedId, title = "preserved", userText = "preserved message")
        )
        val backupConversation = sampleConversation(
            id = overwrittenId,
            title = "backup title",
            userText = "backup message",
            isPinned = true,
        )

        storage.importConversations(listOf(JsonInstant.encodeToString(backupConversation)))

        val overwritten = storage.loadConversation(overwrittenId)
        assertNotNull(overwritten)
        assertEquals("backup title", overwritten.title)
        assertEquals("backup message", overwritten.currentMessages.single().toText())
        assertTrue(overwritten.isPinned)
        assertEquals("preserved", storage.loadConversation(preservedId)?.title)
        assertEquals(
            setOf(overwrittenId, preservedId),
            storage.listSummaries().mapTo(mutableSetOf()) { it.id },
        )
    }

    @Test
    fun saveAppearsInSummariesWithDerivedFields() = runTest {
        val conv = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000002"),
            title = "list test",
            userText = "anything",
            isPinned = true,
        )
        storage.saveConversation(conv)

        val summaries = storage.listSummaries()
        assertEquals(1, summaries.size)
        val s = summaries.first()
        assertEquals(conv.id, s.id)
        assertEquals("list test", s.title)
        assertTrue(s.isPinned)
        assertEquals(1, s.messageCount)
    }

    @Test
    fun summaryListingOnlyDecodesFilesWhoseVersionChanged() = runTest {
        val idA = Uuid.parse("00000000-0000-0000-0000-000000000014")
        val idB = Uuid.parse("00000000-0000-0000-0000-000000000015")
        storage.saveConversation(sampleConversation(id = idA, title = "A"))
        storage.saveConversation(sampleConversation(id = idB, title = "B"))

        storage.reconcileIndex()
        var decodeCount = 0
        storage.beforeSummaryDecodeForTesting = { decodeCount += 1 }
        assertEquals(2, storage.listSummaries().size)
        assertFalse(storage.reconcileIndex())
        assertEquals(0, decodeCount, "未变化的会话文件不应再次解码")

        tempDir.child("${idA}.json").writeText(
            JsonInstant.encodeToString(sampleConversation(id = idA, title = "A changed"))
        )

        assertEquals("A", storage.listSummaries().single { it.id == idA }.title)
        assertTrue(storage.reconcileIndex())
        val summaries = storage.listSummaries()
        assertEquals(1, decodeCount, "只修改一个会话时只应重新解码一个文件")
        assertEquals("A changed", summaries.single { it.id == idA }.title)
    }

    @Test
    fun coldSummaryCacheDetectsExternalChangesAndIgnoresMetadataFiles() = runTest {
        val changed = sampleConversation(id = Uuid.random(), title = "before")
        val removed = sampleConversation(id = Uuid.random())
        val retained = sampleConversation(id = Uuid.random(), title = "retained")
        listOf(changed, removed, retained).forEach { storage.saveConversation(it) }
        storage.reconcileIndex()

        val file = File(tempDir.child("${changed.id}.json").path)
        val modified = Files.getLastModifiedTime(file.toPath())
        val originalSize = file.length()
        file.writeText(JsonInstant.encodeToString(changed.copy(title = "edited")))
        Files.setLastModifiedTime(file.toPath(), modified)
        assertEquals(originalSize, file.length(), "同大小和 mtime 也必须识别变化")
        tempDir.child("${removed.id}.json").delete()
        val added = sampleConversation(id = Uuid.random(), title = "added")
        tempDir.child("${added.id}.json").writeText(JsonInstant.encodeToString(added))
        tempDir.child("conversation-recaps.json").writeText("{\"recaps\":\"${"x".repeat(100_000)}\"}")

        val reopened = JsonConversationStorage(tempDir)
        var decoded = 0
        reopened.beforeSummaryDecodeForTesting = { decoded++ }
        assertEquals(setOf(changed.id, removed.id, retained.id), reopened.listSummaries().map { it.id }.toSet())
        assertTrue(reopened.reconcileIndex())
        val summaries = reopened.listSummaries()
        assertEquals(setOf("edited", "retained", "added"), summaries.map { it.title }.toSet())
        assertEquals(2, decoded, "只读变化及新增的正文，不读未变会话和旁路元数据")
        assertEquals(summaries.toSet(), JsonInstant.decodeFromString<List<ConversationSummary>>(
            tempDir.child("index.json").readText()!!,
        ).toSet())
        assertEquals(summaries, JsonConversationStorage(tempDir).listSummaries())
    }

    @Test
    fun corruptOrUnwritablePersistentCacheStillLoadsCanonicalConversations() = runTest {
        val conversation = sampleConversation(id = Uuid.random(), title = "canonical")
        storage.saveConversation(conversation)
        storage.listSummaries()
        val cacheFile = tempDir.child("summary-cache-v1.cache")
        cacheFile.writeText("{ broken")
        tempDir.child("index.json").writeText("{ broken")

        assertEquals(listOf(conversation.toSummary()), JsonConversationStorage(tempDir).listSummaries())
        cacheFile.delete()
        cacheFile.mkdirs()
        val reopened = JsonConversationStorage(tempDir)
        assertEquals(listOf(conversation.toSummary()), reopened.listSummaries())
        reopened.updateMetadata(conversation.id, title = "renamed", isPinned = true)
        val afterRestart = JsonConversationStorage(tempDir).listSummaries().single()
        assertEquals("renamed", afterRestart.title)
        assertTrue(afterRestart.isPinned)
        assertEquals(conversation.currentMessages, reopened.loadConversation(conversation.id)?.currentMessages)
    }

    @Test
    fun imageGenerationSummaryTracksSelectedAssistantToolAcrossSavesAndRestarts() = runTest {
        val imageTool = UIMessagePart.Tool(toolCallId = "image-1", toolName = "generate_image", input = "{}")
        val ordinary = UIMessage.assistant("plain answer")
        val imageMessage = ordinary.copy(parts = listOf(imageTool))
        val conversation = sampleConversation(id = Uuid.random()).copy(
            messageNodes = listOf(MessageNode(messages = listOf(ordinary, imageMessage), selectIndex = 0)),
        )
        storage.saveConversation(conversation)
        assertFalse(storage.listSummaries().single().hasImageGenerationTool)
        val selectedImage = conversation.copy(
            messageNodes = listOf(conversation.messageNodes.single().copy(selectIndex = 1)),
        )
        storage.saveConversation(selectedImage)
        assertTrue(JsonConversationStorage(tempDir).listSummaries().single().hasImageGenerationTool)

        storage.saveConversation(conversation.copy(
            messageNodes = listOf(MessageNode(messages = listOf(imageMessage.copy(role = MessageRole.USER)))),
        ))
        assertFalse(JsonConversationStorage(tempDir).listSummaries().single().hasImageGenerationTool)
        storage.importConversations(listOf(JsonInstant.encodeToString(selectedImage)))
        assertTrue(JsonConversationStorage(tempDir).listSummaries().single().hasImageGenerationTool)
    }

    @Test
    fun summariesAreOrderedPinnedFirstThenUpdateAtDesc() = runTest {
        val olderPinned = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000010"),
            title = "older pinned",
            isPinned = true,
        ).copy(updateAt = Instant.parse("2024-01-01T00:00:00Z"))
        val newerPinned = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000011"),
            title = "newer pinned",
            isPinned = true,
        ).copy(updateAt = Instant.parse("2024-02-01T00:00:00Z"))
        val newestUnpinned = sampleConversation(
            id = Uuid.parse("00000000-0000-0000-0000-000000000012"),
            title = "newest unpinned",
            isPinned = false,
        ).copy(updateAt = Instant.parse("2024-03-01T00:00:00Z"))

        storage.saveConversation(newerPinned)
        storage.saveConversation(newestUnpinned)
        storage.saveConversation(olderPinned)

        val order = storage.listSummaries().map { it.title }
        assertEquals(listOf("newer pinned", "older pinned", "newest unpinned"), order)
    }

    @Test
    fun deleteRemovesConversationAndIndexEntry() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000030")
        storage.saveConversation(sampleConversation(id = id, title = "to delete"))
        assertEquals(1, storage.listSummaries().size)
        assertNotNull(storage.loadConversation(id))

        storage.deleteConversation(id)
        assertNull(storage.loadConversation(id))
        assertEquals(0, storage.listSummaries().size)
    }

    @Test
    fun updateMetadataChangesTitleAndPinWithoutTouchingMessages() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000040")
        storage.saveConversation(
            sampleConversation(id = id, title = "orig", userText = "kept", isPinned = false)
        )
        assertNotNull(storage.loadConversation(id))

        storage.updateMetadata(id, title = "renamed", isPinned = true)

        val loaded = storage.loadConversation(id)
        assertNotNull(loaded)
        assertEquals("renamed", loaded.title)
        assertTrue(loaded.isPinned)
        assertEquals(1, loaded.messageNodes.size, "消息节点不应被 metadata 更新改动")

        storage.updateMetadata(id)
        val unchanged = storage.loadConversation(id)
        assertNotNull(unchanged)
        assertEquals("renamed", unchanged.title, "null metadata 参数应保留原值")
        assertTrue(unchanged.isPinned)
        assertEquals("kept", unchanged.currentMessages.single().toText())
    }

    @Test
    fun conditionalTitleUpdateDoesNotOverwriteNewerTitle() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000044")
        storage.saveConversation(
            sampleConversation(id = id, title = "generated baseline")
        )
        storage.updateMetadata(id, title = "user title")

        val didUpdate = storage.updateTitleIfCurrentTitleMatches(
            id = id,
            title = "late generated title",
            expectedTitle = "generated baseline",
        )

        assertFalse(didUpdate)
        assertEquals("user title", storage.loadConversation(id)?.title)
    }

    @Test
    fun saveConversationMessageWritePreservesExistingMetadataOwnerFields() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000043")
        storage.saveConversation(
            sampleConversation(
                id = id,
                title = "orig",
                userText = "old message",
                isPinned = false,
                chatSuggestions = listOf("kept suggestion"),
                autoApproveToolCalls = true,
            )
        )
        storage.updateMetadata(id, title = "renamed", isPinned = true)
        assertNotNull(storage.loadConversation(id))

        val persisted = storage.saveConversation(
            sampleConversation(
                id = id,
                title = "stale title",
                userText = "new message",
                isPinned = false,
                chatSuggestions = listOf("stale suggestion"),
                autoApproveToolCalls = false,
            )
        )

        val loaded = storage.loadConversation(id)
        assertNotNull(loaded)
        assertEquals(1, storage.listSummaries().size, "同 id 消息写入必须是 upsert")
        assertEquals("new message", loaded.currentMessages.first().toText())
        assertEquals("renamed", loaded.title, "message 写入不得反向覆盖 metadata owner 的标题")
        assertTrue(loaded.isPinned, "message 写入不得反向覆盖 metadata owner 的置顶状态")
        assertEquals(
            listOf("kept suggestion"),
            loaded.chatSuggestions,
            "message 写入不得反向覆盖非消息 owner 的建议状态"
        )
        assertTrue(loaded.autoApproveToolCalls, "message 写入不得反向覆盖工具审批 owner 状态")
        assertEquals("renamed", persisted.title, "save 返回值必须包含 metadata owner 的标题")
        assertTrue(persisted.isPinned, "save 返回值必须包含 metadata owner 的置顶状态")
        assertEquals(listOf("kept suggestion"), persisted.chatSuggestions)
        assertTrue(persisted.autoApproveToolCalls)
    }

    @Test
    fun updateMetadataSerializesAgainstConcurrentSaveWithoutOverwritingMessages() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000042")
        storage.saveConversation(
            sampleConversation(id = id, title = "orig", userText = "old message", isPinned = false)
        )

        val metadataSaveReached = CompletableDeferred<Unit>()
        val releaseMetadataSave = CompletableDeferred<Unit>()
        storage.beforeUpdateMetadataSaveForTesting = {
            metadataSaveReached.complete(Unit)
            releaseMetadataSave.await()
        }

        val renameTask = async {
            storage.updateMetadata(id, title = "renamed", isPinned = true)
        }
        metadataSaveReached.await()

        var concurrentSaveCompleted = false
        val saveTask = async {
            storage.saveConversation(
                sampleConversation(id = id, title = "new save", userText = "new message", isPinned = false)
            )
            concurrentSaveCompleted = true
        }

        withTimeoutOrNull(100) {
            saveTask.await()
        }
        assertFalse(
            concurrentSaveCompleted,
            "metadata 的读改写窗口内不应允许完整 save 穿插，否则旧 metadata 快照会覆盖新消息"
        )

        releaseMetadataSave.complete(Unit)
        renameTask.await()
        saveTask.await()
        storage.beforeUpdateMetadataSaveForTesting = null

        val loaded = storage.loadConversation(id)
        assertNotNull(loaded)
        assertEquals("new message", loaded.currentMessages.first().toText())
        assertEquals("renamed", loaded.title)
        assertTrue(loaded.isPinned)
    }

    @Test
    fun indexCorruptionIsRebuiltFromConversationFiles() = runTest {
        // 保存两条，再人为破坏 index.json。
        val idA = Uuid.parse("00000000-0000-0000-0000-000000000050")
        val idB = Uuid.parse("00000000-0000-0000-0000-000000000051")
        storage.saveConversation(sampleConversation(id = idA, title = "A"))
        storage.saveConversation(sampleConversation(id = idB, title = "B"))
        assertTrue(tempDir.child("index.json").exists())

        // 破坏 index。
        tempDir.child("index.json").writeText("{ this is not valid json")

        // listSummaries 必须能从 {id}.json 重建，而不是崩溃或返回空。
        val rebuilt = storage.listSummaries()
        assertEquals(2, rebuilt.size)
        val titles = rebuilt.map { it.title }.sorted()
        assertEquals(listOf("A", "B"), titles)
    }

    @Test
    fun validIndexRefreshesStaleSummaryForTheSameConversationId() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000055")
        val conversation = sampleConversation(id = id, title = "cached title")
        storage.saveConversation(conversation)
        assertEquals("cached title", storage.listSummaries().single().title)
        val file = File(tempDir.child("${id}.json").path)
        val modified = Files.getLastModifiedTime(file.toPath())
        val size = file.length()
        // 原地等长改写并恢复 mtime，仍必须识别外部内容变化。
        file.writeText(
            JsonInstant.encodeToString(conversation.copy(title = "edited title"))
        )
        Files.setLastModifiedTime(file.toPath(), modified)
        assertEquals(size, file.length())

        assertEquals("cached title", storage.listSummaries().single().title)
        assertTrue(storage.reconcileIndex())
        val summaries = storage.listSummaries()
        val persistedIndex = JsonInstant.decodeFromString<List<ConversationSummary>>(
            tempDir.child("index.json").readText()!!
        )

        assertEquals("edited title", summaries.single().title)
        assertEquals("edited title", persistedIndex.single().title)
    }

    @Test
    fun validIndexPersistsRepairWhenStaleAndOrphanEntriesHaveEqualCounts() = runTest {
        val retainedId = Uuid.parse("00000000-0000-0000-0000-000000000056")
        val staleId = Uuid.parse("00000000-0000-0000-0000-000000000057")
        val orphanId = Uuid.parse("00000000-0000-0000-0000-000000000058")
        storage.saveConversation(sampleConversation(id = retainedId, title = "retained"))
        storage.saveConversation(sampleConversation(id = staleId, title = "stale"))
        storage.listSummaries()
        assertTrue(tempDir.child("${staleId}.json").delete())
        tempDir.child("${orphanId}.json").writeText(
            JsonInstant.encodeToString(sampleConversation(id = orphanId, title = "orphan"))
        )

        assertEquals(setOf(retainedId, staleId), storage.listSummaries().map { it.id }.toSet())
        assertTrue(storage.reconcileIndex())
        assertEquals(
            setOf(retainedId, orphanId),
            storage.listSummaries().mapTo(mutableSetOf()) { it.id },
        )
        val persistedIndex = JsonInstant.decodeFromString<List<ConversationSummary>>(
            tempDir.child("index.json").readText()!!
        )
        assertEquals(setOf(retainedId, orphanId), persistedIndex.mapTo(mutableSetOf()) { it.id })
    }

    @Test
    fun loadSkipsCorruptConversationFileGracefully() = runTest {
        val id = Uuid.parse("00000000-0000-0000-0000-000000000060")
        storage.saveConversation(sampleConversation(id = id, title = "real"))
        // 人为破坏 {id}.json。
        tempDir.child("${id}.json").writeText("{ broken")

        assertNull(storage.loadConversation(id), "损坏文件应返回 null，不抛异常")
    }

    @Test
    fun atomicWriteReplacesContentWithoutLeakingTempFiles() = runTest {
        val file = tempDir.child("atomic.json")

        file.writeText("first")
        file.writeText("second")

        assertEquals("second", file.readText())
        val tempFiles = File(tempDir.path).listFiles { candidate ->
            candidate.name.startsWith("atomic.json") && candidate.name.endsWith(".tmp")
        }.orEmpty()
        assertTrue(tempFiles.isEmpty(), "atomic write tmp files must be cleaned up")
    }

    /**
     * P3+ 风险拦截（Surface A / 跨端 actual 行为分叉）：
     *
     * `ConversationFile.delete()` 的 KDoc 契约（ConversationFile.kt:23-26）是
     * "删除。不存在返回 false"。jvmMain actual = `File.delete()`，iOS actual =
     * `NSFileManager.removeItemAtPath`。两者对**不存在的路径**返回值一致（false），
     * 但对**非空目录**语义分叉：
     *   - JVM `File.delete()` 在非空目录上返回 false（不抛、不递归删）
     *   - iOS `removeItemAtPath` 会递归删除整个目录树并返回 true
     *
     * 本测试钉死 JVM 侧契约：删除一个**不存在**的文件必须返回 false。
     * 它是跨端一致性回归网的一部分——若未来 iOS actual 被改成"不存在返回 true"
     * 或 JVM actual 被改成"不存在返回 true"，与 KDoc 契约矛盾，本测试会失败。
     *
     * 注意：仅靠 jvmTest 无法直接断言 iOS actual 的行为（需 iosSimulatorArm64Test），
     * 但本测试至少保证 JVM 不偏离 KDoc 契约——这是跨端对齐的基线。
     */
    @Test
    fun deleteNonExistentFileReturnsFalsePerContract() {
        val ghost = tempDir.child("does-not-exist.json")
        assertFalse(ghost.exists(), "前置条件：文件确实不存在")
        // KDoc 契约：不存在返回 false。若 JVM actual 改成返回 true，此断言失败。
        assertFalse(ghost.delete(), "delete() 在不存在的路径上必须返回 false（见 ConversationFile.kt:25 契约）")
    }

    /**
     * 钉死「删除已存在的普通文件返回 true」契约——防止任何一端把 delete() 改成
     * 永远返回 false（静默吞删除），导致 JsonConversationStorage.deleteConversation()
     * (JsonConversationStorage.kt:71-75) 调用 delete() 后 removeFromIndex() 仍执行，
     * 造成 index 与文件不一致（文件还在但 index 里没了 → 幽灵会话）。
     */
    @Test
    fun deleteExistingFileReturnsTrueAndRemovesIt() {
        val f = tempDir.child("deletable.json")
        f.writeText("payload")
        assertTrue(f.exists())
        assertTrue(f.delete(), "delete() 删除已存在文件必须返回 true")
        assertFalse(f.exists(), "delete() 后文件必须不存在")
    }

    // ---- 构造助手 ----

    /**
     * 独立 round-trip ConversationSummary（不经过 storage 层），专门盯 Instant codec：
     * 若 kotlin.time.Instant 与 InstantSerializer(KSerializer<kotlinx.datetime.Instant>)
     * 之间出现对称编解码 bug，listSummaries 路径（自写自读）发现不了，只有独立编解码能抓到。
     * 用非默认 Instant 值，避免「巧合相等」掩盖问题。
     */
    @Test
    fun conversationSummaryRoundTripsThroughJsonWithExplicitInstant() {
        val fixedInstant = Instant.parse("2024-03-15T10:30:45.123Z")
        val original = ConversationSummary(
            id = Uuid.parse("11111111-2222-3333-4444-555555555555"),
            title = "summary codec probe",
            assistantId = app.amber.core.model.DEFAULT_ASSISTANT_ID,
            createAt = fixedInstant,
            updateAt = fixedInstant,
            isPinned = true,
            messageCount = 42,
        )

        val json = JsonInstant.encodeToString(original)
        val decoded = JsonInstant.decodeFromString<ConversationSummary>(json)

        assertEquals(original, decoded)
        // 显式断言 Instant 字段被正确编解码（ISO 字符串往返），而非仅靠 data class equals
        // ——equals 通过了就说明 codec 自洽，但分开写让失败信息更清晰。
        assertEquals(fixedInstant, decoded.createAt)
        assertEquals(fixedInstant, decoded.updateAt)
        assertEquals(42, decoded.messageCount)
        // JSON 中应出现 ISO 字符串形式，而非某种结构体/object——这是 InstantSerializer 的契约。
        assertTrue(json.contains("2024-03-15T10:30:45.123Z"), "Instant 必须序列化为 ISO 字符串: $json")
    }

    @Test
    fun reconcileIndexRunsLockFreeDuring261SessionScanAndPreservesConcurrentWrites() = runTest {
        val ids = List(261) { Uuid.random() }
        ids.forEachIndexed { idx, id ->
            storage.saveConversation(sampleConversation(id = id, title = "session-$idx", userText = "body-$idx"))
        }
        storage.flushSummaryCache()

        val reopened = JsonConversationStorage(tempDir)
        val scanEntered = CompletableDeferred<Unit>()
        val releaseScan = CompletableDeferred<Unit>()
        reopened.beforeReconcileScanForTesting = {
            scanEntered.complete(Unit)
            releaseScan.await()
        }

        withContext(Dispatchers.Default) {
            val reconcileTask = async(Dispatchers.IO) { reopened.reconcileIndex() }
            withTimeout(5_000) { scanEntered.await() }

            // While reconcileIndex is paused mid-scan, foreground loadConversation & saveConversation
            // must proceed immediately without blocking on operationMutex.
            val targetId = ids.first()
            val concurrentLoad = withTimeout(2_000) { reopened.loadConversation(targetId) }
            assertNotNull(concurrentLoad)
            assertEquals("session-0", concurrentLoad.title)

            val newId = Uuid.random()
            withTimeout(2_000) {
                reopened.updateMetadata(targetId, title = "concurrent-rename", isPinned = true)
                reopened.saveConversation(sampleConversation(id = newId, title = "concurrent-new"))
            }

            releaseScan.complete(Unit)
            withTimeout(10_000) { reconcileTask.await() }

            val summaries = reopened.listSummaries()
            assertEquals(262, summaries.size, "Concurrent creation must survive Phase 3 CAS merge")
            val targetSummary = summaries.single { it.id == targetId }
            assertEquals("concurrent-rename", targetSummary.title, "Concurrent rename must not be clobbered by stale scan")
            assertTrue(targetSummary.isPinned)
            assertEquals("concurrent-new", summaries.single { it.id == newId }.title)
        }
    }

    @Test
    fun saveHotUpdatesSummaryCacheSoColdRestartReconcileDecodesZeroFiles() = runTest {
        val ids = List(261) { Uuid.random() }
        ids.forEachIndexed { idx, id ->
            storage.saveConversation(sampleConversation(id = id, title = "warm-$idx", userText = "text-$idx"))
        }
        storage.flushSummaryCache()

        val reopened = JsonConversationStorage(tempDir)
        var decodeCount = 0
        reopened.beforeSummaryDecodeForTesting = { decodeCount += 1 }
        val reconcileNs = measureNanoTime {
            assertFalse(reopened.reconcileIndex())
        }
        assertEquals(0, decodeCount, "Cold restart after saves must hit summary-cache-v1.cache with 0 JSON decodes")
        assertEquals(261, reopened.listSummaries().size)
        println("W5_KMP_BENCH 261_sessions_cold_reconcile_ms=${"%.2f".format(reconcileNs / 1_000_000.0)} decodes=$decodeCount")
    }

    @Test
    fun lazyBlobHydrationLoads50LargeImageSessionWithoutDiskReadsAndRoundTripsSaves() = runTest {
        val lazyStorage = JsonConversationStorage(
            baseDir = tempDir,
            reconcileOnFirstList = false,
            lazyBlobHydration = true,
        )
        val id = Uuid.random()
        val dataUrls = List(50) { index ->
            "data:image/png;base64," + Base64.encode(Random(1000 + index).nextBytes(200_000))
        }
        val nodes = listOf(
            MessageNode.of(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("50 screenshots")))),
            MessageNode.of(
                UIMessage(
                    role = MessageRole.ASSISTANT,
                    parts = dataUrls.mapIndexed { idx, url ->
                        if (idx % 5 == 0) {
                            UIMessagePart.Image(url = url)
                        } else {
                            UIMessagePart.Tool(
                                toolCallId = "call-$idx",
                                toolName = "phone_screenshot",
                                input = "{}",
                                output = listOf(UIMessagePart.Text("step $idx"), UIMessagePart.Image(url = url)),
                            )
                        }
                    },
                ),
            ),
        )
        val saved = lazyStorage.saveConversation(
            Conversation(
                id = id,
                assistantId = app.amber.core.model.DEFAULT_ASSISTANT_ID,
                title = "50 large blobs",
                messageNodes = nodes,
            ),
        )
        val savedUrls = collectImageUrls(saved)
        assertEquals(50, savedUrls.size)
        assertTrue(savedUrls.all { it.startsWith("$BLOB_URL_SCHEME$id/") }, "Saved lazy conversation must hold qualified amber-blob refs")
        assertEquals(50, File(tempDir.path, "$id.blobs").listFiles()?.size)

        // Benchmark cold lazy load vs cold eager load on the exact same 50-blob session.
        val coldLazy = JsonConversationStorage(tempDir, reconcileOnFirstList = false, lazyBlobHydration = true)
        var loadedLazy: Conversation? = null
        val lazyNs = measureNanoTime {
            loadedLazy = coldLazy.loadConversation(id)
        }
        val coldEager = JsonConversationStorage(tempDir, reconcileOnFirstList = false, lazyBlobHydration = false)
        var loadedEager: Conversation? = null
        val eagerNs = measureNanoTime {
            loadedEager = coldEager.loadConversation(id)
        }

        val lazyConv = assertNotNull(loadedLazy)
        val eagerConv = assertNotNull(loadedEager)
        val lazyUrls = collectImageUrls(lazyConv)
        val eagerUrls = collectImageUrls(eagerConv)
        assertEquals(50, lazyUrls.size)
        assertTrue(lazyUrls.all { it.startsWith("$BLOB_URL_SCHEME$id/") })
        assertEquals(dataUrls, eagerUrls)

        val lazyMs = lazyNs / 1_000_000.0
        val eagerMs = eagerNs / 1_000_000.0
        println("W5_KMP_BENCH 50_large_blobs_load lazy_ms=${"%.2f".format(lazyMs)} eager_ms=${"%.2f".format(eagerMs)} speedup=${"%.1f".format(eagerMs / maxOf(lazyMs, 0.01))}x")

        // Re-saving a lazy-loaded conversation preserves canonical on-disk refs & blobs,
        // and removing one image prunes only that blob.
        val trimmedNodes = lazyConv.messageNodes.mapIndexed { idx, node ->
            if (idx == 1) {
                val msg = node.messages.single()
                node.copy(messages = listOf(msg.copy(parts = msg.parts.dropLast(1))))
            } else node
        }
        coldLazy.saveConversation(lazyConv.copy(messageNodes = trimmedNodes))
        assertEquals(49, File(tempDir.path, "$id.blobs").listFiles()?.size)
        val onDiskJson = File(tempDir.path, "$id.json").readText()
        assertFalse(onDiskJson.contains("$BLOB_URL_SCHEME$id/"), "On-disk JSON keeps canonical amber-blob://{sha256}.{ext} format")
        assertTrue(onDiskJson.contains(BLOB_URL_SCHEME))

        // Export still inlines all 49 blobs back to exact data URLs.
        val exported = inlineConversationBlobsForExport(File(tempDir.path, "$id.json").absolutePath, onDiskJson)
        assertFalse(exported.contains(BLOB_URL_SCHEME))
        assertEquals(dataUrls.dropLast(1), collectImageUrls(JsonInstant.decodeFromString(exported)))
    }

    private fun collectImageUrls(conversation: Conversation): List<String> {
        fun walk(part: UIMessagePart): List<String> = when (part) {
            is UIMessagePart.Image -> listOf(part.url)
            is UIMessagePart.Tool -> part.output.flatMap(::walk)
            else -> emptyList()
        }
        return conversation.messageNodes.flatMap { node -> node.messages.flatMap { it.parts.flatMap(::walk) } }
    }

    private fun sampleConversation(
        id: Uuid,
        title: String = "test",
        userText: String = "hello",
        isPinned: Boolean = false,
        chatSuggestions: List<String> = emptyList(),
        autoApproveToolCalls: Boolean = false,
    ): Conversation {
        // 用 UIMessage.companion.user 工厂构造，避免直接依赖 UIMessagePart 抽象——
        // 后者在 commonTest sourceSet 上解析不稳定（api 透传链对该 sourceSet 不保证可见）。
        val userMsg = UIMessage.user(prompt = userText)
        val node = MessageNode(messages = listOf(userMsg), selectIndex = 0)
        return Conversation(
            id = id,
            assistantId = app.amber.core.model.DEFAULT_ASSISTANT_ID,
            title = title,
            messageNodes = listOf(node),
            chatSuggestions = chatSuggestions,
            isPinned = isPinned,
            autoApproveToolCalls = autoApproveToolCalls,
        )
    }
}

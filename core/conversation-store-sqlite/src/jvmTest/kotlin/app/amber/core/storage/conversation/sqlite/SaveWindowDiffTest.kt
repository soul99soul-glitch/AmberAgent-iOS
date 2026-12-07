package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.ConversationStorageException
import app.amber.core.storage.conversation.JsonConversationStorage
import app.amber.core.storage.conversation.MISSING_BLOB_METADATA_KEY
import app.amber.core.storage.conversation.MISSING_BLOB_PLACEHOLDER_URL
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
import kotlin.uuid.Uuid

class SaveWindowDiffTest {

    private fun tempDir(prefix: String): File =
        Files.createTempDirectory(prefix).toFile()

    private fun makeMsg(role: MessageRole, text: String): UIMessage =
        UIMessage(role = role, parts = listOf(UIMessagePart.Text(text)))

    private fun makePngDataUrl(seed: Int): String {
        val bytes = ByteArray(24_000) { idx -> ((idx * 29 + seed * 11) and 0xFF).toByte() }
        return "data:image/png;base64,${Base64.encode(bytes)}"
    }

    @Test
    fun editingLastNodeOf2000NodeConversationWritesExactlyOneRow() = runTest {
        val dir = tempDir("sqlite-diff-2000")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val nodes = (0 until 2_000).map { i ->
                MessageNode.of(makeMsg(if (i % 2 == 0) MessageRole.USER else MessageRole.ASSISTANT, "turn-$i"))
            }
            val initial = Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, title = "Heavy", messageNodes = nodes)
            val savedWindow = storage.saveWindow(initial, windowStartSeq = Long.MIN_VALUE)
            assertEquals(2_000, savedWindow.totalNodeCount)

            val upsertedIds = mutableListOf<String>()
            storage.onMessageRowUpsertedForTesting = { nodeId -> upsertedIds += nodeId }

            // Modify ONLY the last node
            val lastNode = savedWindow.conversation.messageNodes.last()
            val editedLastNode = lastNode.copy(
                messages = listOf(
                    lastNode.currentMessage.copy(parts = listOf(UIMessagePart.Text("turn-1999-edited"))),
                ),
            )
            val updatedNodes = savedWindow.conversation.messageNodes.dropLast(1) + editedLastNode
            val nextWindow = storage.saveWindow(
                savedWindow.conversation.copy(messageNodes = updatedNodes),
                windowStartSeq = savedWindow.windowStartSeq,
            )

            assertEquals(2_000, nextWindow.totalNodeCount)
            assertEquals(listOf(lastNode.id.toString().lowercase()), upsertedIds)

            // Verify persisted content
            val loaded = storage.loadHotWindow(id, minTail = 1, hardCap = 1)!!
            assertEquals(
                "turn-1999-edited",
                (loaded.conversation.currentMessages.last().parts.first() as UIMessagePart.Text).text,
            )
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun saveWindowPreservesRowsBeforeWindowStartSeqAndRejectsStaleWindow() = runTest {
        val dir = tempDir("sqlite-window-guard")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val nodes = (0 until 100).map { i -> MessageNode.of(makeMsg(MessageRole.USER, "n-$i")) }
            storage.saveConversation(Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, messageNodes = nodes))

            // Load hot window of last 20 nodes (indices 80..99)
            val window = storage.loadHotWindow(id, minTail = 20, hardCap = 20)!!
            assertEquals(80L * 1024L, window.windowStartSeq)
            assertTrue(window.hasOlder)

            // Append 1 node and delete 1 node inside window
            val appended = MessageNode.of(makeMsg(MessageRole.ASSISTANT, "n-100"))
            val mutatedWindowNodes = window.conversation.messageNodes.drop(1) + appended
            val afterSave = storage.saveWindow(
                window.conversation.copy(messageNodes = mutatedWindowNodes),
                windowStartSeq = window.windowStartSeq,
            )
            assertEquals(100, afterSave.totalNodeCount)
            assertTrue(afterSave.hasOlder)

            // Verify all 80 pre-window nodes are completely intact
            val full = storage.loadConversation(id)!!
            assertEquals(100, full.messageNodes.size)
            assertEquals(nodes.take(80).map { it.id }, full.messageNodes.take(80).map { it.id })
            assertEquals(appended.id, full.messageNodes.last().id)

            // Stale window guard: passing a node whose stored seq < windowStartSeq MUST throw "stale window" and write nothing
            val staleNodes = listOf(nodes[5]) + afterSave.conversation.messageNodes
            val error = assertFailsWith<ConversationStorageException> {
                storage.saveWindow(
                    afterSave.conversation.copy(messageNodes = staleNodes),
                    windowStartSeq = afterSave.windowStartSeq,
                )
            }
            assertTrue(error.message?.contains("stale window") == true)

            // Confirm DB untouched after rejected stale write
            val afterReject = storage.loadConversation(id)!!
            assertEquals(100, afterReject.messageNodes.size)
            assertEquals(full.messageNodes.map { it.id }, afterReject.messageNodes.map { it.id })
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun renumberingUpdatesCachedEpisodeSeqs() = runTest {
        val dir = tempDir("sqlite-renumber")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val n0 = MessageNode.of(makeMsg(MessageRole.USER, "n0"))
            val n1 = MessageNode.of(makeMsg(MessageRole.ASSISTANT, "n1"))
            val n2 = MessageNode.of(makeMsg(MessageRole.USER, "n2"))
            val saved = storage.saveWindow(
                Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, messageNodes = listOf(n0, n1, n2)),
                windowStartSeq = Long.MIN_VALUE,
            )
            storage.insertEpisode(
                ConversationEpisodeRow(
                    conversationId = id,
                    episodeId = "ep_0001",
                    ordinal = 1,
                    startNodeId = n0.id,
                    endNodeId = n1.id,
                    startSeq = 0L,
                    endSeq = 1024L,
                    startMessageId = n0.currentMessage.id.toString(),
                    endMessageId = n1.currentMessage.id.toString(),
                    turnCount = 1,
                    startedAt = 10L,
                    sealedAt = 20L,
                    sealReason = "manualNewTopic",
                    title = "Ep1",
                    summary = "S1",
                    distillationStatus = "completed",
                ),
            )

            // Reorder nodes (n1 before n0) to force full-window renumbering
            storage.saveWindow(
                saved.conversation.copy(messageNodes = listOf(n2, n0, n1)),
                windowStartSeq = saved.windowStartSeq,
            )
            val episodes = storage.episodes(id)
            assertEquals(1, episodes.size)
            assertEquals(1024L, episodes[0].startSeq)
            assertEquals(2048L, episodes[0].endSeq)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun deletingMigratedImageFromSqliteKeepsFrozenJsonAttachmentReadable() = runTest {
        val dir = tempDir("sqlite-legacy-blob")
        val baseDir = ConversationFile(dir.absolutePath)
        val legacy = JsonConversationStorage(baseDir)
        val storage = SqliteConversationStorage(baseDir, lazyBlobHydration = false)
        try {
            val id = Uuid.random()
            val originalUrl = makePngDataUrl(8)
            val image = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(originalUrl))))
            legacy.saveConversation(Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, messageNodes = listOf(image)))
            val originalJson = File(dir, "$id.json").readText()
            val window = assertNotNull(storage.loadHotWindow(id))
            storage.saveWindow(window.conversation.copy(messageNodes = emptyList()), window.windowStartSeq)
            assertTrue(assertNotNull(storage.loadConversation(id)).messageNodes.isEmpty())
            assertEquals(originalJson, File(dir, "$id.json").readText())

            val afterPrune = assertNotNull(legacy.loadConversation(id))
            assertEquals(originalUrl, (afterPrune.currentMessages.single().parts.single() as UIMessagePart.Image).url)
            storage.deleteConversation(id)
            val restored = assertNotNull(JsonConversationStorage(baseDir).loadConversation(id))
            assertEquals(originalUrl, (restored.currentMessages.single().parts.single() as UIMessagePart.Image).url)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun blobPruningReclaimsUnreferencedBlobsRespectsPreWindowRefsAndSkipsWhenPlaceholderPresent() = runTest {
        val dir = tempDir("sqlite-blob-prune")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = false)
        try {
            val id = Uuid.random()
            val sharedUrl = makePngDataUrl(1)
            val uniqueUrl = makePngDataUrl(2)
            val keptUrl = makePngDataUrl(3)

            val n0 = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(sharedUrl))))
            val n1 = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(sharedUrl))))
            val n2 = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(uniqueUrl))))
            val n3 = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(keptUrl))))

            storage.saveConversation(Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, messageNodes = listOf(n0, n1, n2, n3)))
            val blobDir = File(dir, "$id.blobs")
            assertEquals(3, blobDir.listFiles()?.size)

            // Load tail window of 3 nodes (n1, n2, n3); n0 (with sharedUrl) is BEFORE windowStartSeq.
            val window = storage.loadHotWindow(id, minTail = 3, hardCap = 3)!!
            // Remove n1 (sharedUrl) and n2 (uniqueUrl) from window -> uniqueUrl must be pruned, sharedUrl must survive!
            val afterPrune = storage.saveWindow(
                window.conversation.copy(messageNodes = listOf(window.conversation.messageNodes.last())),
                windowStartSeq = window.windowStartSeq,
            )
            assertEquals(2, blobDir.listFiles()?.size)

            // Now corrupt keptUrl's blob on disk, reload so it becomes a placeholder, then drop n3 while placeholder present:
            // NO blobs may be deleted when any placeholder is present!
            val remainingBlobs = blobDir.listFiles()!!.sortedBy { it.name }
            assertEquals(2, remainingBlobs.size)
            // Corrupt one blob file to trigger placeholder on load
            remainingBlobs.forEach { it.writeBytes(byteArrayOf(0, 1, 2)) }
            val loadedWithPlaceholder = storage.loadHotWindow(id, minTail = 2, hardCap = 2)!!
            val placeholderNode = loadedWithPlaceholder.conversation.messageNodes.last()
            val placeholderImg = placeholderNode.currentMessage.parts.first() as UIMessagePart.Image
            assertEquals(MISSING_BLOB_PLACEHOLDER_URL, placeholderImg.url)
            assertNotNull(placeholderImg.metadata?.get(MISSING_BLOB_METADATA_KEY))

            // Save containing placeholder + deleting another node must NOT delete any blob file
            val extraUrl = makePngDataUrl(99)
            val extraNode = MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Image(extraUrl))))
            storage.saveWindow(
                loadedWithPlaceholder.conversation.copy(messageNodes = listOf(placeholderNode, extraNode)),
                windowStartSeq = loadedWithPlaceholder.windowStartSeq,
            )
            assertEquals(3, blobDir.listFiles()?.size)
            // Drop extraNode while placeholderNode is still present -> placeholder suppresses ALL pruning
            storage.saveWindow(
                loadedWithPlaceholder.conversation.copy(messageNodes = listOf(placeholderNode)),
                windowStartSeq = loadedWithPlaceholder.windowStartSeq,
            )
            assertEquals(3, blobDir.listFiles()?.size)
            assertFalse(afterPrune.conversation.messageNodes.isEmpty())
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }
}

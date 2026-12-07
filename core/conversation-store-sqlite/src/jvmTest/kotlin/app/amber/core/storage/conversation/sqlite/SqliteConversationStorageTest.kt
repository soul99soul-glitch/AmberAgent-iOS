package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.MISSING_BLOB_METADATA_KEY
import app.amber.core.storage.conversation.MISSING_BLOB_PLACEHOLDER_URL
import app.amber.core.storage.conversation.isMissingBlobPlaceholder
import kotlinx.coroutines.test.runTest
import java.io.File
import java.nio.file.Files
import kotlin.io.encoding.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Clock
import kotlin.time.Instant
import kotlin.uuid.Uuid

class SqliteConversationStorageTest {

    private fun tempDir(prefix: String): File =
        Files.createTempDirectory(prefix).toFile()

    private fun makePngDataUrl(seed: Int, byteSize: Int = 24_000): String {
        val bytes = ByteArray(byteSize) { idx -> ((idx * 31 + seed * 17) and 0xFF).toByte() }
        return "data:image/png;base64,${Base64.encode(bytes)}"
    }

    private fun makeMessage(role: MessageRole, text: String, id: Uuid = Uuid.random()): UIMessage =
        UIMessage(
            id = id,
            role = role,
            parts = listOf(UIMessagePart.Text(text)),
        )

    private fun makeConversation(
        id: Uuid = Uuid.random(),
        title: String = "Test Conv",
        nodes: List<MessageNode> = emptyList(),
        isPinned: Boolean = false,
        updateAt: Instant = Clock.System.now(),
    ): Conversation = Conversation(
        id = id,
        assistantId = DEFAULT_ASSISTANT_ID,
        title = title,
        messageNodes = nodes,
        isPinned = isPinned,
        createAt = updateAt,
        updateAt = updateAt,
    )

    @Test
    fun crudMetadataOwnerAndMemoryModeStateMachine() = runTest {
        val dir = tempDir("sqlite-crud")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = false)
        try {
            val id = Uuid.random()
            val t1 = Instant.fromEpochMilliseconds(1_700_000_000_000L)
            val conv = makeConversation(
                id = id,
                title = "Initial",
                nodes = listOf(MessageNode.of(makeMessage(MessageRole.USER, "hello"))),
                updateAt = t1,
            )
            storage.saveConversation(conv)

            // Update metadata via updateMetadata
            storage.updateMetadata(id, title = "Renamed", isPinned = true)
            assertTrue(storage.updateTitleIfCurrentTitleMatches(id, "Matched Rename", "Renamed"))
            assertFalse(storage.updateTitleIfCurrentTitleMatches(id, "Should Fail", "Renamed"))

            // Stale snapshot write must preserve metadata owner fields (title, isPinned, memoryMode)
            assertTrue(storage.updateMemoryMode(id, ConversationMemoryMode.POLLUTED))
            assertTrue(storage.updateMemoryMode(id, ConversationMemoryMode.POLLUTED)) // idempotent
            assertFalse(storage.updateMemoryMode(id, ConversationMemoryMode.DISABLED)) // POLLUTED -> DISABLED rejected

            val staleSnapshot = conv.copy(
                title = "Stale Title",
                isPinned = false,
                memoryMode = ConversationMemoryMode.ENABLED,
                messageNodes = conv.messageNodes + MessageNode.of(makeMessage(MessageRole.ASSISTANT, "reply")),
            )
            val persisted = storage.saveConversation(staleSnapshot)
            assertEquals("Matched Rename", persisted.title)
            assertTrue(persisted.isPinned)
            assertEquals(ConversationMemoryMode.POLLUTED, persisted.memoryMode)
            assertEquals(2, persisted.messageNodes.size)

            // Reset POLLUTED -> ENABLED allowed
            assertTrue(storage.updateMemoryMode(id, ConversationMemoryMode.ENABLED))
            val reloaded = storage.loadConversation(id)
            assertNotNull(reloaded)
            assertEquals(ConversationMemoryMode.ENABLED, reloaded.memoryMode)
            assertEquals(2, reloaded.messageNodes.size)

            // Summaries order & counts
            val summaries = storage.listSummaries()
            assertEquals(1, summaries.size)
            assertEquals(2, summaries[0].messageCount)
            assertTrue(summaries[0].isPinned)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun loadHotWindowRespectsMinTailEpisodeAndHardCapAndPagingWorks() = runTest {
        val dir = tempDir("sqlite-window")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val nodes = (0 until 150).map { idx ->
                MessageNode.of(makeMessage(if (idx % 2 == 0) MessageRole.USER else MessageRole.ASSISTANT, "msg-$idx"))
            }
            storage.saveConversation(makeConversation(id = id, nodes = nodes))

            // Without episodes: minTail = 80
            val w1 = storage.loadHotWindow(id, minTail = 80, hardCap = 400)
            assertNotNull(w1)
            assertEquals(80, w1.conversation.messageNodes.size)
            assertEquals(150, w1.totalNodeCount)
            assertTrue(w1.hasOlder)
            assertEquals(70L * 1024L, w1.windowStartSeq)
            assertEquals("msg-70", (w1.conversation.messageNodes.first().currentMessage.parts.first() as UIMessagePart.Text).text)

            // Insert an episode ending at node 20 -> current episode starts at node 21 (129 nodes > minTail 80, < hardCap 400)
            storage.insertEpisode(
                ConversationEpisodeRow(
                    conversationId = id,
                    episodeId = "ep_0001",
                    ordinal = 1,
                    startNodeId = nodes[0].id,
                    endNodeId = nodes[20].id,
                    startSeq = 0L,
                    endSeq = 20L * 1024L,
                    startMessageId = nodes[0].currentMessage.id.toString(),
                    endMessageId = nodes[20].currentMessage.id.toString(),
                    turnCount = 10,
                    startedAt = 1000L,
                    sealedAt = 2000L,
                    sealReason = "idleTimeout",
                    title = "First Episode",
                    summary = "Summary 1",
                    distillationStatus = "pending",
                ),
            )
            val w2 = storage.loadHotWindow(id, minTail = 80, hardCap = 400)
            assertNotNull(w2)
            assertEquals(129, w2.conversation.messageNodes.size)
            assertEquals(21L * 1024L, w2.windowStartSeq)
            assertTrue(w2.hasOlder)

            // Hard cap clamps even if episode is larger
            val w3 = storage.loadHotWindow(id, minTail = 80, hardCap = 100)
            assertNotNull(w3)
            assertEquals(100, w3.conversation.messageNodes.size)
            assertEquals(50L * 1024L, w3.windowStartSeq)
            assertTrue(w3.hasOlder)

            // Page backward with loadOlderNodes
            val page1 = storage.loadOlderNodes(id, beforeSeq = w3.windowStartSeq, limit = 30)
            assertEquals(30, page1.nodes.size)
            assertEquals(20L * 1024L, page1.firstSeq)
            assertTrue(page1.hasOlder)

            val page2 = storage.loadOlderNodes(id, beforeSeq = page1.firstSeq, limit = 30)
            assertEquals(20, page2.nodes.size)
            assertEquals(0L, page2.firstSeq)
            assertFalse(page2.hasOlder)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun branchIdentifierMatchesConversationRecapFormatAcrossFullHistory() = runTest {
        val dir = tempDir("sqlite-branch")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val n0MsgA = makeMessage(MessageRole.ASSISTANT, "A0")
            val n0MsgB = makeMessage(MessageRole.ASSISTANT, "B0")
            val n0 = MessageNode(id = Uuid.random(), messages = listOf(n0MsgA, n0MsgB), selectIndex = 1)
            val middle = (1..90).map { i -> MessageNode.of(makeMessage(MessageRole.USER, "mid-$i")) }
            val tailMsgA = makeMessage(MessageRole.ASSISTANT, "A91")
            val tailMsgB = makeMessage(MessageRole.ASSISTANT, "B91")
            val tailNode = MessageNode(id = Uuid.random(), messages = listOf(tailMsgA, tailMsgB), selectIndex = 0)

            val conv = makeConversation(id = id, nodes = listOf(n0) + middle + listOf(tailNode))
            storage.saveConversation(conv)

            // Expected format identical to ConversationRecap.branchIdentifier(for:)
            val expected = "${n0.id}:${n0MsgB.id}|${tailNode.id}:${tailMsgA.id}"
            assertEquals(expected, storage.branchIdentifier(id))

            // Even when hot window only holds tail 20 nodes, branchIdentifier covers full history!
            val window = storage.loadHotWindow(id, minTail = 20, hardCap = 20)!!
            assertEquals(20, window.conversation.messageNodes.size)
            assertEquals(expected, storage.branchIdentifier(id))

            // Snapshot override (captured variant before selection changed)
            val overrideExpected = "${n0.id}:${n0MsgB.id}|${tailNode.id}:${tailMsgB.id}"
            assertEquals(
                overrideExpected,
                storage.branchIdentifierForMessages(id, listOf(tailMsgB.id.toString())),
            )

            // Unbranched conversation returns "main"
            val plainId = Uuid.random()
            storage.saveConversation(makeConversation(id = plainId, nodes = listOf(MessageNode.of(makeMessage(MessageRole.USER, "hi")))))
            assertEquals("main", storage.branchIdentifier(plainId))
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun directLookupExecutionLinesCascadeDeleteAndEpisodeCrud() = runTest {
        val dir = tempDir("sqlite-lookup-exec")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val parentId = Uuid.random()
            val m1 = makeMessage(MessageRole.USER, "first")
            val m2a = makeMessage(MessageRole.ASSISTANT, "second-a")
            val m2b = makeMessage(MessageRole.ASSISTANT, "second-b")
            val m3 = makeMessage(MessageRole.USER, "third")
            val n1 = MessageNode.of(m1)
            val n2 = MessageNode(messages = listOf(m2a, m2b), selectIndex = 1)
            val n3 = MessageNode.of(m3)
            storage.saveConversation(makeConversation(id = parentId, nodes = listOf(n1, n2, n3)))

            // fetchNodesByMessageId works on non-selected variant too
            val fetched = storage.fetchNodesByMessageId(parentId, listOf(m2a.id.toString(), m3.id.toString()))
            assertEquals(listOf(n2.id, n3.id), fetched.map { it.second.id })

            // nodesInSeqRange
            val ranged = storage.nodesInSeqRange(parentId, fromSeq = 1024L, toSeq = 2048L, limit = 10)
            assertEquals(listOf(n2.id, n3.id), ranged.map { it.second.id })

            // nodesAfterMessage
            val after = storage.nodesAfterMessage(parentId, m1.id.toString(), limit = 10)
            assertEquals(listOf(n2.id, n3.id), after.map { it.second.id })

            // Execution line hidden from listSummaries, returned by executionLineIds, cascade deleted with parent
            val execId = Uuid.random()
            val execConv = storage.createExecutionLine(execId, parentId, "Daily Watch")
            assertEquals(execId, execConv.id)
            assertEquals(listOf(parentId), storage.listSummaries().map { it.id })
            assertEquals(listOf(execId), storage.executionLineIds(parentId))
            assertTrue(execId in storage.exportedConversationIds())

            // Episode CRUD & timestamps
            storage.insertEpisode(
                ConversationEpisodeRow(
                    conversationId = parentId,
                    episodeId = "ep_0001",
                    ordinal = 1,
                    startNodeId = n1.id,
                    endNodeId = n2.id,
                    startSeq = 0L,
                    endSeq = 1024L,
                    startMessageId = m1.id.toString(),
                    endMessageId = m2b.id.toString(),
                    turnCount = 1,
                    startedAt = 100L,
                    sealedAt = 200L,
                    sealReason = "crossDay",
                    title = "Draft",
                    summary = "Draft summary",
                    distillationStatus = "pending",
                ),
            )
            storage.updateEpisodeDigest(parentId, "ep_0001", "Refined", "Refined summary", "completed")
            val episodes = storage.episodes(parentId)
            assertEquals(1, episodes.size)
            assertEquals("Refined", episodes[0].title)
            assertEquals("completed", episodes[0].distillationStatus)

            storage.recordMessageTimestamp(parentId, m1.id.toString(), 123456L)
            assertEquals(mapOf(m1.id.toString() to 123456L), storage.timestamps(parentId, listOf(m1.id.toString())))

            // Delete parent -> cascades to execution line, episodes, timestamps
            storage.deleteConversation(parentId)
            assertNull(storage.loadConversation(parentId))
            assertNull(storage.loadConversation(execId))
            assertTrue(storage.executionLineIds(parentId).isEmpty())
            assertTrue(storage.episodes(parentId).isEmpty())
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun orphanBlobCleanupObeysAllThreeConditions() = runTest {
        val dir = tempDir("sqlite-orphan-blobs")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = false)
        try {
            // Active conversation with blob
            val activeId = Uuid.random()
            val imgMsg = UIMessage(
                role = MessageRole.ASSISTANT,
                parts = listOf(UIMessagePart.Image(url = makePngDataUrl(1))),
            )
            storage.saveConversation(makeConversation(id = activeId, nodes = listOf(MessageNode.of(imgMsg))))
            val activeBlobDir = File(dir, "$activeId.blobs")
            assertTrue(activeBlobDir.exists())

            // Legacy JSON still on disk (no DB row) -> must NOT delete blob dir!
            val legacyOnlyId = Uuid.random()
            File(dir, "$legacyOnlyId.json").writeText("{}")
            val legacyBlobDir = File(dir, "$legacyOnlyId.blobs").apply {
                mkdirs()
                File(this, "dummy.png").writeBytes(byteArrayOf(1, 2, 3))
            }

            // True orphan (no DB row, no JSON)
            val orphanId = Uuid.random()
            val orphanBlobDir = File(dir, "$orphanId.blobs").apply {
                mkdirs()
                File(this, "orphan.png").writeBytes(byteArrayOf(4, 5, 6))
            }

            // Too young (< 30 min) -> must NOT delete
            val deletedTooYoung = storage.cleanupOrphanBlobDirectories(
                minAgeSeconds = 30L * 60L,
                nowEpochSeconds = Clock.System.now().epochSeconds,
            )
            assertEquals(0, deletedTooYoung)
            assertTrue(orphanBlobDir.exists())

            // Old enough (> 30 min) -> deletes ONLY true orphan, preserves active and legacy-JSON-backed
            val deletedOld = storage.cleanupOrphanBlobDirectories(
                minAgeSeconds = 30L * 60L,
                nowEpochSeconds = Clock.System.now().epochSeconds + 31L * 60L,
            )
            assertEquals(1, deletedOld)
            assertFalse(orphanBlobDir.exists())
            assertTrue(activeBlobDir.exists())
            assertTrue(legacyBlobDir.exists())
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun exportConversationDocumentReturnsCanonicalDiskFormJson() = runTest {
        val dir = tempDir("sqlite-export")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val dataUrl = makePngDataUrl(9)
            val imgMsg = UIMessage(
                role = MessageRole.ASSISTANT,
                parts = listOf(UIMessagePart.Image(url = dataUrl)),
            )
            storage.saveConversation(makeConversation(id = id, title = "Export Me", nodes = listOf(MessageNode.of(imgMsg))))
            val doc = storage.exportConversationDocument(id)
            assertNotNull(doc)
            assertTrue(doc.contains("amber-blob://"))
            assertFalse(doc.contains(dataUrl.take(128)))
            val decoded = JsonInstant.decodeFromString<Conversation>(doc)
            assertEquals("Export Me", decoded.title)
            assertEquals(1, decoded.messageNodes.size)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }
}

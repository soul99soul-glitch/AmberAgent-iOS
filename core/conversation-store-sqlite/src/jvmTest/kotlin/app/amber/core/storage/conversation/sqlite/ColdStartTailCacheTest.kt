package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.core.TokenUsage
import app.amber.ai.ui.ToolApprovalState
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessageAnnotation
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.ConversationSummary
import app.amber.core.storage.conversation.child
import app.amber.core.storage.conversation.writeBytesDurably
import kotlinx.coroutines.test.runTest
import kotlinx.datetime.LocalDateTime
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Instant
import kotlin.uuid.Uuid

class ColdStartTailCacheTest {

    private fun tempBaseDir(): ConversationFile {
        val path = Files.createTempDirectory("amber-cold-start-cache-test").toFile().absolutePath
        return ConversationFile(path)
    }

    @Test
    fun roundTripPreservesEveryPartAndMetadataLosslessly() {
        val convId = Uuid.random()
        val modelId = Uuid.random()
        val created = Instant.fromEpochSeconds(1_735_000_123L, 456_000_000)
        val updated = Instant.fromEpochSeconds(1_735_000_999L, 789_000_000)
        val meta = buildJsonObject {
            put("source", "cold-start-test")
            put("priority", 2)
        }

        val richAssistant = UIMessage(
            id = Uuid.random(),
            role = MessageRole.ASSISTANT,
            parts = listOf(
                UIMessagePart.Reasoning(
                    reasoning = "Step 1: inspect cache.\nStep 2: decode fast.",
                    createdAt = created,
                    finishedAt = updated,
                    metadata = meta,
                ),
                UIMessagePart.Tool(
                    toolCallId = "call_1",
                    toolName = "web_search",
                    input = """{"q":"amber ios"}""",
                    output = listOf(
                        UIMessagePart.Text(text = "result ok", metadata = meta),
                        UIMessagePart.Image(url = "amber-blob://$convId/abc123", metadata = meta),
                    ),
                    approvalState = ToolApprovalState.Approved,
                    streamIndex = 0,
                    metadata = meta,
                ),
                UIMessagePart.Tool(
                    toolCallId = "call_2",
                    toolName = "shell_exec",
                    input = """{"cmd":"rm"}""",
                    output = emptyList(),
                    approvalState = ToolApprovalState.Denied("unsafe"),
                    streamIndex = 1,
                ),
                UIMessagePart.Tool(
                    toolCallId = "call_3",
                    toolName = "ask_user",
                    input = """{"q":"ok?"}""",
                    output = emptyList(),
                    approvalState = ToolApprovalState.Answered("yes"),
                ),
                UIMessagePart.Tool(
                    toolCallId = "call_4",
                    toolName = "pending_tool",
                    input = "{}",
                    approvalState = ToolApprovalState.Pending,
                ),
                UIMessagePart.Text(text = "你好，这是完整的回答 ✅", metadata = meta),
                UIMessagePart.Image(url = "amber-blob://$convId/img999"),
                UIMessagePart.Video(url = "amber-blob://$convId/vid1", mime = "video/quicktime", metadata = meta),
                UIMessagePart.Audio(url = "amber-blob://$convId/aud1", fileName = "voice.m4a", mime = "audio/mp4"),
                UIMessagePart.Document(url = "file:///tmp/a.pdf", fileName = "a.pdf", mime = "application/pdf"),
                UIMessagePart.MiniApp(
                    appId = "ledger-1",
                    title = "账簿",
                    description = "记账小应用",
                    iconEmoji = "📒",
                    category = "finance",
                    permissions = listOf("storage", "notify"),
                    htmlHash = "deadbeef",
                    version = 3,
                    metadata = meta,
                ),
            ),
            annotations = listOf(
                UIMessageAnnotation.UrlCitation(title = "Docs", url = "https://example.com/docs"),
            ),
            createdAt = LocalDateTime(2026, 12, 21, 16, 30, 45, 123_456_789),
            finishedAt = LocalDateTime(2026, 12, 21, 16, 30, 52, 987_654_321),
            modelId = modelId,
            usage = TokenUsage(
                promptTokens = 1200,
                completionTokens = 350,
                cachedTokens = 900,
                totalTokens = 1550,
                generationDurationMs = 1840,
                cacheCreationTokens = 100,
            ),
            translation = "Hello, complete answer",
        )
        val altAssistant = UIMessage(
            id = Uuid.random(),
            role = MessageRole.ASSISTANT,
            parts = listOf(UIMessagePart.Text(text = "alternate branch")),
            createdAt = LocalDateTime(2026, 12, 21, 16, 31, 0, 0),
        )
        val node = MessageNode(
            id = Uuid.random(),
            messages = listOf(richAssistant, altAssistant),
            selectIndex = 1,
        )

        val conv = Conversation(
            id = convId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "主会话",
            messageNodes = listOf(node),
            chatSuggestions = listOf("继续", "总结"),
            isPinned = true,
            autoApproveToolCalls = true,
            memoryMode = ConversationMemoryMode.POLLUTED,
            createAt = created,
            updateAt = updated,
            newConversation = false,
        )
        val snapshot = ColdStartTailSnapshot(
            window = ConversationWindow(
                conversation = conv,
                windowStartSeq = 37600L,
                hasOlder = true,
                totalNodeCount = 400,
                isExecutionLine = false,
            ),
            summary = ConversationSummary(
                id = convId,
                title = "主会话",
                assistantId = DEFAULT_ASSISTANT_ID,
                createAt = created,
                updateAt = updated,
                isPinned = true,
                messageCount = 400,
                memoryMode = ConversationMemoryMode.POLLUTED,
                hasImageGenerationTool = true,
            ),
            branchIdentifier = "${node.id.toString().lowercase()}:${altAssistant.id.toString().lowercase()}",
            dbNextSeq = 40000L,
            lastNodeId = node.id.toString().lowercase(),
            lastNodeContentHash = "0123456789abcdef",
        )

        val encoded = ColdStartTailCache.encode(snapshot)
        val decoded = ColdStartTailCache.decode(encoded)
        assertEquals(snapshot, decoded)
    }

    @Test
    fun corruptCacheFilesReturnNullAndAutoDelete() {
        val baseDir = tempBaseDir()
        val cacheFile = baseDir.child(ColdStartTailCache.FILENAME)

        val convId = Uuid.random()
        val now = Instant.fromEpochMilliseconds(1_735_000_000_000L)
        val conv = Conversation(
            id = convId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "Test",
            messageNodes = emptyList(),
            createAt = now,
            updateAt = now,
        )
        val snapshot = ColdStartTailSnapshot(
            window = ConversationWindow(conv, Long.MIN_VALUE, false, 0, false),
            summary = ConversationSummary(convId, "Test", DEFAULT_ASSISTANT_ID, now, now, false, 0),
            branchIdentifier = "main",
            dbNextSeq = 0L,
            lastNodeId = null,
            lastNodeContentHash = null,
        )
        val valid = ColdStartTailCache.encode(snapshot)

        // 1. Truncated file
        cacheFile.writeBytesDurably(valid.copyOf(valid.size - 5))
        assertNull(ColdStartTailCache.read(cacheFile))
        assertFalse(cacheFile.exists())

        // 2. Corrupted payload byte (SHA-256 mismatch)
        val flipped = valid.copyOf()
        flipped[flipped.size - 1] = (flipped[flipped.size - 1].toInt() xor 0xFF).toByte()
        cacheFile.writeBytesDurably(flipped)
        assertNull(ColdStartTailCache.read(cacheFile))
        assertFalse(cacheFile.exists())

        // 3. Bad magic
        val badMagic = valid.copyOf()
        badMagic[0] = 'X'.code.toByte()
        cacheFile.writeBytesDurably(badMagic)
        assertNull(ColdStartTailCache.read(cacheFile))
        assertFalse(cacheFile.exists())

        // 4. Trailing garbage
        cacheFile.writeBytesDurably(valid + byteArrayOf(1, 2, 3))
        assertNull(ColdStartTailCache.read(cacheFile))
        assertFalse(cacheFile.exists())
    }

    @Test
    fun sqliteStorageMaintainsConsistencyAcrossMutationsAndReopen() = runTest {
        val baseDir = tempBaseDir()
        val storage = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        val now = Instant.fromEpochMilliseconds(1_735_100_000_000L)

        // Create a 50-node main conversation
        val nodes = (0 until 50).map { idx ->
            MessageNode.of(
                UIMessage(
                    role = if (idx % 2 == 0) MessageRole.USER else MessageRole.ASSISTANT,
                    parts = listOf(UIMessagePart.Text(text = "message-$idx")),
                ),
            )
        }
        val mainConv = Conversation(
            id = Uuid.random(),
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "长对话",
            messageNodes = nodes,
            createAt = now,
            updateAt = now,
        )
        storage.saveConversation(mainConv)
        assertTrue(storage.refreshColdStartTailCache(mainConv.id, limit = 24))

        // Close pool completely and open fresh storage instance — readColdStartTailCache must work without SQLite
        storage.close()
        val reopened = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        val cached = reopened.readColdStartTailCache()
        assertNotNull(cached)
        assertEquals(mainConv.id, cached.window.conversation.id)
        assertEquals(24, cached.window.conversation.messageNodes.size)
        assertEquals("message-26", (cached.window.conversation.messageNodes.first().currentMessage.parts.first() as UIMessagePart.Text).text)
        assertEquals("message-49", (cached.window.conversation.messageNodes.last().currentMessage.parts.first() as UIMessagePart.Text).text)
        assertTrue(cached.window.hasOlder)
        assertEquals(50, cached.window.totalNodeCount)

        // Validation stamp must match fresh cache
        val stamp = reopened.readColdStartValidationStamp(mainConv.id)
        assertNotNull(stamp)
        assertTrue(stamp.matches(cached))

        // Paging older from cached windowStartSeq must load exact earlier nodes seamlessly
        val olderPage = reopened.loadOlderNodes(mainConv.id, beforeSeq = cached.window.windowStartSeq, limit = 60)
        assertEquals(26, olderPage.nodes.size)
        assertFalse(olderPage.hasOlder)
        assertEquals("message-0", (olderPage.nodes.first().currentMessage.parts.first() as UIMessagePart.Text).text)
        assertEquals("message-25", (olderPage.nodes.last().currentMessage.parts.first() as UIMessagePart.Text).text)

        // Append a new message via saveWindow -> cold-start cache updates in place automatically
        val appendedNode = MessageNode.of(
            UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text(text = "message-50"))),
        )
        val updatedConv = cached.window.conversation.copy(
            messageNodes = cached.window.conversation.messageNodes + appendedNode,
            updateAt = Instant.fromEpochMilliseconds(1_735_100_005_000L),
        )
        reopened.saveWindow(updatedConv, windowStartSeq = cached.window.windowStartSeq)
        val afterSave = reopened.readColdStartTailCache()
        assertNotNull(afterSave)
        assertEquals(51, afterSave.window.totalNodeCount)
        assertEquals(24, afterSave.window.conversation.messageNodes.size)
        assertEquals("message-50", (afterSave.window.conversation.messageNodes.last().currentMessage.parts.first() as UIMessagePart.Text).text)
        assertTrue(reopened.readColdStartValidationStamp(mainConv.id)!!.matches(afterSave))

        // Metadata mutation updates cache automatically
        reopened.updateMetadata(mainConv.id, title = "重命名后", isPinned = true)
        val afterMeta = reopened.readColdStartTailCache()
        assertNotNull(afterMeta)
        assertEquals("重命名后", afterMeta.summary.title)
        assertTrue(afterMeta.summary.isPinned)
        assertTrue(reopened.readColdStartValidationStamp(mainConv.id)!!.matches(afterMeta))

        // Writing a DIFFERENT conversation (e.g., subagent) must NOT hijack mainConv's cold-start cache
        val otherConv = Conversation(
            id = Uuid.random(),
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "子代理对话",
            messageNodes = listOf(MessageNode.of(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text(text = "subagent"))))),
            createAt = now,
            updateAt = Instant.fromEpochMilliseconds(1_735_100_010_000L),
        )
        reopened.saveConversation(otherConv)
        assertEquals(mainConv.id, reopened.readColdStartTailCache()?.window?.conversation?.id)

        // Deleting cached conversation invalidates cache immediately
        reopened.deleteConversation(mainConv.id)
        assertNull(reopened.readColdStartTailCache())

        // Cache-miss fast path loadColdStartTailWindow works cleanly
        assertTrue(reopened.refreshColdStartTailCache(otherConv.id))
        assertNotNull(reopened.readColdStartTailCache())
        // Import invalidates cache
        reopened.importConversations(listOf(JsonInstant.encodeToString(otherConv)))
        assertNull(reopened.readColdStartTailCache())

        reopened.close()
    }
}

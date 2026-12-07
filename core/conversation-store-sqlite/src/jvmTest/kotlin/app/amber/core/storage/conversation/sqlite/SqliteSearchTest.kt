package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import kotlinx.coroutines.test.runTest
import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.uuid.Uuid

class SqliteSearchTest {

    private fun tempDir(prefix: String): File =
        Files.createTempDirectory(prefix).toFile()

    @Test
    fun fts5TrigramAvailableAndMatchesChineseEnglishVariantsToolAndDocument() = runTest {
        val dir = tempDir("sqlite-search")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val (fts5Enabled, compileOptions) = storage.inspectFts5Capabilities()
            assertTrue(compileOptions.any { it.contains("FTS5", ignoreCase = true) }, "Bundled SQLite must have ENABLE_FTS5")
            assertTrue(fts5Enabled, "message_fts must be created as FTS5 trigram virtual table")

            val convId = Uuid.random()
            val n1 = MessageNode(
                messages = listOf(
                    UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("每日盯 AI 羊毛提醒"))),
                    UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("冷门分支关键词 ZebraAlpha"))),
                ),
                selectIndex = 0,
            )
            val n2 = MessageNode.of(
                UIMessage(
                    role = MessageRole.ASSISTANT,
                    parts = listOf(
                        UIMessagePart.Tool(
                            toolCallId = "tc-1",
                            toolName = "web_search",
                            input = """{"query":"SQLite WAL benchmark"}""",
                            output = listOf(UIMessagePart.Text("Found 100% speed-up on foo-bar")),
                        ),
                        UIMessagePart.Document(url = "file:///tmp/q4-report.pdf", fileName = "财务季度报告.pdf"),
                    ),
                ),
            )
            storage.saveConversation(Conversation(id = convId, assistantId = DEFAULT_ASSISTANT_ID, title = "主线", messageNodes = listOf(n1, n2)))

            // Hidden execution line should NOT appear in global search (conversationId == null),
            // but CAN be searched when scoped directly to its conversationId.
            val execId = Uuid.random()
            val execConv = storage.createExecutionLine(execId, convId, "Hidden Watch")
            val execNode = MessageNode.of(
                UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text("内部巡检暗语 SecretWatchOnly"))),
            )
            storage.saveConversation(execConv.copy(messageNodes = listOf(execNode)))

            // 1) 2-char Chinese via LIKE fallback (<3 chars)
            val twoCharZh = storage.searchMessages("羊毛", conversationId = null, limit = 20)
            assertEquals(listOf(n1.id), twoCharZh.map { it.nodeId })

            // 2) 3+ char Chinese via FTS5 trigram MATCH
            val multiCharZh = storage.searchMessages("每日盯", conversationId = convId, limit = 20)
            assertEquals(listOf(n1.id), multiCharZh.map { it.nodeId })

            // 3) Case-insensitive English 3+ chars via FTS5 trigram (also tests non-selected variant!)
            val variantHit = storage.searchMessages("zebraalpha", conversationId = convId, limit = 20)
            assertEquals(listOf(n1.id), variantHit.map { it.nodeId })

            // 4) Tool input & text output & special characters ("-", "%")
            val toolInputHit = storage.searchMessages("sqlite wal", conversationId = convId, limit = 20)
            assertEquals(listOf(n2.id), toolInputHit.map { it.nodeId })
            val specialCharsHit = storage.searchMessages("foo-bar", conversationId = convId, limit = 20)
            assertEquals(listOf(n2.id), specialCharsHit.map { it.nodeId })
            val percentHit = storage.searchMessages("100%", conversationId = convId, limit = 20)
            assertEquals(listOf(n2.id), percentHit.map { it.nodeId })

            // 5) Document fileName
            val docHit = storage.searchMessages("财务季度", conversationId = convId, limit = 20)
            assertEquals(listOf(n2.id), docHit.map { it.nodeId })

            // 6) Global search excludes execution_line; scoped search finds it
            assertTrue(storage.searchMessages("SecretWatchOnly", conversationId = null, limit = 20).isEmpty())
            assertEquals(listOf(execNode.id), storage.searchMessages("SecretWatchOnly", conversationId = execId, limit = 20).map { it.nodeId })
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }
}

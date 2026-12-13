@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class)

package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.toMessageNode
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ConversationSearchTextGenUiTest {
    @Test
    fun extractSkipsOnlyRenderToolInputsAndKeepsOutputsAndBusinessTools() {
        val renderTool = UIMessagePart.Tool(
            toolCallId = "call-r1",
            toolName = "render_native_ui",
            input = """{"fallback":"预算摘要","secret_schema_token":"SHOULD_NOT_INDEX_NATIVE"}""",
            output = listOf(UIMessagePart.Text("预算摘要")),
        )
        val liveTool = UIMessagePart.Tool(
            toolCallId = "call-r2",
            toolName = "render_live_widget",
            input = """{"html":"<div>SHOULD_NOT_INDEX_LIVE</div>"}""",
            output = listOf(UIMessagePart.Text("交互图摘要")),
        )
        val bizTool = UIMessagePart.Tool(
            toolCallId = "call-b1",
            toolName = "search_web",
            input = """{"query":"INDEX_BUSINESS_QUERY"}""",
            output = listOf(UIMessagePart.Text("搜索正文")),
        )
        val node = UIMessage(
            role = MessageRole.ASSISTANT,
            parts = listOf(renderTool, liveTool, bizTool),
        ).toMessageNode()
        val extracted = ConversationSearchText.extract(node)
        assertFalse(extracted.contains("SHOULD_NOT_INDEX_NATIVE"))
        assertFalse(extracted.contains("SHOULD_NOT_INDEX_LIVE"))
        assertTrue(extracted.contains("预算摘要"))
        assertTrue(extracted.contains("交互图摘要"))
        assertTrue(extracted.contains("INDEX_BUSINESS_QUERY"))
        assertTrue(extracted.contains("搜索正文"))
    }
}

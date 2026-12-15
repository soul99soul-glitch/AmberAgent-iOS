package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.orchestration.RouterTurnInput
import app.amber.cloud.runtime.CloudContextManager
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.CloudToolDefinition
import app.amber.cloud.runtime.CloudToolRegistry
import app.amber.cloud.runtime.ToolEffect
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CloudRouterReadTurnTest {
    private fun decide(model: CloudModelClient) = runBlocking {
        val dir = Files.createTempDirectory("router-read").toFile()
        try {
            val tools = CloudToolRegistry()
            var reads = 0
            tools.register(CloudToolDefinition("recall_object", "读取", false, ToolEffect.PURE) {
                JsonPrimitive("receipt-${++reads}")
            })
            ModelRouterBrain(model, { tools }, CloudContextManager(dir))
                .decide(RouterTurnInput(emptyList(), emptyList(), emptyList(), "核对后详细说明"))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test fun thirdReadReachesToolFreeSynthesis() {
        var turns = 0
        val result = decide { messages, tools ->
            turns++
            if (turns <= 3) {
                assertEquals(listOf("recall_object"), tools.map { it.name })
                UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool(toolCallId = "call-$turns", toolName = "recall_object", input = "{}")))
            } else {
                assertTrue(tools.isEmpty())
                val receipt = messages.last().getTools().single().output.single() as UIMessagePart.Text
                UIMessage.assistant("依据${receipt.text}")
            }
        }
        assertEquals(4, turns)
        assertEquals("依据\"receipt-3\"", result.reply)
        assertTrue(result.completedTextTurn)
    }

    @Test fun synthesisCannotCancelWorkEvenIfModelInventsACall() {
        var turns = 0
        val result = decide { _, tools ->
            assertTrue(++turns <= 4)
            val call = if (tools.isEmpty()) {
                UIMessagePart.Tool(toolCallId = "cancel", toolName = "cancel_work_item", input = """{"work_item_id":"task"}""")
            } else {
                UIMessagePart.Tool(toolCallId = "call-$turns", toolName = "recall_object", input = "{}")
            }
            UIMessage.assistant("").copy(parts = listOf(call))
        }
        assertEquals(4, turns)
        assertTrue(result.cancel.isEmpty())
        assertFalse(result.completedTextTurn)
    }

    @Test fun generalAnswerHasNoHundredWordLimit() {
        val fullText = List(150) { "word$it" }.joinToString(" ")
        var turns = 0
        val result = decide { messages, _ ->
            turns++
            assertFalse("100 词" in messages.first().toText())
            UIMessage.assistant(fullText)
        }
        assertEquals(1, turns)
        assertEquals(fullText, result.reply)
    }
}

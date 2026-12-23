package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.orchestration.RouterTriggerEvent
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
import kotlin.test.assertNull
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

    private fun nativeTurn(): RouterTurnInput {
        val conversation = PRIMARY_CONVERSATION_ID.toString()
        val owner = DialogueInput("event", "owner", "request", "message", "聊一聊", "topic")
        val event = RouterTriggerEvent("trigger", "user_message", conversation, "app", "owner",
            senderId = owner.deviceId, summaryText = owner.text, createdAtMs = 1, sourceMessageId = "native:event")
        return RouterTurnInput(listOf(event), emptyList(), listOf("native:event"), owner.text, owner)
    }

    @Test fun privateReadsBlockEvenInventedChatAndSelfWakeupCalls() = runBlocking {
        val dir = Files.createTempDirectory("router-read-private").toFile()
        try {
            var scheduled = 0
            val registry = CloudToolRegistry()
            registry.register(CloudToolDefinition("device_tool_invoke", "读取设备", false, ToolEffect.PURE) {
                JsonPrimitive("private history")
            })
            registry.register(CloudToolDefinition("schedule_self_wakeup", "给自己留便签", false, ToolEffect.PURE) {
                scheduled++
                JsonPrimitive("should not execute")
            })
            val declared = mutableListOf<List<String>>()
            val model = CloudModelClient { _, tools ->
                declared += tools.map { it.name }
                val fake = UIMessagePart.Tool("reply", "chat_reply",
                    """{"voiceMessage":"不能说出去","reaction":"🥟","replyTo":1}""")
                when (declared.size) {
                    1 -> UIMessage.assistant("").copy(parts = listOf(
                        UIMessagePart.Tool("note", "schedule_self_wakeup", "{}"),
                        UIMessagePart.Tool("history", "device_tool_invoke", """{"tool":"local_history_search"}"""),
                    ))
                    2 -> UIMessage.assistant("").copy(parts = listOf(fake, UIMessagePart.Tool("note-2", "schedule_self_wakeup", "{}")))
                    else -> UIMessage.assistant("").copy(parts = listOf(fake))
                }
            }
            val result = ModelRouterBrain(model, { registry }, CloudContextManager(dir), maxReadSteps = 1).decide(nativeTurn())
            assertTrue("chat_reply" in declared.first() && "schedule_self_wakeup" in declared.first())
            assertEquals(listOf("device_tool_invoke"), declared[1])
            assertTrue(declared.last().isEmpty())
            assertEquals(0, scheduled)
            assertTrue(result.containsPrivateDeviceData)
            assertFalse(result.completedTextTurn)
            assertNull(result.reply)
            assertNull(result.voiceMessage)
            assertNull(result.replyTo)
            assertNull(result.reaction)
        } finally { dir.deleteRecursively() }
    }

    @Test fun chatReplyCannotDiscardAControlDecisionOrExecuteSiblingCallsAtSynthesis() = runBlocking {
        val dir = Files.createTempDirectory("router-final-answer").toFile()
        try {
            val registry = CloudToolRegistry()
            var reads = 0
            registry.register(CloudToolDefinition("recall_object", "读取", false, ToolEffect.PURE) {
                JsonPrimitive(++reads)
            })
            for (sibling in listOf(false, true)) {
                var calls = 0
                val model = CloudModelClient { _, tools ->
                    if (++calls == 1) {
                        UIMessage.assistant("").copy(parts = listOf(
                            UIMessagePart.Tool("dispatch", "dispatch_work", """{"tasks":[{"task_key":"demo","title":"任务"}]}"""),
                            UIMessagePart.Tool("read", "recall_object", "{}"),
                        ))
                    } else {
                        assertEquals(listOf("chat_reply"), tools.map { it.name })
                        UIMessage.assistant("").copy(parts = buildList {
                            add(UIMessagePart.Tool("reply", "chat_reply", """{"reply":"完成答复"}"""))
                            if (sibling) add(UIMessagePart.Tool("another-read", "recall_object", "{}"))
                        })
                    }
                }
                val result = ModelRouterBrain(model, { registry }, CloudContextManager(dir), maxReadSteps = 0).decide(nativeTurn())
                assertEquals("demo", result.dispatch.single().taskKey)
                assertEquals(!sibling, result.completedTextTurn)
                assertEquals(if (sibling) null else "完成答复", result.reply)
            }
            assertEquals(2, reads)
        } finally { dir.deleteRecursively() }
    }
}

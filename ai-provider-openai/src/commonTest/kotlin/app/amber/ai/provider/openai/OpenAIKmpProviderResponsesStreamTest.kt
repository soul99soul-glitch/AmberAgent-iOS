package app.amber.ai.provider.openai

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.MessageStreamAccumulator
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class OpenAIKmpProviderResponsesStreamTest {
    /// 写满 `max_output_tokens` 是协议正常终态,不是错误:已生成的内容完整可用,
    /// 只是被用户设定的上限截断。把它当异常抛会让用户在一段成功的长回复后面
    /// 看到一条红色错误气泡,并把这一 run 记成 failed。与 Claude 的
    /// `stop_reason="max_tokens"`(走 finishReason,不抛)对称。
    @Test
    fun incompleteFromOutputCapIsTerminalTruncationNotAnError() {
        val chunks = OpenAIKmpProvider().parseResponsesStreamData(
            """{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"""
        )

        assertEquals("length", chunks.single().choices.single().finishReason)
    }

    /// 其余 incomplete 原因(内容过滤等)仍然是真实失败,必须继续抛出。
    @Test
    fun incompleteFromOtherReasonsStillSurfacesTheProviderReason() {
        val error = assertFailsWith<IllegalStateException> {
            OpenAIKmpProvider().parseResponsesStreamData(
                """{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}}"""
            )
        }

        assertTrue(error.message.orEmpty().contains("content_filter"))
    }

    @Test
    fun failedResponseSurfacesTheProviderMessage() {
        val error = assertFailsWith<IllegalStateException> {
            OpenAIKmpProvider().parseResponsesStreamData(
                """{"type":"response.failed","response":{"status":"failed","error":{"message":"upstream unavailable"}}}"""
            )
        }

        assertTrue(error.message.orEmpty().contains("upstream unavailable"))
    }

    @Test
    fun siwcUsageLimitExceededSurfacesFriendlyRecoveryGuidance() {
        val error = assertFailsWith<IllegalStateException> {
            OpenAIKmpProvider().parseResponsesStreamData(
                """{"type":"response.failed","response":{"status":"failed","error":{"code":"subscription_sharing_usage_limit_exceeded","message":"Usage limit reached"}}}""",
                authMode = app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC,
            )
        }

        assertTrue(error.message.orEmpty().contains("subscription_sharing_usage_limit_exceeded"))
        assertTrue(error.message.orEmpty().contains("https://chatgpt.com/settings/usage"))
    }

    @Test
    fun siwcUsageUnavailableSurfacesFriendlyRecoveryGuidance() {
        val error = assertFailsWith<IllegalStateException> {
            OpenAIKmpProvider().parseResponsesStreamData(
                """{"type":"response.failed","response":{"status":"failed","error":{"code":"subscription_sharing_usage_unavailable","message":"Unavailable"}}}""",
                authMode = app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC,
            )
        }

        assertTrue(error.message.orEmpty().contains("subscription_sharing_usage_unavailable"))
        assertTrue(error.message.orEmpty().contains("https://chatgpt.com/settings/usage"))
    }

    @Test
    fun siwcExplicitStreamErrorSurfacesItsCodeWithoutReclassifyingOtherProviders() {
        val provider = OpenAIKmpProvider()
        val code = "subscription_sharing_usage_unavailable"
        val error = assertFailsWith<IllegalStateException> {
            provider.parseResponsesStreamData("""{"type":"error","code":"$code","message":"Unavailable"}""", authMode = app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC)
        }
        assertTrue(code in error.message.orEmpty())
        val nonSiwcError = assertFailsWith<IllegalStateException> {
            provider.parseResponsesStreamData("""{"type":"response.failed","response":{"error":{"code":"$code","message":"original detail"}}}""")
        }
        assertTrue("original detail" in nonSiwcError.message.orEmpty())
    }

    @Test
    fun explicitErrorsBeatDoneForEveryAuthMode() {
        val data = """{"type":"error","code":"subscription_sharing_usage_unavailable","message":"original detail"}
            data: [DONE]"""
        for (mode in app.amber.ai.provider.OpenAIAuthMode.entries) {
            val failure = assertFailsWith<Exception> { OpenAIKmpProvider().parseResponsesStreamData(data, mode) }
            val expected = if (mode == app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC)
                "https://chatgpt.com/settings/usage" else "original detail"
            assertTrue(expected in failure.message.orEmpty())
        }
    }

    @Test
    fun siwcStreamRequiresResponseCompletedEvent() {
        val doneOnly = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES_SIWC)
        doneOnly.observe("data: [DONE]")
        assertFailsWith<IllegalStateException> { doneOnly.requireCompleted() }

        val incompleteOnly = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES_SIWC)
        incompleteOnly.observe("""{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}""")
        assertFailsWith<IllegalStateException> { incompleteOnly.requireCompleted() }
        assertFailsWith<IllegalStateException> {
            OpenAIKmpProvider().parseResponsesStreamData(
                """{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}""",
                authMode = app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC,
            )
        }

        val completed = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES_SIWC)
        completed.observe("""{"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[]}}""")
        completed.requireCompleted()
    }

    @Test
    fun functionCallArgumentsDoneCarriesCallIdAndName() {
        val chunk = OpenAIKmpProvider().parseResponseDelta(
            buildJsonObject {
                put("type", "response.function_call_arguments.done")
                put("item_id", "item_123")
                put("call_id", "call_123")
                put("name", "search_web")
                put("arguments", """{"query":"amber"}""")
            }
        )

        val tool = chunk!!.choices.single().delta!!.parts.single() as UIMessagePart.Tool
        assertEquals("call_123", tool.toolCallId)
        assertEquals("search_web", tool.toolName)
        assertEquals("""{"query":"amber"}""", tool.input)
    }

    @Test
    fun functionCallArgumentsDoneMergesWithAddedItemWhenDoneOmitsCallId() {
        val provider = OpenAIKmpProvider()
        val accumulator = MessageStreamAccumulator(
            listOf(UIMessage(role = MessageRole.ASSISTANT, parts = emptyList()))
        )

        accumulator.append(provider.parseResponseDelta(buildJsonObject {
            put("type", "response.output_item.added")
            putJsonObject("item") {
                put("id", "fc_123")
                put("type", "function_call")
                put("call_id", "call_123")
                put("name", "generate_image")
                put("arguments", "")
            }
        })!!)
        accumulator.append(provider.parseResponseDelta(buildJsonObject {
            put("type", "response.function_call_arguments.done")
            put("item_id", "fc_123")
            put("arguments", """{"prompt":"Link from The Legend of Zelda"}""")
        })!!)

        val tools = accumulator.snapshot().single().parts.filterIsInstance<UIMessagePart.Tool>()

        assertEquals(1, tools.size)
        assertEquals("generate_image", tools.single().toolName)
        assertEquals("""{"prompt":"Link from The Legend of Zelda"}""", tools.single().input)
    }

    @Test
    fun completedDoesNotDuplicateArgumentsAfterAddedAndDone() {
        val provider = OpenAIKmpProvider()
        val accumulator = MessageStreamAccumulator(
            listOf(UIMessage(role = MessageRole.ASSISTANT, parts = emptyList()))
        )
        val prompt = """{"prompt":"Link from The Legend of Zelda"}"""

        // response.output_item.added — empty arguments, has call_id
        accumulator.append(provider.parseResponseDelta(buildJsonObject {
            put("type", "response.output_item.added")
            putJsonObject("item") {
                put("id", "fc_123")
                put("type", "function_call")
                put("call_id", "call_123")
                put("name", "generate_image")
                put("arguments", "")
            }
        })!!)
        // response.function_call_arguments.done — item_id only, no call_id/name
        accumulator.append(provider.parseResponseDelta(buildJsonObject {
            put("type", "response.function_call_arguments.done")
            put("item_id", "fc_123")
            put("arguments", prompt)
        })!!)
        // response.completed — final function_call echoes the full arguments again
        accumulator.append(provider.parseResponseDelta(buildJsonObject {
            put("type", "response.completed")
            putJsonObject("response") {
                put("id", "resp_1")
                put("status", "completed")
                putJsonArray("output") {
                    add(buildJsonObject {
                        put("type", "function_call")
                        put("call_id", "call_123")
                        put("name", "generate_image")
                        put("arguments", prompt)
                    })
                }
            }
        })!!)

        val tools = accumulator.snapshot().single().parts.filterIsInstance<UIMessagePart.Tool>()

        assertEquals(1, tools.size)
        assertEquals("generate_image", tools.single().toolName)
        // arguments must appear exactly once — never "{...}{...}"
        assertEquals(prompt, tools.single().input)
    }
}

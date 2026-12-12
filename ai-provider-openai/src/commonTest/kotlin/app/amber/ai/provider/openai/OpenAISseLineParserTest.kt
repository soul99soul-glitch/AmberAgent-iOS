package app.amber.ai.provider.openai

import app.amber.ai.ui.UIMessagePart
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

class OpenAISseLineParserTest {
    @Test
    fun chatStreamRejectsEofWithoutAnyTerminalSignal() {
        val terminal = OpenAIStreamTerminalState(OpenAIStreamKind.CHAT_COMPLETIONS)
        terminal.observe("""{"choices":[{"delta":{"content":"partial"}}]}""")

        assertFailsWith<IllegalStateException> { terminal.requireCompleted() }
    }

    @Test
    fun responsesStreamAcceptsCompletedEvent() {
        val terminal = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES)
        terminal.observe("""{"type":"response.completed","response":{"status":"completed"}}""")

        terminal.requireCompleted()
    }

    /// `response.incomplete` 同样是协议终态(输出写满上限/内容过滤),只是内容
    /// 未写完。把它排除在终态之外会让一次正常的截断在 EOF 处再被报成
    /// "stream ended before a terminal event"。
    @Test
    fun responsesStreamAcceptsIncompleteAsTerminalEvent() {
        val terminal = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES)
        terminal.observe(
            """{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"""
        )

        terminal.requireCompleted()
    }

    @Test
    fun emitsStandaloneJsonDataLineWithoutWaitingForBlankSeparator() {
        val parser = OpenAISseLineParser()

        assertEquals(
            SseEvent.Event(
                id = null,
                type = null,
                data = "{\"choices\":[{\"delta\":{\"content\":\"first\"}}]}",
            ),
            parser.consume("data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}")
        )
        assertEquals(
            SseEvent.Event(
                id = null,
                type = null,
                data = "{\"choices\":[{\"delta\":{\"content\":\"second\"}}]}",
            ),
            parser.consume("data: {\"choices\":[{\"delta\":{\"content\":\"second\"}}]}")
        )
        assertNull(parser.consume(""))
    }

    @Test
    fun preservesStandardMultilineDataUntilBlankSeparator() {
        val parser = OpenAISseLineParser()

        assertNull(parser.consume("event: custom"))
        assertNull(parser.consume("data: {"))
        assertNull(parser.consume("data:   \"value\": \"text\""))
        assertNull(parser.consume("data: }"))
        assertEquals(
            SseEvent.Event(
                id = null,
                type = "custom",
                data = "{\n  \"value\": \"text\"\n}",
            ),
            parser.consume("")
        )
    }

    @Test
    fun nestedObjectLineDoesNotSplitMultilineChatEvent() {
        val parser = OpenAISseLineParser()
        assertNull(parser.consume("""data: {"choices":["""))
        assertNull(parser.consume("""data: {"delta":{"content":"你好"},"finish_reason":"stop"}"""))
        assertNull(parser.consume("data: ]}"))
        val event = requireNotNull(parser.consume(""))
        val terminal = OpenAIStreamTerminalState(OpenAIStreamKind.CHAT_COMPLETIONS)
        assertEquals(1, terminal.observe(event.data).size)
        terminal.requireCompleted()
        assertEquals("你好", textDelta(OpenAIKmpProvider().parseChatCompletionStreamData(event.data).single()))
    }

    @Test
    fun doneMarkerIsEmittedImmediately() {
        val parser = OpenAISseLineParser()

        assertEquals(
            SseEvent.Event(id = null, type = null, data = "[DONE]"),
            parser.consume("data: [DONE]")
        )
        assertNull(parser.finish())
    }

    @Test
    fun rawNdjsonFrameIsEmittedImmediately() {
        val parser = OpenAISseLineParser()
        val payload = "{\"choices\":[{\"delta\":{\"content\":\"token\"}}]}"

        assertEquals(SseEvent.Event(id = null, type = null, data = payload), parser.consume(payload))
        assertNull(parser.finish())
    }

    @Test
    fun chatCompletionBatchPreservesEveryPayloadInOrder() {
        val chunks = OpenAIKmpProvider().parseChatCompletionStreamData(
            """data: {"id":"1","choices":[{"delta":{"content":"first"}}]}
data: {"id":"2","choices":[{"delta":{"content":"second"}}]}"""
        )

        assertEquals(listOf("first", "second"), chunks.map(::textDelta))
    }

    @Test
    fun responsesBatchPreservesEveryPayloadInOrder() {
        val chunks = OpenAIKmpProvider().parseResponsesStreamData(
            """data: {"type":"response.output_text.delta","item_id":"1","delta":"first"}
data: {"type":"response.output_text.delta","item_id":"1","delta":"second"}"""
        )

        assertEquals(listOf("first", "second"), chunks.map(::textDelta))
    }

    @Test
    fun laterErrorInSameEventPreventsPartialDelivery() {
        val provider = OpenAIKmpProvider()
        val emitted = mutableListOf<String>()
        val errorLine = """data: data: {"error":{"message":"later failure"}}"""
        val chatError = assertFailsWith<Exception> {
            provider.parseChatCompletionStreamData(
                """{"choices":[{"delta":{"content":"first"}}]}""" + "\n" + errorLine
            ).forEach { emitted += textDelta(it) }
        }
        assertContains(chatError.message.orEmpty(), "later failure")
        val responsesError = assertFailsWith<Exception> {
            provider.parseResponsesStreamData(
                """{"type":"response.output_text.delta","delta":"first"}""" + "\n" + errorLine
            ).forEach { emitted += textDelta(it) }
        }
        assertContains(responsesError.message.orEmpty(), "later failure")
        assertEquals(emptyList(), emitted)
    }

    private fun textDelta(chunk: app.amber.ai.ui.MessageChunk): String =
        (chunk.choices.single().delta!!.parts.single() as UIMessagePart.Text).text
}

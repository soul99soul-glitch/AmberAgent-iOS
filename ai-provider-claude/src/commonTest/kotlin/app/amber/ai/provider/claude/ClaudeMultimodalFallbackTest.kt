package app.amber.ai.provider.claude

import app.amber.ai.core.MessageRole
import app.amber.ai.provider.Model
import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.ui.mediaAttachmentMetadata
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class ClaudeMultimodalFallbackTest {
    @Test
    fun generatedImageStaysInToolResult() {
        val tool = UIMessagePart.Tool(toolCallId = "img", toolName = "generate_image", input = "{}",
            output = listOf(UIMessagePart.Image("data:image/jpeg;base64,/9j/2Q=="), UIMessagePart.Text("{}")))
        val body = ClaudeKmpProvider().buildMessageRequest(ProviderSetting.Claude(apiKey = "fixture"),
            listOf(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(tool))),
            TextGenerationParams(model = Model(modelId = "claude-sonnet-4-6"))).body
        val result = body["messages"]!!.jsonArray.last().jsonObject["content"]!!.jsonArray.first().jsonObject
        assertEquals("tool_result", result["type"]!!.jsonPrimitive.content)
        assertTrue(result["content"].toString().contains("/9j/2Q=="))
    }

    @Test
    fun historicalVideoAndAudioDegradeToTextBlocksWithoutEmptyContent() {
        val provider = ClaudeKmpProvider()
        val setting = ProviderSetting.Claude(apiKey = "sk-ant", baseUrl = "https://api.anthropic.com/v1")
        val model = Model(modelId = "claude-sonnet-4-6")
        val messages = listOf(
            UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Video(
                        url = "file:///demo.mp4",
                        metadata = mediaAttachmentMetadata(fileName = "demo.mp4"),
                    ),
                    UIMessagePart.Audio(url = "file:///memo.m4a", fileName = "memo.m4a", mime = "audio/mp4"),
                ),
            ),
        )
        val body = provider.buildMessageRequest(setting, messages, TextGenerationParams(model = model)).body
        val content = body["messages"]!!.jsonArray.single().jsonObject["content"]!!.jsonArray
        assertEquals(2, content.size)
        assertEquals("text", content[0].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[0].jsonObject["text"]!!.jsonPrimitive.content.contains("demo.mp4"))
        assertEquals("text", content[1].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[1].jsonObject["text"]!!.jsonPrimitive.content.contains("memo.m4a"))
    }
}

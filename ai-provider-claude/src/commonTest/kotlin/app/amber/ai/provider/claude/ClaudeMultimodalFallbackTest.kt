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

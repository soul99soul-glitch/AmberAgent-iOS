package app.amber.ai.provider.openai

import app.amber.ai.core.MessageRole
import app.amber.ai.provider.Modality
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

class OpenAIMultimodalAudioVideoTest {
    private val provider = OpenAIKmpProvider()

    @Test
    fun responsesAudioUsesFullDataUrlAndInvalidSourcesStayPlaceholders() {
        val audio = "data:audio/wav;base64,UklGRg=="
        val input = UIMessage(role = MessageRole.USER, parts = listOf(
            UIMessagePart.Text("听一下"),
            UIMessagePart.Audio(audio),
            UIMessagePart.Audio("data:audio/wav;base64,%%%","broken.wav"),
            UIMessagePart.Audio("https://example.org/a.mp3","remote.mp3"),
        ))
        val body = provider.buildResponsesRequestBody(
            ProviderSetting.OpenAI(apiKey = "key", useResponseApi = true),
            listOf(input), TextGenerationParams(model = Model(
                modelId = "gpt-6.3-astra", inputModalities = listOf(Modality.TEXT, Modality.AUDIO),
            )), stream = true,
        )
        val parts = body["input"]!!.jsonArray.single().jsonObject["content"]!!.jsonArray
        assertEquals("input_audio", parts[1].jsonObject["type"]!!.jsonPrimitive.content)
        assertEquals(audio, parts[1].jsonObject["audio_url"]!!.jsonPrimitive.content)
        assertTrue(parts[2].toString().contains("broken.wav"))
        assertTrue(parts[3].toString().contains("remote.mp3"))
    }

    @Test
    fun officialOpenAIEncodesMp3InputAudioAndDegradesM4aAndVideo() {
        val setting = ProviderSetting.OpenAI(
            apiKey = "sk-test",
            baseUrl = "https://api.openai.com/v1",
            useResponseApi = false,
        )
        val model = Model(
            modelId = "gpt-4o-audio-preview",
            inputModalities = listOf(Modality.TEXT, Modality.IMAGE, Modality.AUDIO, Modality.VIDEO),
        )
        val messages = listOf(
            UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Text("listen"),
                    UIMessagePart.Audio(url = "data:audio/mpeg;base64,SUQzAw==", fileName = "note.mp3", mime = "audio/mpeg"),
                    UIMessagePart.Audio(url = "data:audio/mp4;base64,AAAA", fileName = "voice.m4a", mime = "audio/mp4"),
                    UIMessagePart.Video(
                        url = "data:video/mp4;base64,AAAA",
                        mime = "video/mp4",
                        metadata = mediaAttachmentMetadata(fileName = "clip.mp4"),
                    ),
                ),
            ),
        )
        val body = provider.buildChatCompletionRequest(setting, messages, TextGenerationParams(model = model))
        val content = body["messages"]!!.jsonArray.single().jsonObject["content"]!!.jsonArray

        assertEquals("text", content[0].jsonObject["type"]!!.jsonPrimitive.content)
        val audioBlock = content[1].jsonObject
        assertEquals("input_audio", audioBlock["type"]!!.jsonPrimitive.content)
        assertEquals("SUQzAw==", audioBlock["input_audio"]!!.jsonObject["data"]!!.jsonPrimitive.content)
        assertEquals("mp3", audioBlock["input_audio"]!!.jsonObject["format"]!!.jsonPrimitive.content)

        // m4a on official api.openai.com degrades to text placeholder (no 400).
        assertEquals("text", content[2].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[2].jsonObject["text"]!!.jsonPrimitive.content.contains("voice.m4a"))

        // video on official api.openai.com degrades to text placeholder.
        assertEquals("text", content[3].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[3].jsonObject["text"]!!.jsonPrimitive.content.contains("clip.mp4"))
    }

    @Test
    fun thirdPartyGatewayEncodesM4aInputAudioAndVideoUrl() {
        val setting = ProviderSetting.OpenAI(
            apiKey = "sk-or",
            baseUrl = "https://openrouter.ai/api/v1",
            useResponseApi = false,
        )
        val model = Model(
            modelId = "google/gemini-2.5-pro",
            inputModalities = listOf(Modality.TEXT, Modality.IMAGE, Modality.AUDIO, Modality.VIDEO),
        )
        val messages = listOf(
            UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Audio(url = "data:audio/mp4;base64,TU00QQ==", fileName = "memo.m4a", mime = "audio/mp4"),
                    UIMessagePart.Video(url = "data:video/mp4;base64,VlZE", mime = "video/mp4"),
                ),
            ),
        )
        val body = provider.buildChatCompletionRequest(setting, messages, TextGenerationParams(model = model))
        val content = body["messages"]!!.jsonArray.single().jsonObject["content"]!!.jsonArray

        val audioBlock = content[0].jsonObject
        assertEquals("input_audio", audioBlock["type"]!!.jsonPrimitive.content)
        assertEquals("m4a", audioBlock["input_audio"]!!.jsonObject["format"]!!.jsonPrimitive.content)
        assertEquals("TU00QQ==", audioBlock["input_audio"]!!.jsonObject["data"]!!.jsonPrimitive.content)

        val videoBlock = content[1].jsonObject
        assertEquals("video_url", videoBlock["type"]!!.jsonPrimitive.content)
        assertEquals("data:video/mp4;base64,VlZE", videoBlock["video_url"]!!.jsonObject["url"]!!.jsonPrimitive.content)
    }

    @Test
    fun responsesApiDegradesHistoricalVideoAndAudioToTextPlaceholders() {
        val setting = ProviderSetting.OpenAI(
            apiKey = "sk-test",
            baseUrl = "https://api.openai.com/v1",
            useResponseApi = true,
        )
        val model = Model(modelId = "gpt-5.4", inputModalities = listOf(Modality.TEXT, Modality.IMAGE))
        val messages = listOf(
            UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Video(
                        url = "file:///meeting.mp4",
                        metadata = mediaAttachmentMetadata(fileName = "meeting.mp4"),
                    ),
                    UIMessagePart.Audio(url = "file:///note.wav", fileName = "note.wav", mime = "audio/wav"),
                ),
            ),
        )
        val body = provider.buildResponsesRequestBody(setting, messages, TextGenerationParams(model = model), stream = false)
        val content = body["input"]!!.jsonArray.single().jsonObject["content"]!!.jsonArray
        assertEquals(2, content.size)
        assertEquals("input_text", content[0].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[0].jsonObject["text"]!!.jsonPrimitive.content.contains("meeting.mp4"))
        assertEquals("input_text", content[1].jsonObject["type"]!!.jsonPrimitive.content)
        assertTrue(content[1].jsonObject["text"]!!.jsonPrimitive.content.contains("note.wav"))
    }
}

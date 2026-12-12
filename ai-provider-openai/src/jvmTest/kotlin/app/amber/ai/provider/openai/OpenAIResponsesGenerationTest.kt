package app.amber.ai.provider.openai

import app.amber.ai.core.MessageRole
import app.amber.ai.provider.Model
import app.amber.ai.provider.OpenAIAuthMode
import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.ui.MessageChunk
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.provider.Modality
import io.ktor.client.engine.mock.toByteArray
import kotlinx.serialization.json.*
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class OpenAIResponsesGenerationTest {
    @Test
    fun onlyApiKeyUploadsVideoAndSiwcOmitsAudioAndExplainsCapabilityErrors() = runBlocking {
        val params = TextGenerationParams(model = Model(
            modelId = "gpt-6.3-astra", inputModalities = listOf(Modality.TEXT, Modality.AUDIO, Modality.VIDEO),
        ))
        val input = UIMessage(role = MessageRole.USER, parts = listOf(
            UIMessagePart.Text("解释"),
            UIMessagePart.Video("data:video/mp4;base64,VklERU8="),
            UIMessagePart.Audio("data:audio/wav;base64,UklGRg=="),
        ))
        for (mode in listOf(OpenAIAuthMode.API_KEY, OpenAIAuthMode.CHATGPT_SIWC, OpenAIAuthMode.CODEX_OAUTH)) {
            val paths = mutableListOf<String>()
            val client = HttpClient(MockEngine { request ->
                paths.add(request.url.encodedPath)
                val raw = request.body.toByteArray().decodeToString()
                if (request.url.encodedPath == "/v1/files") {
                    assertEquals("Bearer sk-test", request.headers[HttpHeaders.Authorization])
                    assertTrue(raw.contains("user_data") && raw.contains("video/mp4") && raw.contains("VIDEO"))
                    respond("""{"id":"file-test"}""")
                } else {
                    val body = Json.parseToJsonElement(raw).jsonObject
                    val content = body["input"]!!.jsonArray.last().jsonObject["content"]!!.jsonArray
                    if (mode == OpenAIAuthMode.CHATGPT_SIWC) {
                        assertTrue("input_audio" !in raw && "data:audio" !in raw)
                        assertTrue(content.last().jsonObject["text"]!!.jsonPrimitive.content.contains("历史音频附件"))
                    } else {
                        assertEquals("data:audio/wav;base64,UklGRg==", content.last().jsonObject["audio_url"]!!.jsonPrimitive.content)
                    }
                    if (mode == OpenAIAuthMode.API_KEY) {
                        assertEquals(Json.parseToJsonElement("""{"type":"input_video_reference","execution":"server","file_id":"file-test"}"""), content[1])
                        assertEquals(Json.parseToJsonElement("""[{"type":"video_read","execution":"server"}]"""), body["tools"])
                        respond("""{"status":"completed","output_text":"ok","output":[]}""")
                    } else {
                        assertTrue("video_read" !in raw && "input_video_reference" !in raw)
                        respond("""{"error":{"code":"subscription_sharing_unsupported_capability","param":"input","type":"invalid_request_error","message":"User subscription sharing supports text, image, and file input."}}""", HttpStatusCode.BadRequest)
                    }
                }
            })
            val provider = OpenAIKmpProvider(client, client)
            val setting = ProviderSetting.OpenAI(apiKey = "sk-test", baseUrl = "https://api.openai.com/v1",
                useResponseApi = true, authMode = mode)
            try {
                if (mode == OpenAIAuthMode.API_KEY) {
                    provider.generateText(setting, listOf(input), params)
                    assertEquals(listOf("/v1/files", "/v1/responses"), paths)
                } else {
                    val error = assertFailsWith<Exception> { provider.generateText(setting, listOf(input), params) }
                    if (mode == OpenAIAuthMode.CHATGPT_SIWC) {
                        assertEquals("ChatGPT 官方登录不支持这类输入，请移除相关附件或切换到 OpenAI API Key。", error.message)
                    }
                    assertEquals(listOf("/v1/responses"), paths)
                }
            } finally {
                client.close()
            }
        }
    }

    @Test
    fun failedResponseSurfacesProviderMessageDespiteHttpSuccess() = runBlocking {
        val error = assertFailsWith<IllegalStateException> {
            generate("""{"status":"failed","error":{"message":"upstream unavailable"},"output":[]}""")
        }

        assertTrue(error.message.orEmpty().contains("upstream unavailable"))
    }

    @Test
    fun contentFilteredResponseFailsDespitePartialOutput() = runBlocking {
        val error = assertFailsWith<IllegalStateException> {
            generate(
                """{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Partial reply"}]}]}"""
            )
        }

        assertTrue(error.message.orEmpty().contains("content_filter"))
    }

    @Test
    fun completedResponseReturnsTextAndUsage() = runBlocking {
        val result = generate(
            """{"id":"resp_completed","model":"gpt-5.4","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Complete reply"}]}],"usage":{"input_tokens":10,"output_tokens":2,"total_tokens":12}}"""
        )

        assertEquals("Complete reply", result.outputText())
        assertEquals(10, result.usage?.promptTokens)
        assertEquals(2, result.usage?.completionTokens)
        assertEquals(null, result.choices.single().finishReason)
    }

    @Test
    fun outputCapReturnsPartialTextAndExplicitLimitFinishReason() = runBlocking {
        val result = generate(
            """{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Partial reply"}]}]}"""
        )

        assertEquals("Partial reply", result.outputText())
        assertEquals("max_output_tokens", result.choices.single().finishReason)
    }

    @Test
    fun chatCompletionGenerationExtractsArrayContentBlocks() = runBlocking {
        val result = generateChatCompletion(
            """{"id":"chat_blocks","model":"gpt-5.4","choices":[{"index":0,"message":{"role":"assistant","content":[{"type":"text","text":"{\"memories\":[]}"}]},"finish_reason":"stop"}]}"""
        )

        assertEquals("""{"memories":[]}""", result.choices.single().message!!.toText())
    }

    @Test
    fun responsesGenerationExtractsStringMessageContentAndTopLevelOutputText() = runBlocking {
        val fromStringContent = generate(
            """{"id":"resp_str","model":"gpt-5.4","status":"completed","output":[{"type":"message","role":"assistant","content":"{\"memories\":[]}"}]}"""
        )
        assertEquals("""{"memories":[]}""", fromStringContent.choices.single().message!!.toText())

        val fromTopLevelOutputText = generate(
            """{"id":"resp_top","model":"gpt-5.4","status":"completed","output":[],"output_text":"{\"memories\":[]}"}"""
        )
        assertEquals("""{"memories":[]}""", fromTopLevelOutputText.choices.single().message!!.toText())
    }

    private suspend fun generateChatCompletion(responseBody: String): MessageChunk {
        val client = HttpClient(MockEngine { request ->
            assertEquals("/v1/chat/completions", request.url.encodedPath)
            respond(
                content = responseBody,
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        })
        try {
            return OpenAIKmpProvider(client, client).generateText(
                ProviderSetting.OpenAI(
                    apiKey = "sk-test",
                    baseUrl = "https://api.openai.com/v1",
                    authMode = OpenAIAuthMode.API_KEY,
                    useResponseApi = false,
                ),
                listOf(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("Hello")))),
                TextGenerationParams(model = Model(modelId = "gpt-5.4")),
            )
        } finally {
            client.close()
        }
    }

    private suspend fun generate(responseBody: String): MessageChunk {
        val client = HttpClient(MockEngine { request ->
            assertEquals("/v1/responses", request.url.encodedPath)
            respond(
                content = responseBody,
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        })
        try {
            return OpenAIKmpProvider(client, client).generateText(
                ProviderSetting.OpenAI(
                    apiKey = "sk-test",
                    baseUrl = "https://api.openai.com/v1",
                    authMode = OpenAIAuthMode.API_KEY,
                    useResponseApi = true,
                ),
                listOf(UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("Hello")))),
                TextGenerationParams(model = Model(modelId = "gpt-5.4")),
            )
        } finally {
            client.close()
        }
    }

    private fun MessageChunk.outputText(): String =
        choices.single().message!!.parts.filterIsInstance<UIMessagePart.Text>().joinToString("") { it.text }
}

package app.amber.ai.provider.openai

import app.amber.ai.provider.ModelType
import app.amber.ai.provider.ProviderSetting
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

class OpenAIModelDiscoveryTest {
    @Test
    fun apiKeyDiscoveryClassifiesAllOpenAIImageModelPrefixes() = runBlocking {
        val engine = MockEngine {
            respond(
                content = """
                    {"data":[
                      {"id":"gpt-5.4"},
                      {"id":"gpt-image-2.5"},
                      {"id":"gpt-image-2.5-sunburst"},
                      {"id":"gpt-image-2.5-flare"},
                      {"id":"chatgpt-image-2.5"},
                      {"id":"qwen-image-3.5"},
                      {"id":"gemini-nano-banana-3"},
                      {"id":"google/gemini-nano-banana-2.1"},
                      {"id":"gemini-3.1-flash-image-preview"},
                      {"id":"dashscope/qwen-image-3.0-pro"},
                      {"id":"moonshot/QWEN-IMAGE-2.0"},
                      {"id":"legacy-model"}
                    ]}
                """.trimIndent(),
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        }
        val client = HttpClient(engine)
        try {
            val models = OpenAIKmpProvider(client, client).listModelsWithHeadersOrThrow(
                ProviderSetting.OpenAI(
                    apiKey = "sk-test",
                    baseUrl = "https://api.openai.com/v1",
                ),
                emptyList(),
            )

            assertEquals(ModelType.CHAT, models.single { it.modelId == "gpt-5.4" }.type)
            assertEquals(
                setOf(
                    "gpt-image-2.5",
                    "gpt-image-2.5-sunburst",
                    "gpt-image-2.5-flare",
                    "chatgpt-image-2.5",
                    "qwen-image-3.5",
                    "gemini-nano-banana-3",
                    "google/gemini-nano-banana-2.1",
                    "gemini-3.1-flash-image-preview",
                    "dashscope/qwen-image-3.0-pro",
                    "moonshot/QWEN-IMAGE-2.0",
                ),
                models.filter { it.type == ModelType.IMAGE }.map { it.modelId }.toSet(),
            )
            assertEquals(ModelType.CHAT, models.single { it.modelId == "legacy-model" }.type)
        } finally {
            client.close()
        }
    }

    @Test
    fun siwcDiscoveryFiltersVisibilityListPreservesOrderAndUsesDisplayNameAndSlug() = runBlocking {
        var requestedUrl: String? = null
        var authHeaders: List<String>? = null
        val engine = MockEngine { request ->
            requestedUrl = request.url.toString()
            authHeaders = request.headers.getAll(HttpHeaders.Authorization)
            respond(
                content = """
                    {"models":[
                      {"slug":"gpt-5.4","display_name":"GPT-5.4","visibility":"list","context_window":400000,"input_modalities":["text","image"]},
                      {"slug":"internal-hidden","display_name":"Internal","visibility":"hide"},
                      {"slug":"gpt-5.4-mini","display_name":"GPT-5.4 mini","visibility":"list","input_modalities":["text"]},
                      {"slug":"unlisted-preview","display_name":"Unlisted","visibility":"unlisted"},
                      {"slug":"gpt-5.4-codex","display_name":"","visibility":"list"}
                    ]}
                """.trimIndent(),
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        }
        val client = HttpClient(engine)
        try {
            val models = OpenAIKmpProvider(client, client).listModelsWithHeadersOrThrow(
                ProviderSetting.OpenAI(
                    apiKey = "siwc-access-token",
                    baseUrl = "https://custom.ignored.example/v1",
                    authMode = app.amber.ai.provider.OpenAIAuthMode.CHATGPT_SIWC,
                ),
                listOf(app.amber.ai.provider.CustomHeader("authorization", "Bearer old-api-key")),
            )

            assertEquals("https://api.openai.com/v1/models", requestedUrl)
            assertEquals(listOf("Bearer siwc-access-token"), authHeaders)
            assertEquals(listOf("gpt-5.4", "gpt-5.4-mini", "gpt-5.4-codex"), models.map { it.modelId })
            assertEquals(listOf("GPT-5.4", "GPT-5.4 mini", "gpt-5.4-codex"), models.map { it.displayName })
            assertEquals(400000, models[0].contextWindowTokens)
        } finally {
            client.close()
        }
    }

    @Test
    fun magpieDiscoveryParsesRichMetadataAndOmitsAuthHeaderWhenApiKeyIsBlank() = runBlocking {
        var authHeaders: List<String>? = null
        val engine = MockEngine { request ->
            authHeaders = request.headers.getAll(HttpHeaders.Authorization)
            respond(
                content = """
                    {"data":[
                      {
                        "id":"group/never-stuck",
                        "display_name":"锵锵锵锵",
                        "magpie_label":"锵锵锵锵 · routing group",
                        "context_window":500000,
                        "context_length":500000,
                        "max_input_tokens":500000,
                        "max_output_tokens":128000,
                        "modalities":{"input":["text","image"]},
                        "reasoning":true,
                        "reasoning_levels":["xhigh"],
                        "tool_call":true
                      },
                      {
                        "id":"minimax-cn/MiniMax-M2.7",
                        "display_name":"MiniMax-M2.7",
                        "magpie_label":"MiniMax-M2.7 · MiniMax (China)",
                        "context_length":204800,
                        "max_output_tokens":131072,
                        "modalities":{"input":["text"]},
                        "reasoning":false,
                        "reasoning_levels":[],
                        "tool_call":true
                      }
                    ]}
                """.trimIndent(),
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        }
        val client = HttpClient(engine)
        try {
            val models = OpenAIKmpProvider(client, client).listModelsWithHeadersOrThrow(
                ProviderSetting.OpenAI(
                    apiKey = "",
                    baseUrl = "http://127.0.0.1:3425/v1",
                ),
                emptyList(),
            )

            assertEquals(null, authHeaders)
            assertEquals(2, models.size)
            val group = models[0]
            assertEquals("group/never-stuck", group.modelId)
            assertEquals("锵锵锵锵", group.displayName)
            assertEquals("锵锵锵锵 · routing group", group.metadataLabel)
            assertEquals(500000, group.contextWindowTokens)
            assertEquals(128000, group.maxOutputTokens)
            assertEquals(listOf(app.amber.ai.provider.Modality.TEXT, app.amber.ai.provider.Modality.IMAGE), group.inputModalities)
            assertEquals(listOf("xhigh"), group.supportedReasoningLevels)
            assertEquals(true, app.amber.ai.provider.ModelAbility.REASONING in group.abilities)
            assertEquals(true, app.amber.ai.provider.ModelAbility.TOOL in group.abilities)

            val single = models[1]
            assertEquals("MiniMax-M2.7", single.displayName)
            assertEquals(204800, single.contextWindowTokens)
            assertEquals(131072, single.maxOutputTokens)
            assertEquals(listOf(app.amber.ai.provider.Modality.TEXT), single.inputModalities)
        } finally {
            client.close()
        }
    }
}

package app.amber.ai.provider.openai

import app.amber.ai.core.InputSchema
import app.amber.ai.core.MessageRole
import app.amber.ai.core.PromptTranscript
import app.amber.ai.core.PromptTranscriptCapabilities
import app.amber.ai.core.PromptTranscriptEvent
import app.amber.ai.core.PromptTranscriptView
import app.amber.ai.core.PromptToolDeclaration
import app.amber.ai.core.ReasoningLevel
import app.amber.ai.core.TokenUsage
import app.amber.ai.provider.BuiltInTools
import app.amber.ai.provider.CustomBody
import app.amber.ai.provider.CustomHeader
import app.amber.ai.provider.ImageGenerationParams
import app.amber.ai.provider.Model
import app.amber.ai.provider.Modality
import app.amber.ai.provider.isOpenAiGpt6
import app.amber.ai.provider.ModelAbility
import app.amber.ai.provider.ModelType
import app.amber.ai.provider.OpenAIBrand
import app.amber.ai.provider.OpenAIAuthMode
import app.amber.ai.provider.OpenCodeRequestHeaders
import app.amber.ai.provider.Provider
import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.provider.openAIResponsesReasoningEffort
import app.amber.ai.provider.planOpenAICompatibleThinking
import app.amber.ai.provider.putOpenAICompatibleThinking
import app.amber.ai.provider.resolveOpenAIRequestHeaders
import app.amber.ai.provider.providers.PartGroup
import app.amber.ai.provider.providers.groupPartsByToolBoundary
import app.amber.ai.registry.ModelRegistry
import app.amber.ai.util.parseErrorDetail
import app.amber.ai.ui.ImageGenerationResult
import app.amber.ai.ui.MessageChunk
import app.amber.ai.ui.MessageStreamAccumulator
import app.amber.ai.ui.RESPONSES_ITEM_ID_METADATA_KEY
import app.amber.ai.ui.STREAM_TOOL_INDEX_METADATA_KEY
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessageAnnotation
import app.amber.ai.ui.UIMessageChoice
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.ui.historicalPlaceholderText
import io.ktor.client.HttpClient
import io.ktor.client.request.forms.MultiPartFormDataContent
import io.ktor.client.request.forms.formData
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.contentType
import io.ktor.http.isSuccess
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonArrayBuilder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlin.io.encoding.Base64
import kotlin.uuid.Uuid

/**
 * KMP OpenAI-compatible chat provider. Implements [Provider] for
 * [ProviderSetting.OpenAI], supporting text streaming / generation and model
 * listing over the `/chat/completions` and `/models` endpoints.
 *
 * Its JSON shaping and parsing are engine-agnostic so it compiles and runs on
 * iOS via the Ktor Darwin engine. Host-specific sampling/reasoning quirks are
 * intentionally omitted from this baseline OpenAI-compatible implementation.
 */
/// Responses API 的 `incomplete_details.reason`:输出写满了调用方设定的上限。
/// 这是正常终态而非失败,见 `throwIfResponsesTerminalFailure`。
private const val RESPONSES_OUTPUT_CAP_REASON = "max_output_tokens"
private val OFFICIAL_OPENAI_AUDIO_FORMATS = setOf("wav", "mp3")

/**
 * OpenCode Go/Zen and Meta serve `muse-spark*` only on `/v1/responses`.
 * Completions streaming for those IDs can deliver the full reply and then close
 * without `finish_reason` / `[DONE]`, which Amber reports as a follow-on error.
 * Do not flip the whole provider to Responses: sibling models on the same
 * OpenCode entry (DeepSeek, MiMo) stay on Completions.
 */
private const val SIWC_UNSUPPORTED_CAPABILITY =
    "ChatGPT 官方登录不支持这类输入，请移除相关附件或切换到 OpenAI API Key。"
private const val CHATGPT_SIWC_API_BASE_URL = "https://api.openai.com/v1"
internal const val CHATGPT_SIWC_RESPONSES_URL = "$CHATGPT_SIWC_API_BASE_URL/responses"
internal const val CHATGPT_SIWC_USAGE_SETTINGS_URL = "https://chatgpt.com/settings/usage"
private val CHATGPT_SIWC_RESERVED_HEADERS = setOf(
    "authorization", "api-key", "x-api-key", "chatgpt-account-id", "originator", "openai-beta",
)

private val CHATGPT_SIWC_UNSUPPORTED_FIELDS = setOf(
    "background",
    "conversation",
    "max_output_tokens",
    "max_tool_calls",
    "metadata",
    "moderation",
    "multi_agent",
    "previous_response_id",
    "prompt",
    "prompt_cache_retention",
    "safety_identifier",
    "temperature",
    "top_logprobs",
    "top_p",
    "truncation",
    "user",
)

private val CHATGPT_SIWC_UNSUPPORTED_HOSTED_TOOL_TYPES = setOf(
    "image_generation",
    "video_read",
    "file_search",
    "code_interpreter",
    "computer",
    "computer_use",
    "computer_use_preview",
    "mcp",
    "tool_search",
    "programmatic_tool_calling",
)

internal fun usesOpenAIResponsesApi(
    providerSetting: ProviderSetting.OpenAI,
    modelId: String,
): Boolean {
    if (providerSetting.useResponseApi ||
        providerSetting.authMode == OpenAIAuthMode.CODEX_OAUTH ||
        providerSetting.authMode == OpenAIAuthMode.CHATGPT_SIWC
    ) return true
    val wireId = modelId.substringAfterLast('/').lowercase()
    return wireId.startsWith("muse-spark")
}

class OpenAIKmpProvider internal constructor(
    private val injectedHttpClient: HttpClient?,
    private val injectedSseClient: HttpClient?,
) : Provider<ProviderSetting.OpenAI> {
    /** Public no-arg initializer retained for Swift/Kotlin consumers. */
    constructor() : this(null, null)

    private val json = Json { ignoreUnknownKeys = true }

    // Engine is resolved per-platform at runtime (Darwin on iOS, JVM default on JVM).
    private val sseClient by lazy { injectedSseClient ?: HttpClient { } }
    private val httpClient by lazy { injectedHttpClient ?: HttpClient { } }

    // The Provider.listModels contract is NOT annotated @Throws, so a thrown error
    // here would NOT bridge to Swift and would abort the process (SIGABRT) on iOS
    // (Kotlin/Native), instead of surfacing as a catchable error. Swallow failures
    // and return an empty list so callers degrade gracefully. This matters for codex
    // providers, whose apiKey is empty (the bearer is the OAuth token, injected only
    // for chat requests), so a `/models` call here always 401s.
    override suspend fun listModels(providerSetting: ProviderSetting.OpenAI): List<Model> {
        return runCatching { listModelsOrThrow(providerSetting) }.getOrDefault(emptyList())
    }

    /** Swift-facing model listing for explicit connection tests. */
    @Throws(Throwable::class)
    suspend fun listModelsOrThrow(providerSetting: ProviderSetting.OpenAI): List<Model> {
        return listModelsWithHeadersOrThrow(providerSetting, emptyList())
    }

    @Throws(Throwable::class)
    suspend fun listModelsWithHeadersOrThrow(
        providerSetting: ProviderSetting.OpenAI,
        extraHeaders: List<CustomHeader>,
    ): List<Model> {
        val isSiwc = providerSetting.authMode == OpenAIAuthMode.CHATGPT_SIWC
        val url = if (isSiwc) {
            "$CHATGPT_SIWC_API_BASE_URL/models"
        } else {
            "${providerSetting.baseUrl}/models"
        }
        val response = httpClient.get(url) {
            configureAuth(providerSetting, extraHeaders)
        }
        val body = response.bodyAsText()
        if (!response.status.isSuccess()) {
            if (isSiwc) {
                siwcFriendlyErrorMessageFromText(body)
                    ?.let { throw IllegalStateException(it) }
            }
            throw Exception("OpenAI model listing failed: ${response.status.value} ${body.take(1200)}")
        }
        val bodyJson = json.parseToJsonElement(body).jsonObject
        if (isSiwc) {
            return parseSiwcModelsResponse(bodyJson)
        }
        val data = bodyJson["data"]?.arr()
            ?: throw Exception("OpenAI model listing response is missing data")
        return data.mapNotNull { modelJson ->
            val modelObj = modelJson.obj() ?: return@mapNotNull null
            val id = modelObj.str("id")?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val displayName = modelObj.str("display_name")?.trim()?.takeIf { it.isNotEmpty() } ?: id
            val metadataLabel = modelObj.str("magpie_label")?.trim()?.takeIf { it.isNotEmpty() }
            val declaredModalities = (
                modelObj["modalities"]?.obj()?.get("input")?.arr()
                    ?: modelObj["input_modalities"]?.arr()
                )?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull?.trim()?.lowercase() }
                .orEmpty()
            val inputModalities = if (declaredModalities.isNotEmpty()) {
                buildList {
                    if ("text" in declaredModalities) add(Modality.TEXT)
                    if ("image" in declaredModalities) add(Modality.IMAGE)
                    if ("audio" in declaredModalities) add(Modality.AUDIO)
                    if ("video" in declaredModalities) add(Modality.VIDEO)
                }.ifEmpty { ModelRegistry.MODEL_INPUT_MODALITIES.getData(id) }
            } else {
                ModelRegistry.MODEL_INPUT_MODALITIES.getData(id)
            }
            val declaredReasoningLevels = parseDeclaredReasoningLevels(modelObj)
            val abilities = ModelRegistry.MODEL_ABILITIES.getData(id).toMutableSet()
            if (modelObj.bool("tool_call") == true) {
                abilities += ModelAbility.TOOL
            }
            if (modelObj.bool("reasoning") == true || !declaredReasoningLevels.isNullOrEmpty()) {
                abilities += ModelAbility.REASONING
            }
            val contextWindow = listOf(
                modelObj.int("context_window"),
                modelObj.int("context_length"),
                modelObj.int("max_input_tokens"),
            ).firstOrNull { it != null && it > 0 }
            val maxOutputTokens = modelObj.int("max_output_tokens")?.takeIf { it > 0 }
            Model(
                modelId = id,
                displayName = displayName,
                type = if (isOpenAIImageModelId(id)) ModelType.IMAGE else ModelType.CHAT,
                inputModalities = inputModalities,
                abilities = abilities.toList(),
                contextWindowTokens = contextWindow,
                maxOutputTokens = maxOutputTokens,
                metadataLabel = metadataLabel,
                supportedReasoningLevels = declaredReasoningLevels,
            )
        }
    }

    private fun parseDeclaredReasoningLevels(modelObj: JsonObject): List<String>? {
        val fromStrings = modelObj["reasoning_levels"]?.arr()
            ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull?.trim()?.lowercase()?.takeIf(String::isNotEmpty) }
        val fromObjects = modelObj["supported_reasoning_levels"]?.arr()
            ?.mapNotNull { it.obj()?.str("effort")?.trim()?.lowercase()?.takeIf(String::isNotEmpty) }
        val raw = when {
            fromStrings != null -> fromStrings
            fromObjects != null -> fromObjects
            else -> return null
        }
        return raw.distinct()
    }

    internal fun parseSiwcModelsResponse(bodyJson: JsonObject): List<Model> {
        val models = bodyJson["models"]?.arr()
            ?: throw Exception("OpenAI SIWC model listing response is missing models")
        return models.mapNotNull { entry ->
            val modelObj = entry.obj() ?: return@mapNotNull null
            if (modelObj.str("visibility") != "list") return@mapNotNull null
            val slug = modelObj.str("slug")?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val displayName = modelObj.str("display_name")?.trim()?.takeIf { it.isNotEmpty() } ?: slug
            val declaredModalities = modelObj["input_modalities"]?.arr()
                ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull?.lowercase() }
                .orEmpty()
            val inputModalities = if (declaredModalities.isNotEmpty()) {
                buildList {
                    if ("text" in declaredModalities) add(Modality.TEXT)
                    if ("image" in declaredModalities) add(Modality.IMAGE)
                }.ifEmpty { ModelRegistry.MODEL_INPUT_MODALITIES.getData(slug) }
            } else {
                ModelRegistry.MODEL_INPUT_MODALITIES.getData(slug)
            }
            Model(
                modelId = slug,
                displayName = displayName,
                type = if (isOpenAIImageModelId(slug)) ModelType.IMAGE else ModelType.CHAT,
                inputModalities = inputModalities,
                abilities = ModelRegistry.MODEL_ABILITIES.getData(slug),
                contextWindowTokens = modelObj.int("context_window")
                    ?: ModelRegistry.MODEL_CONTEXT_WINDOW.getData(slug),
            )
        }
    }

    private fun isOpenAIImageModelId(modelId: String): Boolean =
        modelId.startsWith("gpt-image-", ignoreCase = true) ||
            modelId.startsWith("chatgpt-image-", ignoreCase = true)

    // @Throws is REQUIRED for the Swift-facing suspend boundary: without it, a
    // thrown exception (HTTP error, parse failure) is treated by Kotlin/Native as
    // an UNHANDLED exception and aborts the whole process (SIGABRT) instead of
    // bridging to Swift as a catchable error. The iOS deep-read / sub-agent paths
    // call this via `try await`; the annotation lets their do/catch actually run.
    @Throws(Throwable::class)
    override suspend fun generateText(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
    ): MessageChunk {
        if (usesOpenAIResponsesApi(providerSetting, params.model.modelId)) {
            return responsesGenerateText(providerSetting, messages, params)
        }
        val requestBody = buildChatCompletionRequest(providerSetting, messages, params, stream = false)
        val url = "${providerSetting.baseUrl}${providerSetting.chatCompletionsPath}"
        val response = httpClient.post(url) {
            contentType(ContentType.Application.Json)
            configureGenerationAuth(providerSetting, messages, params.customHeaders)
            setBody(json.encodeToString(requestBody))
        }
        if (!response.status.isSuccess()) {
            val errorBody = response.bodyAsText()
            throw Exception("OpenAI request failed: ${response.status.value} $errorBody")
        }
        val bodyJson = json.parseToJsonElement(response.bodyAsText()).jsonObject
        val id = bodyJson.str("id").orEmpty()
        val model = bodyJson.str("model").orEmpty()
        val choice = bodyJson["choices"]?.arr()?.firstOrNull()?.obj()
            ?: error("choices is null")
        val message = choice["message"]?.obj() ?: throw Exception("message is null")
        val recovery = mimoTextToolCallRecovery(providerSetting, params)
        val parsedMessage = parseMessage(message).let { recovery?.transformMessage(it) ?: it }
        val finishReason = if (recovery?.recoveredAny == true) "tool_calls" else choice.str("finish_reason") ?: "unknown"
        val usage = parseTokenUsage(bodyJson["usage"]?.obj())
        return MessageChunk(
            id = id,
            model = model,
            choices = listOf(
                UIMessageChoice(
                    index = 0,
                    delta = null,
                    message = parsedMessage,
                    finishReason = finishReason,
                )
            ),
            usage = usage,
        )
    }

    override suspend fun streamText(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
    ): Flow<MessageChunk> {
        if (usesOpenAIResponsesApi(providerSetting, params.model.modelId)) {
            return responsesStreamText(providerSetting, messages, params)
        }
        val requestBody = buildChatCompletionRequest(providerSetting, messages, params, stream = true)
        val url = "${providerSetting.baseUrl}${providerSetting.chatCompletionsPath}"
        val events = sseClient.sseFlow(url) {
            method = HttpMethod.Post
            contentType(ContentType.Application.Json)
            configureGenerationAuth(providerSetting, messages, params.customHeaders)
            setBody(json.encodeToString(requestBody))
        }
        val textToolRecovery = mimoTextToolCallRecovery(providerSetting, params)
        return flow {
            val terminal = OpenAIStreamTerminalState(OpenAIStreamKind.CHAT_COMPLETIONS)
            events.collect { event ->
                when (event) {
                    is SseEvent.Event -> {
                        parseChatCompletionStreamData(event.data, terminal).forEach {
                            emit(textToolRecovery?.transform(it) ?: it)
                        }
                    }

                    is SseEvent.Failure -> throw event.throwable ?: Exception("Stream failed")
                    is SseEvent.Closed -> terminal.requireCompleted()
                    is SseEvent.Open -> Unit
                }
            }
            textToolRecovery?.drain()?.let { emit(it) }
        }
    }

    override suspend fun generateImage(
        providerSetting: ProviderSetting,
        params: ImageGenerationParams,
    ): ImageGenerationResult = error("Image generation is not supported by OpenAIKmpProvider")

    /**
     * Swift-friendly streaming entry point that returns a cancellable [Job].
     *
     * Swift holds the returned [Job] and calls `job.cancel()` when the user stops
     * generation. This properly propagates cancellation through the Kotlin
     * coroutine → Flow → Ktor SSE → HTTP connection, unlike the
     * `Flow.collect(collector:)` bridge which does not propagate Swift Task
     * cancellation to the Kotlin side.
     *
     * [onChunk] is called sequentially from a background dispatcher.
     * [onComplete] is called on normal stream completion.
     * [onError] is called if [streamText] or collection throws a non-cancellation error.
     * Neither [onComplete] nor [onError] is called on cancellation — Swift initiated
     * the cancel and should handle state transition itself.
     */
    fun streamTextCancellable(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
        onChunk: (MessageChunk) -> Unit,
        onComplete: () -> Unit,
        onError: (Throwable) -> Unit,
    ): Job {
        val scope = CoroutineScope(Dispatchers.Default)
        return scope.launch {
            try {
                val flow = streamText(providerSetting, messages, params)
                flow.collect { chunk ->
                    onChunk(chunk)
                }
                onComplete()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                onError(e)
            }
        }
    }

    // ---- request building ----

    internal fun buildChatCompletionRequest(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
        stream: Boolean = false,
    ): JsonObject = buildJsonObject {
        val host = hostOf(providerSetting.baseUrl)
        val isMiMo = isMiMoProvider(providerSetting, host, params.model.modelId)
        val capabilities = PromptTranscriptCapabilities.resolve(providerSetting, params.model)
        val transcript = PromptTranscript.resolve(
            messages = messages,
            tools = params.tools,
            nativeSystem = capabilities.systemUpdates,
        )
        val toolPlan = resolvePromptToolPlan(transcript, capabilities)
        put("model", params.model.modelId)
        put(
            "messages",
            buildMessages(
                messages = transcript.messages,
                transcript = transcript,
                capabilities = capabilities,
                toolPlan = toolPlan,
                model = params.model,
                isOfficialOpenAI = host == "api.openai.com",
                isMiMo = isMiMo,
                echoEmptyToolReasoning = providerSetting.brand == OpenAIBrand.DEEPSEEK || host.endsWith("deepseek.com"),
            ),
        )

        if (!params.model.modelId.isOpenAiGpt6()) {
            if (params.temperature != null) put("temperature", params.temperature)
            if (params.topP != null) put("top_p", params.topP)
        }
        if (params.maxTokens != null) put(if (isMiMo) "max_completion_tokens" else "max_tokens", params.maxTokens)

        put("stream", stream)
        if (stream) {
            put("stream_options", buildJsonObject { put("include_usage", true) })
        }

        // 已知支持 thinking 开关的模型（SiliconFlow 混合思考模型白名单），即使用户没给模型
        // 勾 reasoning 能力，reasoningLevel == OFF 时也必须显式下发关闭字段：否则服务端默认
        // 开思考，小说剧情同步等结构化任务会慢数倍。仅在 OFF 时放开，不替未声明能力的模型
        // 强行开启思考。
        val forceDisableThinking = params.reasoningLevel == ReasoningLevel.OFF &&
            host == "api.siliconflow.cn" &&
            params.model.modelId in siliconFlowThinkingModels
        if (params.model.abilities.contains(ModelAbility.REASONING) || forceDisableThinking) {
            if (host == "api.siliconflow.cn") {
                if (params.model.modelId in siliconFlowThinkingModels || forceDisableThinking) {
                    put("enable_thinking", params.reasoningLevel.isEnabled)
                }
            } else {
                putOpenAICompatibleThinking(
                    planOpenAICompatibleThinking(
                        host = host,
                        brand = providerSetting.brand,
                        modelId = params.model.modelId,
                        level = params.reasoningLevel,
                    ),
                )
            }
        }
        // MiniMax 默认把思考写成正文里的 `<think>…</think>`，会原样显示给用户。reasoning_split 让思考
        // 改走 reasoning_content；历史回传沿用 reasoning_content 即可（已实测 M3 能读到）。
        // 不看 REASONING 能力：模型没勾能力时 M3 照样会思考。
        if (providerSetting.brand == OpenAIBrand.MINIMAX ||
            host.endsWith("minimaxi.com") ||
            host.endsWith("minimax.io")
        ) {
            put("reasoning_split", true)
        }

        if (toolPlan.requestTools.isNotEmpty()) {
            putJsonArray("tools") {
                toolPlan.requestTools.forEach { add(it.toChatCompletionTool(strict = isMiMo)) }
            }
        }
        if (toolPlan.requestTools.isNotEmpty() || hasInlineToolAdditions(transcript.messages, toolPlan)) {
            put("parallel_tool_calls", false)
        }
    }.mergeCustomBody(params.customBody)

    private fun buildMessages(
        messages: List<UIMessage>,
        transcript: PromptTranscriptView,
        capabilities: PromptTranscriptCapabilities,
        toolPlan: PromptToolPlan,
        model: Model,
        isOfficialOpenAI: Boolean = false,
        isMiMo: Boolean = false,
        echoEmptyToolReasoning: Boolean = false,
    ): JsonArray = buildJsonArray {
        val uploadable = messages.filter {
            it.isValidToUpload() || (it.role == MessageRole.SYSTEM && PromptTranscript.event(it) != null)
        }
        val lastUserIndex = uploadable.indexOfLast { it.role == MessageRole.USER }
        uploadable.forEachIndexed { index, message ->
            if (message.role == MessageRole.ASSISTANT) {
                // reasoning_content 默认只在「最后一条用户消息之后的当前轮」回传;历史里的思考不回传。
                // 否则带思考 + tool_calls 的 assistant 消息被重发时,严格网关(DeepSeek 系)
                // 会把请求体里不该出现的 reasoning_content 判为非法 → HTTP 500。对齐 Android 的 gating。
                // MiMo 官方文档要求思考模式多轮工具调用保留全部历史 reasoning_content，故全量回传。
                val currentTurn = isMiMo || index > lastUserIndex
                addAssistantMessages(
                    message,
                    includeReasoning = currentTurn,
                    // DeepSeek 思考模式下，当前轮 tool_calls 必须带 reasoning_content；模型返回空思考时也要回传空串，否则 400。
                    echoEmptyToolReasoning = currentTurn && echoEmptyToolReasoning,
                )
            } else {
                val event = PromptTranscript.event(message)
                if (message.role == MessageRole.SYSTEM && transcript.hasTranscript &&
                    capabilities.toolAdditions && toolPlan.inlineAdditions &&
                    event != null && !event.initial && event.toolsAdded.isNotEmpty()
                ) {
                    add(buildJsonObject {
                        put("role", "system")
                        putJsonArray("tools") {
                            event.toolsAdded.forEach { add(it.toChatCompletionTool(strict = isMiMo)) }
                        }
                    })
                }
                if (message.role != MessageRole.SYSTEM || message.toText().isNotEmpty() || event == null) {
                    addNonAssistantMessage(message, model = model, isOfficialOpenAI = isOfficialOpenAI)
                }
            }
        }
    }

    private data class PromptToolPlan(
        val requestTools: List<PromptToolDeclaration>,
        val inlineAdditions: Boolean,
    )

    private fun resolvePromptToolPlan(
        view: PromptTranscriptView,
        capabilities: PromptTranscriptCapabilities,
        allowInlineAdditions: Boolean = true,
    ): PromptToolPlan {
        val canKeepInitialPrefix = view.hasTranscript &&
            (capabilities.toolAdditions || capabilities.responsesToolSearch) &&
            !view.hasNonAdditiveToolChanges &&
            !view.hasToolRedefinitions
        return PromptToolPlan(
            requestTools = if (canKeepInitialPrefix) view.initialTools else view.currentTools,
            inlineAdditions = canKeepInitialPrefix && capabilities.toolAdditions && allowInlineAdditions,
        )
    }

    private fun hasInlineToolAdditions(
        messages: List<UIMessage>,
        toolPlan: PromptToolPlan,
    ): Boolean = toolPlan.inlineAdditions && messages.any { message ->
        message.role == MessageRole.SYSTEM && PromptTranscript.event(message)?.let {
            !it.initial && it.toolsAdded.isNotEmpty()
        } == true
    }

    /**
     * [strict]：MiMo 的 `function.strict`（默认 false）让服务端按 schema 约束工具调用的生成，
     * 减少模型手写 XML 工具调用时漏闭合标签、被网关当正文返回的情况。
     */
    private fun PromptToolDeclaration.toChatCompletionTool(strict: Boolean = false): JsonObject = buildJsonObject {
        put("type", "function")
        put("function", buildJsonObject {
            put("name", name)
            put("description", description)
            parameters?.let { schema ->
                put("parameters", json.encodeToJsonElement(InputSchema.serializer(), schema))
            }
            if (strict) put("strict", true)
        })
    }

    private fun PromptToolDeclaration.toResponsesTool(deferLoading: Boolean = false): JsonObject = buildJsonObject {
        put("type", "function")
        put("name", name)
        put("description", description)
        // Responses defaults strict=true when omitted, forcing every property to be required
        // and causing models to emit empty strings for mutually exclusive / optional arguments.
        if (name == "phone_act" || name == "phone_run_goal" || name == "phone_run_flow" ||
            name.startsWith("plugin_") || name.startsWith("plugin__") ||
            parameters.hasOptionalProperties()
        ) {
            put("strict", false)
        }
        parameters?.let { schema ->
            put("parameters", json.encodeToJsonElement(InputSchema.serializer(), schema))
        }
        if (deferLoading) put("defer_loading", true)
    }

    private fun InputSchema?.hasOptionalProperties(): Boolean {
        val obj = this as? InputSchema.Obj ?: return false
        if (obj.properties.isEmpty()) return false
        val required = obj.required.orEmpty().toSet()
        if (obj.properties.keys.any { it !in required }) return true
        return obj.properties.values.any { (it as? JsonObject)?.hasOptionalJsonProperties() == true }
    }

    private fun JsonObject.hasOptionalJsonProperties(): Boolean {
        val props = this["properties"] as? JsonObject
        if (props != null && props.isNotEmpty()) {
            val required = (this["required"] as? JsonArray)
                ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
                ?.toSet()
                .orEmpty()
            if (props.keys.any { it !in required }) return true
            if (props.values.any { (it as? JsonObject)?.hasOptionalJsonProperties() == true }) return true
        }
        val items = this["items"] as? JsonObject
        return items?.hasOptionalJsonProperties() == true
    }

    private fun JsonArrayBuilder.addAssistantMessages(
        message: UIMessage,
        includeReasoning: Boolean,
        echoEmptyToolReasoning: Boolean = false,
    ) {
        val groups = groupPartsByToolBoundary(message.parts)
        val contentBuffer = mutableListOf<UIMessagePart>()
        var reasoningPart: UIMessagePart.Reasoning? = null

        for (group in groups) {
            when (group) {
                is PartGroup.Content -> {
                    group.parts.filterIsInstance<UIMessagePart.Reasoning>().firstOrNull()
                        ?.let { reasoningPart = it }
                    group.parts.filterIsInstance<UIMessagePart.Text>().forEach { contentBuffer.add(it) }
                }

                is PartGroup.Tools -> {
                    // 防御:并行工具调用偶发 toolCallId 为空(流式分片未带 id 时),会让续写请求里
                    // tool_calls 的 id 与后续 tool 结果的 tool_call_id 全空/撞车,服务端据此返回 500。
                    // 为空 id 合成稳定唯一 id;同一个 id 同时用于 tool_call 与其结果,确保严格配对。
                    val resolved = group.tools.mapIndexed { i, tool ->
                        tool to tool.toolCallId.ifBlank { "call_${tool.streamIndex ?: i}_$i" }
                    }
                    buildAssistantMessageJson(contentBuffer, resolved, reasoningPart, includeReasoning, echoEmptyToolReasoning)?.let { add(it) }
                    contentBuffer.clear()
                    reasoningPart = null
                    resolved.forEach { (tool, id) ->
                        add(buildJsonObject {
                            put("role", "tool")
                            put("name", tool.toolName)
                            put("tool_call_id", id)
                            put(
                                "content",
                                tool.output.filterIsInstance<UIMessagePart.Text>()
                                    .joinToString("\n") { it.text }
                            )
                        })
                    }
                    val outputImages = group.tools
                        .flatMap { it.output.filterIsInstance<UIMessagePart.Image>() }
                        .mapNotNull { it.imageUrlBlock() }
                    if (outputImages.isNotEmpty()) {
                        add(buildJsonObject {
                            put("role", "user")
                            putJsonArray("content") { outputImages.forEach { add(it) } }
                        })
                    }
                }
            }
        }

        if (contentBuffer.isNotEmpty() || reasoningPart != null) {
            buildAssistantMessageJson(contentBuffer, emptyList(), reasoningPart, includeReasoning)?.let { add(it) }
        }
    }

    private fun buildAssistantMessageJson(
        contentParts: List<UIMessagePart>,
        tools: List<Pair<UIMessagePart.Tool, String>>,
        reasoningPart: UIMessagePart.Reasoning?,
        includeReasoning: Boolean,
        echoEmptyToolReasoning: Boolean = false,
    ): JsonObject? {
        val hasText = contentParts.any { it is UIMessagePart.Text && it.text.isNotBlank() }
        val reasoningText = if (includeReasoning) reasoningPart?.reasoning?.takeIf { it.isNotBlank() } else null
        if (!hasText && reasoningText == null && tools.isEmpty()) return null

        return buildJsonObject {
            put("role", "assistant")

            if (reasoningText != null) {
                put("reasoning_content", reasoningText)
            } else if (echoEmptyToolReasoning && tools.isNotEmpty()) {
                put("reasoning_content", "")
            }

            val texts = contentParts.filterIsInstance<UIMessagePart.Text>()
            when {
                texts.isEmpty() -> put("content", "")
                texts.size == 1 -> put("content", texts.first().text)
                else -> putJsonArray("content") {
                    texts.forEach { add(buildJsonObject { put("type", "text"); put("text", it.text) }) }
                }
            }

            if (tools.isNotEmpty()) {
                putJsonArray("tool_calls") {
                    tools.forEach { (tool, id) ->
                        add(buildJsonObject {
                            put("id", id)
                            put("type", "function")
                            put("function", buildJsonObject {
                                put("name", tool.toolName)
                                // 空/缺失参数补 "{}":arguments 必须是合法 JSON 字符串,空串会被网关判为非法。
                                put("arguments", tool.input.ifBlank { "{}" })
                            })
                        })
                    }
                }
            }
        }
    }

    private fun JsonArrayBuilder.addNonAssistantMessage(
        message: UIMessage,
        model: Model,
        isOfficialOpenAI: Boolean,
    ) {
        add(buildJsonObject {
            put("role", message.role.name.lowercase())
            val texts = message.parts.filterIsInstance<UIMessagePart.Text>()
            if (message.role == MessageRole.SYSTEM && texts.isNotEmpty()) {
                put("content", texts.joinToString("\n\n") { it.text })
                return@buildJsonObject
            }

            val allowAudio = Modality.AUDIO in model.inputModalities
            val allowVideo = !isOfficialOpenAI && Modality.VIDEO in model.inputModalities
            val hasMediaParts = message.parts.any {
                it is UIMessagePart.Image || it is UIMessagePart.Video || it is UIMessagePart.Audio
            }
            if (!hasMediaParts) {
                when {
                    texts.size == 1 -> put("content", texts.first().text)
                    texts.isEmpty() -> put("content", "")
                    else -> putJsonArray("content") {
                        texts.forEach { add(buildJsonObject { put("type", "text"); put("text", it.text) }) }
                    }
                }
                return@buildJsonObject
            }

            val blocks = buildList<JsonObject> {
                for (part in message.parts) {
                    when (part) {
                        is UIMessagePart.Text -> add(buildJsonObject {
                            put("type", "text")
                            put("text", part.text)
                        })

                        is UIMessagePart.Image -> part.imageUrlBlock()?.let(::add)

                        is UIMessagePart.Audio -> {
                            val block = if (allowAudio) part.inputAudioBlock(isOfficialOpenAI) else null
                            if (block != null) {
                                add(block)
                            } else {
                                add(buildJsonObject {
                                    put("type", "text")
                                    put("text", part.historicalPlaceholderText())
                                })
                            }
                        }

                        is UIMessagePart.Video -> {
                            val block = if (allowVideo) part.videoUrlBlock() else null
                            if (block != null) {
                                add(block)
                            } else {
                                add(buildJsonObject {
                                    put("type", "text")
                                    put("text", part.historicalPlaceholderText())
                                })
                            }
                        }

                        else -> Unit
                    }
                }
            }
            if (blocks.isEmpty()) {
                put("content", "")
            } else {
                putJsonArray("content") { blocks.forEach { add(it) } }
            }
        })
    }

    /** OpenAI image_url block from a `data:` base64 URL or an http(s) URL; null otherwise. */
    private fun UIMessagePart.Image.imageUrlBlock(): JsonObject? {
        if (!(url.startsWith("data:") || url.startsWith("http://") || url.startsWith("https://"))) return null
        return buildJsonObject {
            put("type", "image_url")
            put("image_url", buildJsonObject { put("url", url) })
        }
    }

    /** OpenAI-compatible video_url block from a `data:` base64 URL or an http(s) URL; null otherwise. */
    private fun UIMessagePart.Video.videoUrlBlock(): JsonObject? {
        if (!(url.startsWith("data:") || url.startsWith("http://") || url.startsWith("https://"))) return null
        return buildJsonObject {
            put("type", "video_url")
            put("video_url", buildJsonObject { put("url", url) })
        }
    }

    /**
     * OpenAI Chat Completions `input_audio` block.
     * Official `api.openai.com` accepts only `"wav"` and `"mp3"`; third-party gateways accept normalized extensions.
     * `data` MUST be raw base64 without any `data:...;base64,` prefix.
     */
    private fun UIMessagePart.Audio.inputAudioBlock(isOfficialOpenAI: Boolean): JsonObject? {
        if (!url.startsWith("data:")) return null
        val marker = ";base64,"
        val markerIdx = url.indexOf(marker)
        if (markerIdx < 0) return null
        val rawBase64 = url.substring(markerIdx + marker.length).trim()
        if (rawBase64.isEmpty()) return null
        val headerMime = url.substring("data:".length, markerIdx).substringBefore(';').trim()
        val format = normalizeOpenAIAudioFormat(headerMime.ifBlank { mime }, fileName)
        if (isOfficialOpenAI && format !in OFFICIAL_OPENAI_AUDIO_FORMATS) return null
        return buildJsonObject {
            put("type", "input_audio")
            put("input_audio", buildJsonObject {
                put("data", rawBase64)
                put("format", format)
            })
        }
    }

    private fun normalizeOpenAIAudioFormat(mimeType: String, fileName: String): String {
        val cleanMime = mimeType.substringBefore(';').trim().lowercase()
        when (cleanMime) {
            "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave" -> return "wav"
            "audio/mpeg", "audio/mp3" -> return "mp3"
            "audio/mp4", "audio/x-m4a", "audio/m4a" -> return "m4a"
            "audio/aac", "audio/x-aac" -> return "aac"
            "audio/ogg", "audio/opus", "audio/vorbis" -> return "ogg"
            "audio/flac", "audio/x-flac" -> return "flac"
            "audio/webm" -> return "webm"
        }
        return when (fileName.substringAfterLast('.', "").trim().lowercase()) {
            "wav", "wave" -> "wav"
            "mp3" -> "mp3"
            "m4a", "mp4" -> "m4a"
            "aac" -> "aac"
            "ogg", "oga", "opus" -> "ogg"
            "flac" -> "flac"
            "webm", "weba" -> "webm"
            else -> "mp3"
        }
    }

    // ---- response parsing ----

    internal fun parseChatCompletionStreamData(
        data: String,
        terminal: OpenAIStreamTerminalState = OpenAIStreamTerminalState(OpenAIStreamKind.CHAT_COMPLETIONS),
    ): List<MessageChunk> = terminal.observe(data).map(::parseStreamChunk)

    private fun parseStreamChunk(obj: JsonObject): MessageChunk {
        if (obj["error"] != null) {
            throw Exception("OpenAI stream error: ${obj["error"]}")
        }
        val id = obj.str("id").orEmpty()
        val model = obj.str("model").orEmpty()
        val choicesArr = obj["choices"]?.arr() ?: emptyList()
        val choiceList = buildList {
            if (choicesArr.isNotEmpty()) {
                val choice = choicesArr.first().obj() ?: return@buildList
                val message = choice["delta"]?.obj() ?: choice["message"]?.obj()
                if (message != null) {
                    val finishReason = choice.str("finish_reason") ?: "unknown"
                    add(UIMessageChoice(0, parseMessage(message), null, finishReason))
                }
            }
        }
        val usage = parseTokenUsage(obj["usage"]?.obj())
        return MessageChunk(id, model, choiceList, usage)
    }

    private fun parseMessage(jsonObject: JsonObject): UIMessage {
        val role = MessageRole.valueOf(jsonObject.str("role")?.uppercase() ?: "ASSISTANT")
        val content = jsonObject.extractResponsesMessageOutputText()
        val refusal = jsonObject.str("refusal") ?: jsonObject.extractResponsesMessageRefusalText()
        val reasoning = jsonObject.str("reasoning_content") ?: jsonObject.str("reasoning")
        val hasReasoningContent = jsonObject.containsKey("reasoning_content")
        val toolCalls = jsonObject["tool_calls"]?.arr() ?: emptyList()

        return UIMessage(
            role = role,
            parts = buildList {
                if (hasReasoningContent || !reasoning.isNullOrEmpty()) {
                    add(UIMessagePart.Reasoning(reasoning = reasoning.orEmpty(), finishedAt = null))
                }
                // 文本必须排在工具前：否则请求构建会把同一条回复拆成 tool_calls 和一条缺 reasoning_content 的纯文本 assistant。
                if (content.isNotEmpty()) add(UIMessagePart.Text(content))
                if (refusal.isNotEmpty()) add(UIMessagePart.Text(refusal))
                toolCalls.forEach { tc ->
                    val tcObj = tc.obj() ?: return@forEach
                    val toolCallIndex = tcObj.int("index")
                    val toolCallId = tcObj.str("id")
                    val fn = tcObj["function"]?.obj()
                    val toolName = fn?.str("name")
                    val arguments = fn?.str("arguments")
                    add(
                        UIMessagePart.Tool(
                            toolCallId = toolCallId ?: "",
                            toolName = toolName ?: "",
                            input = arguments ?: "",
                            output = emptyList(),
                            streamIndex = toolCallIndex,
                            metadata = toolCallIndex?.let {
                                buildJsonObject { put(STREAM_TOOL_INDEX_METADATA_KEY, it) }
                            },
                        )
                    )
                }
            },
            annotations = parseAnnotations(jsonObject["annotations"]?.arr() ?: emptyList()),
        )
    }

    private fun parseAnnotations(jsonArray: List<JsonElement>): List<UIMessageAnnotation> =
        jsonArray.mapNotNull { element ->
            val obj = element.obj() ?: return@mapNotNull null
            when (obj.str("type")) {
                "url_citation" -> {
                    val citation = obj["url_citation"]?.obj()
                    UIMessageAnnotation.UrlCitation(
                        title = citation?.str("title") ?: "",
                        url = citation?.str("url") ?: "",
                    )
                }

                else -> null
            }
        }

    private fun parseTokenUsage(obj: JsonObject?): TokenUsage? {
        if (obj == null) return null
        val promptCacheHit = obj.int("prompt_cache_hit_tokens")
        val promptCacheMiss = obj.int("prompt_cache_miss_tokens")
        val promptTokens = obj.int("prompt_tokens")
            ?: listOfNotNull(promptCacheHit, promptCacheMiss).takeIf { it.isNotEmpty() }?.sum()
            ?: 0
        return TokenUsage(
            promptTokens = promptTokens,
            completionTokens = obj.int("completion_tokens") ?: 0,
            totalTokens = obj.int("total_tokens") ?: 0,
            cachedTokens = obj["prompt_tokens_details"]?.obj()?.int("cached_tokens")
                ?: promptCacheHit ?: 0,
        )
    }

    private fun JsonObject.mergeCustomBody(customBody: List<CustomBody>): JsonObject {
        if (customBody.isEmpty()) return this
        return JsonObject(toMutableMap().apply { customBody.forEach { put(it.key, it.value) } })
    }

    internal fun resolveAuthenticationHeaders(
        providerSetting: ProviderSetting.OpenAI,
        extraHeaders: List<CustomHeader> = emptyList(),
    ): List<CustomHeader> {
        val token = providerSetting.apiKey
        if (providerSetting.authMode == OpenAIAuthMode.CHATGPT_SIWC) {
            val headers = resolveOpenAIRequestHeaders(providerSetting.authMode, extraHeaders).filterNot {
                it.name.lowercase() in CHATGPT_SIWC_RESERVED_HEADERS
            }
            return listOf(CustomHeader("Authorization", "Bearer $token")) + headers
        }
        val extra = resolveOpenAIRequestHeaders(providerSetting.authMode, extraHeaders)
        if (token.isBlank()) {
            return extra
        }
        val host = hostOf(providerSetting.baseUrl)
        val usesMimoApiKey = providerSetting.brand == OpenAIBrand.MIMO ||
            providerSetting.authMode == OpenAIAuthMode.MIMO_CODING_PLAN ||
            (host.startsWith("token-plan-") && host.endsWith("xiaomimimo.com"))
        val authentication = CustomHeader(
            name = if (usesMimoApiKey) "api-key" else "Authorization",
            value = if (usesMimoApiKey) token else "Bearer $token",
        )
        return listOf(authentication) + extra
    }

    private fun HttpRequestBuilder.configureAuth(
        providerSetting: ProviderSetting.OpenAI,
        extraHeaders: List<CustomHeader> = emptyList(),
    ) {
        resolveAuthenticationHeaders(providerSetting, extraHeaders)
            .forEach { header(it.name, it.value) }
    }

    private fun HttpRequestBuilder.configureGenerationAuth(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        extraHeaders: List<CustomHeader>,
    ) {
        configureAuth(
            providerSetting,
            OpenCodeRequestHeaders.forGeneration(
                baseUrl = providerSetting.baseUrl,
                messages = messages,
                customHeaders = extraHeaders,
            ),
        )
    }

    // ---- safe JsonElement accessors ----

    private fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull

    private fun JsonObject.int(key: String): Int? = (this[key] as? JsonPrimitive)?.intOrNull

    private fun JsonObject.bool(key: String): Boolean? = (this[key] as? JsonPrimitive)?.booleanOrNull

    private fun JsonElement?.obj(): JsonObject? = this as? JsonObject

    private fun JsonElement?.arr(): JsonArray? = this as? JsonArray

    // ========================================================================
    // OpenAI Responses API (`/responses`) support.
    //
    // Engine-agnostic Responses API implementation. Routed when
    // [usesOpenAIResponsesApi] is true
    // (`useResponseApi`, or Muse Spark which OpenCode/Meta only serve on
    // `/responses`); the `/chat/completions` path above is untouched. Platform deps removed:
    //  - host parsing uses a pure-Kotlin extractor (no java.net.URL)
    //  - all android.util.Log calls dropped
    //  - image_generation is omitted (no commonMain base64 encoder / image
    //    output type) — function_call / function_call_output tool calling is
    //    fully supported because the agent needs tools.
    // ========================================================================

    @Throws(Throwable::class)
    private suspend fun responsesGenerateText(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
    ): MessageChunk {
        // The Codex OAuth and Sign in with ChatGPT endpoints accept streaming
        // responses only, including one-shot callers such as WebMount vision.
        // Reuse the normal SSE parser and accumulator so terminal failures and
        // cancellation still propagate.
        if (providerSetting.authMode == OpenAIAuthMode.CODEX_OAUTH ||
            providerSetting.authMode == OpenAIAuthMode.CHATGPT_SIWC
        ) {
            val accumulator = MessageStreamAccumulator(
                listOf(UIMessage(role = MessageRole.ASSISTANT, parts = emptyList())),
                params.model,
            )
            var lastChunk: MessageChunk? = null
            var finishReason: String? = null
            responsesStreamText(providerSetting, messages, params).collect { chunk ->
                accumulator.append(chunk)
                lastChunk = chunk
                chunk.choices.firstOrNull()?.finishReason?.let { finishReason = it }
            }
            val message = accumulator.snapshot().last()
            return checkNotNull(lastChunk) { "OpenAI Responses stream returned no output" }.copy(
                choices = listOf(UIMessageChoice(0, null, message, finishReason)),
                usage = message.usage,
            )
        }
        val requestBody = prepareResponsesRequest(providerSetting, messages, params, stream = false)
        val url = "${providerSetting.baseUrl}/responses"
        val response = httpClient.post(url) {
            contentType(ContentType.Application.Json)
            configureGenerationAuth(providerSetting, messages, params.customHeaders)
            setBody(json.encodeToString(requestBody))
        }
        if (!response.status.isSuccess()) {
            throw Exception("OpenAI Responses request failed: ${response.status.value} ${response.bodyAsText()}")
        }
        val bodyJson = json.parseToJsonElement(response.bodyAsText()).jsonObject
        throwIfResponsesTerminalFailure(bodyJson, bodyJson.str("status"), "request")
        return parseResponseOutput(bodyJson)
    }

    private fun responsesStreamText(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
    ): Flow<MessageChunk> {
        val streamAssistantId = Uuid.random()
        val isChatGptSiwc = providerSetting.authMode == OpenAIAuthMode.CHATGPT_SIWC
        val url = if (isChatGptSiwc) {
            CHATGPT_SIWC_RESPONSES_URL
        } else {
            "${providerSetting.baseUrl}/responses"
        }
        return flow {
            val requestBody = prepareResponsesRequest(providerSetting, messages, params, stream = true)
            val events = sseClient.sseFlow(url) {
                method = HttpMethod.Post
                contentType(ContentType.Application.Json)
                configureGenerationAuth(providerSetting, messages, params.customHeaders)
                setBody(json.encodeToString(requestBody))
            }
            val terminal = OpenAIStreamTerminalState(
                if (isChatGptSiwc) OpenAIStreamKind.RESPONSES_SIWC else OpenAIStreamKind.RESPONSES,
            )
            events.collect { event ->
                when (event) {
                    is SseEvent.Event -> {
                        parseResponsesStreamData(event.data, providerSetting.authMode, terminal)
                            .forEach { emit(it.normalizeResponseStreamAssistant(streamAssistantId)) }
                    }

                    is SseEvent.Failure -> {
                        val failure = event.throwable ?: Exception("Stream failed")
                        if (isChatGptSiwc) {
                            siwcFriendlyErrorMessageFromText(failure.message)?.let { friendly ->
                                throw IllegalStateException(friendly, failure)
                            }
                        }
                        throw failure
                    }
                    is SseEvent.Closed -> terminal.requireCompleted()
                    is SseEvent.Open -> Unit
                }
            }
        }
    }

    internal fun parseResponsesStreamData(
        data: String,
        authMode: OpenAIAuthMode = OpenAIAuthMode.API_KEY,
        terminal: OpenAIStreamTerminalState = OpenAIStreamTerminalState(OpenAIStreamKind.RESPONSES),
    ): List<MessageChunk> =
        terminal.observe(data).mapNotNull { parseResponsesStreamObject(it, authMode) }

    internal fun parseResponsesStreamObject(
        obj: JsonObject,
        authMode: OpenAIAuthMode = OpenAIAuthMode.API_KEY,
    ): MessageChunk? {
        val error = obj["error"] ?: obj.takeIf { it.str("type") == "error" }
        error?.let { errorElement ->
            if (authMode == OpenAIAuthMode.CHATGPT_SIWC) {
                siwcFriendlyErrorMessage(errorElement.obj())?.let { throw IllegalStateException(it) }
            }
            throw errorElement.parseErrorDetail()
        }
        val status = when (obj.str("type")) {
            "response.incomplete" -> "incomplete"
            "response.failed" -> "failed"
            else -> null
        }
        throwIfResponsesTerminalFailure(obj["response"]?.obj(), status, "stream", authMode)
        return parseResponseDelta(obj)
    }

    private fun throwIfResponsesTerminalFailure(
        response: JsonObject?,
        status: String?,
        source: String,
        authMode: OpenAIAuthMode = OpenAIAuthMode.API_KEY,
    ) {
        when (status) {
            "incomplete" -> {
                val reason = response?.get("incomplete_details")?.obj()?.str("reason")
                // 写满 max_output_tokens 是协议正常终态,不是错误:已生成的内容
                // 完整可用,只是被调用方设定的上限截断。把它当异常抛,会让一段
                // 成功的长回复后面追加一条红色错误气泡并把本 run 记成 failed。
                // 这里放行,由 parseResponseDelta 转成 finishReason="length",与
                // Claude 的 stop_reason="max_tokens" 对称,交给下游既有的输出
                // 上限提示(reachedOutputLimit / outputLimitFailure)。
                // CHATGPT_SIWC 模式遵循官方规范：仅 `response.completed` 视为成功。
                if (authMode != OpenAIAuthMode.CHATGPT_SIWC && reason == RESPONSES_OUTPUT_CAP_REASON) return
                throw IllegalStateException(
                    "OpenAI Responses $source incomplete: " +
                        (reason ?: response?.str("status") ?: "unknown reason")
                )
            }

            "failed" -> {
                val error = response?.get("error")
                val detail = error?.parseErrorDetail()?.message
                    ?: response?.str("status")
                    ?: "unknown error"
                if (authMode == OpenAIAuthMode.CHATGPT_SIWC) {
                    val friendly = siwcFriendlyErrorMessage(error.obj()) ?: siwcFriendlyErrorMessageFromText(detail)
                    if (friendly != null) throw IllegalStateException(friendly)
                }
                throw IllegalStateException("OpenAI Responses $source failed: $detail")
            }
        }
    }

    private fun siwcFriendlyErrorMessage(errorObj: JsonObject?): String? {
        if (errorObj == null) return null
        val code = errorObj.str("code") ?: errorObj.str("type")
        return siwcFriendlyErrorMessageForCode(code)
            ?: siwcFriendlyErrorMessageFromText(errorObj.str("message"))
    }

    private fun siwcFriendlyErrorMessageForCode(code: String?): String? = when (code?.trim()?.lowercase()) {
        "subscription_sharing_unsupported_capability" -> SIWC_UNSUPPORTED_CAPABILITY

        "subscription_sharing_usage_limit_exceeded" ->
            "ChatGPT 套餐共享额度已达上限（subscription_sharing_usage_limit_exceeded）。" +
                "请前往 $CHATGPT_SIWC_USAGE_SETTINGS_URL 查看或管理用量，或切换为 OpenAI API Key。"

        "subscription_sharing_usage_unavailable" ->
            "ChatGPT 套餐共享用量暂不可用（subscription_sharing_usage_unavailable）。" +
                "请前往 $CHATGPT_SIWC_USAGE_SETTINGS_URL 检查 ChatGPT 套餐与授权状态，或稍后重试。"

        else -> null
    }

    private fun siwcFriendlyErrorMessageFromText(text: String?): String? {
        if (text.isNullOrBlank()) return null
        val lower = text.lowercase()
        return when {
            "subscription_sharing_usage_limit_exceeded" in lower ->
                siwcFriendlyErrorMessageForCode("subscription_sharing_usage_limit_exceeded")

            "subscription_sharing_usage_unavailable" in lower ->
                siwcFriendlyErrorMessageForCode("subscription_sharing_usage_unavailable")

            "subscription_sharing_unsupported_capability" in lower -> SIWC_UNSUPPORTED_CAPABILITY

            else -> null
        }
    }

    private fun MessageChunk.normalizeResponseStreamAssistant(streamAssistantId: Uuid): MessageChunk = copy(
        choices = choices.map { choice ->
            val delta = choice.delta
            val message = choice.message
            when {
                delta != null && delta.role == MessageRole.ASSISTANT ->
                    choice.copy(delta = delta.copy(id = streamAssistantId))

                delta == null && message != null && message.role == MessageRole.ASSISTANT ->
                    choice.copy(
                        delta = UIMessage(
                            id = streamAssistantId,
                            role = MessageRole.ASSISTANT,
                            parts = emptyList(),
                        ),
                        message = null,
                    )

                else -> choice
            }
        },
    )

    // ---- Responses request building (port of buildRequestBody) ----

    private suspend fun prepareResponsesRequest(
        setting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
        stream: Boolean,
    ): JsonObject {
        val files = mutableMapOf<String, String>()
        if (setting.authMode == OpenAIAuthMode.API_KEY && Modality.VIDEO in params.model.inputModalities) {
            for (message in messages) {
                if (message.role != MessageRole.USER) continue
                for (video in message.parts.filterIsInstance<UIMessagePart.Video>()) {
                    if (video.url in files) continue
                    val mime = video.url.substringBefore(';').removePrefix("data:")
                    val ext = when (mime) {
                        "video/mp4" -> "mp4"
                        "video/quicktime" -> "mov"
                        "video/webm" -> "webm"
                        "video/mpeg" -> "mpeg"
                        "video/3gpp" -> "3gp"
                        "video/x-m4v" -> "m4v"
                        else -> continue
                    }
                    val bytes = decodeInlineMedia(video.url, mime) ?: continue
                    val response = httpClient.post("${setting.baseUrl.trimEnd('/')}/files") {
                        configureAuth(setting, params.customHeaders)
                        setBody(MultiPartFormDataContent(formData {
                            append("purpose", "user_data")
                            append("file", bytes, Headers.build {
                                append(HttpHeaders.ContentType, mime)
                                append(HttpHeaders.ContentDisposition, "filename=video.$ext")
                            })
                        }))
                    }
                    val result = response.bodyAsText()
                    check(response.status.isSuccess()) { "视频上传失败（HTTP ${response.status.value}），请检查文件格式和服务商权限。" }
                    files[video.url] = json.parseToJsonElement(result).obj()?.str("id")?.takeIf { it.isNotBlank() }
                        ?: error("视频上传失败，服务商未返回文件编号。")
                }
            }
        }
        return buildResponsesRequestBody(setting, messages, params, stream, files)
    }

    private fun decodeInlineMedia(url: String, mime: String): ByteArray? {
        val prefix = "data:$mime;base64,"
        if (!url.startsWith(prefix) || url.length == prefix.length) return null
        return try {
            Base64.decode(url, startIndex = prefix.length)
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private fun validResponsesAudio(url: String): Boolean {
        val mime = url.substringBefore(';').removePrefix("data:")
        return mime in setOf("audio/wav", "audio/mpeg", "audio/mp4", "audio/ogg", "audio/webm") &&
            decodeInlineMedia(url, mime) != null
    }

    internal fun buildResponsesRequestBody(
        providerSetting: ProviderSetting.OpenAI,
        messages: List<UIMessage>,
        params: TextGenerationParams,
        stream: Boolean,
        videoFiles: Map<String, String> = emptyMap(),
    ): JsonObject {
        val host = hostOf(providerSetting.baseUrl)
        val capabilities = resolveResponseProviderCapabilities(host, providerSetting.brand)
        val isMiMo = isMiMoProvider(providerSetting, host, params.model.modelId)
        val transcriptCapabilities = PromptTranscriptCapabilities.resolve(providerSetting, params.model)
        val transcript = PromptTranscript.resolve(
            messages = messages,
            tools = params.tools,
            nativeSystem = transcriptCapabilities.systemUpdates,
        )
        val toolPlan = resolvePromptToolPlan(
            view = transcript,
            capabilities = transcriptCapabilities,
            allowInlineAdditions = params.model.abilities.contains(ModelAbility.TOOL),
        )
        return buildJsonObject {
            put("model", params.model.modelId)
            put("stream", stream)
            // MiMo's Responses API only documents the fields below; unknown OpenAI
            // fields may be rejected by its compatibility layer.
            if (!isMiMo) put("store", false)

            if (responsesIsModelAllowTemperature(params.model)) {
                if (params.temperature != null) put("temperature", params.temperature)
                if (params.topP != null) put("top_p", params.topP)
            }
            if (params.maxTokens != null) put("max_output_tokens", params.maxTokens)

            // Responses has one top-level `instructions` string. Once a
            // transcript exists, only its initial checkpoint belongs there;
            // later system events stay at their historical position in input
            // so the stable prefix remains cacheable. Legacy messages without
            // transcript metadata retain the old flattening behavior.
            val systemTextParts = if (transcript.hasTranscript && transcriptCapabilities.systemUpdates) {
                transcript.messages
                    .firstOrNull { it.role == MessageRole.SYSTEM }
                    ?.parts
                    ?.filterIsInstance<UIMessagePart.Text>()
                    ?.filter { it.text.isNotEmpty() }
                    .orEmpty()
            } else {
                transcript.messages
                    .filter { it.role == MessageRole.SYSTEM }
                    .flatMap { message ->
                        message.parts.filterIsInstance<UIMessagePart.Text>().filter { it.text.isNotEmpty() }
                    }
            }
            if (systemTextParts.isNotEmpty()) {
                put(
                    "instructions",
                    systemTextParts.joinToString("\n\n") { it.text },
                )
            }

            // messages
            put(
                "input",
                buildResponsesMessages(
                    messages = transcript.messages,
                    transcript = transcript,
                    capabilities = transcriptCapabilities,
                    model = params.model,
                    toolPlan = toolPlan,
                    authMode = providerSetting.authMode,
                    videoFiles = videoFiles,
                ),
            )

            // reasoning
            if (params.model.abilities.contains(ModelAbility.REASONING)) {
                val effort = if (host == "cli-chat-proxy.grok.com") {
                    planOpenAICompatibleThinking(
                        host,
                        providerSetting.brand,
                        params.model.modelId,
                        params.reasoningLevel,
                    ).reasoningEffort
                } else {
                    openAIResponsesReasoningEffort(params.reasoningLevel, params.model.modelId)
                }
                if (effort != null || params.reasoningLevel == ReasoningLevel.AUTO) {
                    put("reasoning", buildJsonObject {
                        if (capabilities.supportsReasoningSummary && params.reasoningLevel.isEnabled) {
                            put("summary", "auto")
                        }
                        effort?.let { put("effort", it) }
                    })
                    if (capabilities.supportEncryptedContent && params.reasoningLevel.isEnabled) {
                        put("include", buildJsonArray { add("reasoning.encrypted_content") })
                    }
                }
            }

            val toolDefinitions = buildJsonArray {
                if (params.model.abilities.contains(ModelAbility.TOOL)) {
                    toolPlan.requestTools.forEach { add(it.toResponsesTool()) }
                }
                params.model.tools.forEach { builtInTool ->
                    when (builtInTool) {
                        BuiltInTools.Search -> add(buildJsonObject { put("type", "web_search") })
                        BuiltInTools.UrlContext -> {} // not supported
                        BuiltInTools.ImageGeneration -> {} // omitted: no commonMain image output path
                    }
                }
            }
            if (!isMiMo && (toolDefinitions.isNotEmpty() || hasInlineToolAdditions(transcript.messages, toolPlan))) {
                if (toolDefinitions.isNotEmpty()) put("tools", toolDefinitions)
                put("parallel_tool_calls", false)
            }
            if (isMiMo && toolDefinitions.isNotEmpty()) put("tools", toolDefinitions)
        }.mergeCustomBody(params.customBody).let { body ->
            when (providerSetting.authMode) {
                OpenAIAuthMode.CODEX_OAUTH -> JsonObject(body.toMutableMap().apply {
                    put("stream", JsonPrimitive(true))
                    remove("max_output_tokens")
                })

                OpenAIAuthMode.CHATGPT_SIWC -> sanitizeChatGptSiwcResponsesBody(body)
                OpenAIAuthMode.API_KEY -> if (videoFiles.isEmpty()) body else {
                    val tools = body["tools"].arr().orEmpty().filterNot { it.obj()?.str("type") == "video_read" }
                    JsonObject(body + ("tools" to JsonArray(tools + buildJsonObject {
                        put("type", "video_read")
                        put("execution", "server")
                    })))
                }
                else -> body
            }
        }
    }

    internal fun sanitizeChatGptSiwcResponsesBody(body: JsonObject): JsonObject {
        val sanitized = body.toMutableMap()
        sanitized["store"] = JsonPrimitive(false)
        sanitized["stream"] = JsonPrimitive(true)
        CHATGPT_SIWC_UNSUPPORTED_FIELDS.forEach { sanitized.remove(it) }

        val input = when (val value = sanitized["input"]) {
            is JsonArray -> value
            is JsonPrimitive -> {
                require(value.isString) { "SIWC input must be a message array or text" }
                JsonArray(listOf(buildJsonObject { put("role", "user"); put("content", value) }))
            }
            else -> error("SIWC input must be a message array or text")
        }
        val supportedTools = (sanitized["tools"] as? JsonArray).orEmpty().mapNotNull(::filterSiwcTool)
        val (localTools, topLevelTools) = supportedTools.partition {
            val type = (it as? JsonObject)?.str("type")
            type == "function" || type == "custom"
        }
        val cleanInput = buildJsonArray {
            // additional_tools keeps local tool names stable across calls and result replay.
            if (localTools.isNotEmpty()) add(buildJsonObject {
                put("type", "additional_tools")
                put("role", "developer")
                put("tools", JsonArray(localTools))
            })
            for (item in input) {
                val obj = item as? JsonObject
                when (obj?.str("type")) {
                    "tool_search_call", "tool_search_output" -> continue
                    "additional_tools" -> filterSiwcTool(JsonObject(obj + ("role" to JsonPrimitive("developer"))))?.let(::add)
                    else -> if (obj != null && obj.str("role").equals("system", ignoreCase = true)) {
                        add(JsonObject(obj + ("role" to JsonPrimitive("developer"))))
                    } else add(item)
                }
            }
        }
        sanitized["input"] = cleanInput

        if (topLevelTools.isEmpty()) sanitized.remove("tools") else sanitized["tools"] = JsonArray(topLevelTools)
        if (topLevelTools.isEmpty() && cleanInput.none { (it as? JsonObject)?.str("type") == "additional_tools" }) {
            sanitized.remove("parallel_tool_calls")
            sanitized.remove("tool_choice")
        } else {
            sanitized.remove("tool_choice")?.let(::filterSiwcTool)?.let { sanitized["tool_choice"] = it }
        }

        return JsonObject(sanitized)
    }

    private fun filterSiwcTool(tool: JsonElement): JsonElement? {
        val obj = tool as? JsonObject ?: return tool
        if (obj.str("type")?.trim()?.lowercase() in CHATGPT_SIWC_UNSUPPORTED_HOSTED_TOOL_TYPES) return null
        val nested = obj["tools"] as? JsonArray ?: return tool
        val supported = nested.mapNotNull(::filterSiwcTool)
        if (supported.isEmpty()) return null
        return JsonObject(obj + ("tools" to JsonArray(supported)))
    }

    private fun buildResponsesMessages(
        messages: List<UIMessage>,
        transcript: PromptTranscriptView,
        capabilities: PromptTranscriptCapabilities,
        model: Model,
        toolPlan: PromptToolPlan,
        authMode: OpenAIAuthMode = OpenAIAuthMode.API_KEY,
        videoFiles: Map<String, String>,
    ): JsonArray = buildJsonArray {
        messages
            .filter {
                it.isValidToUpload() || (it.role == MessageRole.SYSTEM && PromptTranscript.event(it) != null)
            }
            .forEachIndexed { eventIndex, message ->
                when (message.role) {
                    MessageRole.SYSTEM -> {
                        val event = PromptTranscript.event(message)
                        if (transcript.hasTranscript && capabilities.systemUpdates &&
                            (event == null || !event.initial)
                        ) {
                            if (toolPlan.inlineAdditions && event != null) {
                                addResponsesToolTransition(event, capabilities, eventIndex)
                            }
                            if (message.toText().isNotEmpty()) {
                                add(buildJsonObject {
                                    put(
                                        "role",
                                        if (authMode == OpenAIAuthMode.CHATGPT_SIWC ||
                                            model.abilities.contains(ModelAbility.REASONING)
                                        ) {
                                            "developer"
                                        } else {
                                            "system"
                                        },
                                    )
                                    put("content", message.toText())
                                })
                            }
                        }
                    }

                    MessageRole.ASSISTANT -> addResponsesAssistantItems(message)
                    else -> addResponsesUserItems(
                        message,
                        allowAudio = authMode != OpenAIAuthMode.CHATGPT_SIWC && Modality.AUDIO in model.inputModalities,
                        videoFiles = videoFiles,
                    )
                }
            }
    }

    private fun JsonArrayBuilder.addResponsesToolTransition(
        event: PromptTranscriptEvent,
        capabilities: PromptTranscriptCapabilities,
        eventIndex: Int,
    ) {
        if (event.toolsAdded.isEmpty()) return
        if (capabilities.responsesToolSearch) {
            val names = event.toolsAdded.joinToString(" ") { it.name }
            val callId = "amber_tool_load_${eventIndex}_${stablePromptHash(names)}"
            add(buildJsonObject {
                put("type", "tool_search_call")
                put("call_id", callId)
                put("execution", "client")
                put("status", "completed")
                put("arguments", buildJsonObject {
                    put("query", names)
                    put("limit", event.toolsAdded.size)
                })
            })
            add(buildJsonObject {
                put("type", "tool_search_output")
                put("call_id", callId)
                put("execution", "client")
                put("status", "completed")
                putJsonArray("tools") {
                    event.toolsAdded.forEach { add(it.toResponsesTool(deferLoading = true)) }
                }
            })
        } else if (capabilities.toolAdditions) {
            add(buildJsonObject {
                put("type", "additional_tools")
                put("role", "developer")
                putJsonArray("tools") {
                    event.toolsAdded.forEach { add(it.toResponsesTool()) }
                }
            })
        }
    }

    private fun stablePromptHash(value: String): String {
        var hash = 0x811c9dc5.toInt()
        value.forEach { character ->
            hash = (hash xor character.code) * 0x01000193
        }
        return hash.toUInt().toString(16)
    }

    private fun JsonArrayBuilder.addResponsesAssistantItems(message: UIMessage) {
        val groups = groupPartsByToolBoundary(message.parts)
        val contentBuffer = mutableListOf<UIMessagePart>()

        for (group in groups) {
            when (group) {
                is PartGroup.Content -> {
                    group.parts.forEach { part ->
                        when (part) {
                            is UIMessagePart.Reasoning -> {
                                // Responses reasoning items require their original provider ID.
                                val reasoningId = part.metadata?.get("reasoning_id")?.responseContentOrNull()
                                    ?.takeIf { it.isNotBlank() } ?: return@forEach
                                if (contentBuffer.isNotEmpty()) {
                                    addResponsesContentItem(MessageRole.ASSISTANT, contentBuffer)
                                    contentBuffer.clear()
                                }
                                add(buildJsonObject {
                                    put("type", "reasoning")
                                    put("id", reasoningId)
                                    put("summary", buildJsonArray {
                                        add(buildJsonObject {
                                            put("type", "summary_text")
                                            put("text", part.reasoning)
                                        })
                                    })
                                    part.metadata?.get("encrypted_content")?.responseContentOrNull()
                                        ?.let { put("encrypted_content", it) }
                                })
                            }

                            is UIMessagePart.Text -> contentBuffer.add(part)

                            // Image / image_generation_call replay is omitted on the
                            // Responses port (no commonMain image output path). Treat any
                            // image part as a no-op so visible text is preserved.
                            else -> {}
                        }
                    }
                }

                is PartGroup.Tools -> {
                    if (contentBuffer.isNotEmpty()) {
                        addResponsesContentItem(MessageRole.ASSISTANT, contentBuffer)
                        contentBuffer.clear()
                    }
                    group.tools.forEach { tool ->
                        add(buildJsonObject {
                            put("type", "function_call")
                            put("call_id", tool.toolCallId)
                            put("name", tool.toolName)
                            put("arguments", tool.input)
                        })
                        add(buildJsonObject {
                            put("type", "function_call_output")
                            put("call_id", tool.toolCallId)
                            put(
                                "output",
                                tool.output.filterIsInstance<UIMessagePart.Text>()
                                    .joinToString("\n") { it.text },
                            )
                        })
                    }
                    val outputImages = group.tools
                        .flatMap { it.output.filterIsInstance<UIMessagePart.Image>() }
                    if (outputImages.isNotEmpty()) {
                        addResponsesContentItem(MessageRole.USER, outputImages)
                    }
                }
            }
        }

        if (contentBuffer.isNotEmpty()) {
            addResponsesContentItem(MessageRole.ASSISTANT, contentBuffer)
        }
    }

    private fun JsonArrayBuilder.addResponsesUserItems(message: UIMessage, allowAudio: Boolean, videoFiles: Map<String, String>) {
        val contentParts = message.parts.mapNotNull { part ->
            when (part) {
                is UIMessagePart.Text, is UIMessagePart.Image -> part
                is UIMessagePart.Video -> if (message.role == MessageRole.USER && part.url in videoFiles) part
                    else UIMessagePart.Text(part.historicalPlaceholderText())
                is UIMessagePart.Audio -> if (message.role == MessageRole.USER &&
                    allowAudio && validResponsesAudio(part.url)
                ) part else UIMessagePart.Text(part.historicalPlaceholderText())
                else -> null
            }
        }
        if (contentParts.isNotEmpty()) {
            addResponsesContentItem(message.role, contentParts, videoFiles)
        }
    }

    private fun JsonArrayBuilder.addResponsesContentItem(
        role: MessageRole,
        parts: List<UIMessagePart>,
        videoFiles: Map<String, String> = emptyMap(),
    ) {
        if (parts.isEmpty()) return
        val text = parts.singleOrNull() as? UIMessagePart.Text

        add(buildJsonObject {
            put("role", role.name.lowercase())
            if (text != null) {
                put("content", text.text)
            } else {
                putJsonArray("content") {
                    parts.forEach { part ->
                        when (part) {
                            is UIMessagePart.Text -> add(buildJsonObject {
                                put("type", if (role == MessageRole.USER) "input_text" else "output_text")
                                put("text", part.text)
                            })

                            is UIMessagePart.Audio -> add(buildJsonObject {
                                put("type", "input_audio")
                                put("audio_url", part.url)
                            })

                            is UIMessagePart.Video -> add(buildJsonObject {
                                put("type", "input_video_reference")
                                put("execution", "server")
                                put("file_id", videoFiles.getValue(part.url))
                            })

                            is UIMessagePart.Image -> {
                                // Android re-encodes to base64 via a platform helper; commonMain has
                                // none. The iOS composer already passes a `data:`/http(s) URL, which
                                // the Responses `input_image` accepts directly, so forward `url` as-is.
                                if (role == MessageRole.USER && part.url.isNotBlank()) {
                                    add(buildJsonObject {
                                        put("type", "input_image")
                                        put("image_url", part.url)
                                    })
                                }
                            }

                            else -> {}
                        }
                    }
                }
            }
        })
    }

    // ---- Responses stream/output parsing (port of parseResponseDelta etc.) ----

    internal fun parseResponseDelta(jsonObject: JsonObject): MessageChunk? {
        val chunkType = jsonObject.str("type") ?: return null

        when (chunkType) {
            "response.output_text.delta", "response.refusal.delta" -> {
                return MessageChunk(
                    id = jsonObject.str("item_id") ?: "",
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            delta = UIMessage.assistant(jsonObject.str("delta") ?: ""),
                            message = null,
                            finishReason = null,
                        ),
                    ),
                )
            }

            "response.output_text.done", "response.refusal.done" -> {
                return MessageChunk(
                    id = jsonObject.str("item_id") ?: "",
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            delta = null,
                            message = UIMessage.assistant(
                                jsonObject.str(if (chunkType == "response.refusal.done") "refusal" else "text") ?: "",
                            ),
                            finishReason = null,
                        ),
                    ),
                )
            }

            "response.reasoning_summary_text.delta", "response.reasoning_text.delta" -> {
                return MessageChunk(
                    id = jsonObject.str("item_id") ?: "",
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            delta = UIMessage(
                                role = MessageRole.ASSISTANT,
                                parts = listOf(
                                    UIMessagePart.Reasoning(
                                        reasoning = jsonObject.str("delta") ?: "",
                                        finishedAt = null,
                                    ),
                                ),
                            ),
                            message = null,
                            finishReason = null,
                        ),
                    ),
                )
            }

            "response.output_item.added" -> {
                val item = jsonObject["item"]?.obj() ?: return null
                val type = item.str("type") ?: return null
                val id = item.str("id") ?: return null
                val callId = item.str("call_id") ?: id
                when (type) {
                "function_call" -> return MessageChunk(
                    id = callId,
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            message = null,
                            delta = UIMessage(
                                role = MessageRole.ASSISTANT,
                                parts = listOf(
                                    UIMessagePart.Tool(
                                        toolCallId = callId,
                                        toolName = item.str("name") ?: "",
                                        input = item.str("arguments") ?: "",
                                        output = emptyList(),
                                        // Stamp the Responses item id (item.id, NOT call_id) so the
                                        // accumulator can merge the later function_call_arguments.done
                                        // delta — which carries item_id but may omit call_id/name — back
                                        // into this call. Without it the done delta becomes a separate
                                        // Tool, splitting id/name from arguments.
                                        metadata = buildJsonObject {
                                            put(RESPONSES_ITEM_ID_METADATA_KEY, id)
                                        },
                                    ),
                                ),
                            ),
                            finishReason = null,
                        ),
                    ),
                )

                    "reasoning" -> {
                        val encryptedContent = item.str("encrypted_content")
                        return MessageChunk(
                            id = id,
                            model = "",
                            choices = listOf(
                                UIMessageChoice(
                                    index = 0,
                                    message = null,
                                    delta = UIMessage(
                                        role = MessageRole.ASSISTANT,
                                        parts = listOf(
                                            UIMessagePart.Reasoning(
                                                reasoning = "",
                                                finishedAt = null,
                                            ).also {
                                                it.metadata = buildJsonObject {
                                                    put("encrypted_content", encryptedContent)
                                                    put("reasoning_id", id)
                                                }
                                            },
                                        ),
                                    ),
                                    finishReason = null,
                                ),
                            ),
                        )
                    }
                    // image_generation_call: omitted (no commonMain image output path).
                }
            }

            "response.output_item.done" -> {
                val item = jsonObject["item"]?.obj() ?: return null
                val type = item.str("type") ?: return null
                val id = item.str("id") ?: return null
                when (type) {
                    "reasoning" -> {
                        val encryptedContent = item.str("encrypted_content")
                        return MessageChunk(
                            id = id,
                            model = "",
                            choices = listOf(
                                UIMessageChoice(
                                    index = 0,
                                    message = null,
                                    delta = UIMessage(
                                        role = MessageRole.ASSISTANT,
                                        parts = listOf(
                                            UIMessagePart.Reasoning(reasoning = "").also {
                                                it.metadata = buildJsonObject {
                                                    put("encrypted_content", encryptedContent)
                                                    put("reasoning_id", id)
                                                }
                                            },
                                        ),
                                    ),
                                    finishReason = null,
                                ),
                            ),
                        )
                    }

                    "message" -> return parseResponsesDoneMessageItem(item, id)
                    // image_generation_call: omitted (no commonMain image output path).
                }
            }

            "response.function_call_arguments.done" -> {
                val itemId = jsonObject.str("item_id") ?: return null
                val toolCallId = jsonObject.str("call_id") ?: itemId
                val arguments = jsonObject.str("arguments") ?: return null
                return MessageChunk(
                    id = toolCallId,
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            delta = UIMessage(
                                role = MessageRole.ASSISTANT,
                                parts = listOf(
                                    UIMessagePart.Tool(
                                        toolCallId = toolCallId,
                                        toolName = jsonObject.str("name") ?: "",
                                        input = arguments,
                                        output = emptyList(),
                                        // Mirror the item id stamped at output_item.added. The done
                                        // event may omit call_id/name and carries only item_id, so this
                                        // is the key that lets the accumulator fold the arguments back
                                        // into the call created by the added event.
                                        metadata = buildJsonObject {
                                            put(RESPONSES_ITEM_ID_METADATA_KEY, itemId)
                                        },
                                    ),
                                ),
                            ),
                            message = null,
                            finishReason = null,
                        ),
                    ),
                )
            }

            "response.completed" -> {
                val response = jsonObject["response"]?.obj()
                if (response != null) {
                    return parseResponseOutput(response)
                }
                return MessageChunk(
                    id = jsonObject.str("item_id") ?: "",
                    model = "",
                    choices = emptyList(),
                    usage = null,
                )
            }

            // 只有输出上限截断能走到这里:其余 incomplete 原因已在
            // throwIfResponsesTerminalFailure 抛出。空 parts 的 delta + finishReason
            // 与 Claude message_delta 的 stop_reason 形态一致,累加器不改内容,
            // 下游据此给出"达到输出上限"的提示而不是错误气泡。
            "response.incomplete" -> {
                return MessageChunk(
                    id = jsonObject["response"]?.obj()?.str("id") ?: "",
                    model = "",
                    choices = listOf(
                        UIMessageChoice(
                            index = 0,
                            delta = UIMessage(role = MessageRole.ASSISTANT, parts = emptyList()),
                            message = null,
                            finishReason = "length",
                        ),
                    ),
                )
            }
        }

        return null
    }

    private fun parseResponsesDoneMessageItem(item: JsonObject, id: String): MessageChunk? {
        val text = item.extractResponsesMessageOutputText()
        if (text.isEmpty()) return null
        return MessageChunk(
            id = id,
            model = "",
            choices = listOf(
                UIMessageChoice(
                    index = 0,
                    delta = null,
                    message = UIMessage.assistant(text),
                    finishReason = null,
                ),
            ),
        )
    }

    internal fun parseResponseOutput(jsonObject: JsonObject): MessageChunk {
        val outputs = jsonObject["output"]?.arr() ?: emptyList()
        val parts = mutableListOf<UIMessagePart>()

        outputs.forEach { outputItem ->
            val output = outputItem.obj() ?: return@forEach
            when (output.str("type")) {
                "reasoning" -> {
                    val summary = output["summary"]?.arr().orEmpty()
                        .mapNotNull { it.obj()?.takeIf { part -> part.str("type") == "summary_text" }?.str("text") }
                        .joinToString("\n")
                    val id = output.str("id")?.takeIf { it.isNotBlank() }
                    if (id != null || summary.isNotEmpty()) {
                        parts.add(UIMessagePart.Reasoning(
                            reasoning = summary,
                            metadata = id?.let {
                                buildJsonObject {
                                    put("reasoning_id", id)
                                    output.str("encrypted_content")?.let { put("encrypted_content", it) }
                                }
                            },
                        ))
                    }
                }

                "function_call" -> {
                    val callId = output.str("call_id") ?: return@forEach
                    val name = output.str("name") ?: return@forEach
                    parts.add(
                        UIMessagePart.Tool(
                            toolCallId = callId,
                            toolName = name,
                            input = output.str("arguments") ?: "",
                            output = emptyList(),
                        ),
                    )
                }

                "message" -> {
                    output.extractResponsesMessageOutputText()
                        .takeIf { it.isNotEmpty() }
                        ?.let { text -> parts.add(UIMessagePart.Text(text = text)) }
                    (output["content"]?.arr() ?: emptyList())
                        .mapNotNull { it.obj() }
                        .mapNotNull { it.str("refusal") }
                        .filter { it.isNotBlank() }
                        .forEach { refusal -> parts.add(UIMessagePart.Text(text = refusal)) }
                }

                "output_text" -> {
                    output.str("text")?.takeIf { it.isNotEmpty() }
                        ?.let { text -> parts.add(UIMessagePart.Text(text = text)) }
                }

                "refusal" -> {
                    output.str("refusal")?.takeIf { it.isNotBlank() }
                        ?.let { refusal -> parts.add(UIMessagePart.Text(text = refusal)) }
                }

                // image_generation_call: omitted (no commonMain image output path).
                else -> return@forEach
            }
        }
        if (parts.none { it is UIMessagePart.Text }) {
            jsonObject.str("output_text")?.takeIf { it.isNotEmpty() }
                ?.let { text -> parts.add(UIMessagePart.Text(text = text)) }
        }

        return MessageChunk(
            id = jsonObject.str("id") ?: "",
            model = jsonObject.str("model") ?: "",
            choices = listOf(
                UIMessageChoice(
                    index = 0,
                    message = UIMessage(role = MessageRole.ASSISTANT, parts = parts),
                    finishReason = jsonObject.responsesFinishReason(),
                    delta = null,
                ),
            ),
            usage = parseResponsesTokenUsage(jsonObject["usage"]?.obj()),
        )
    }

    private fun JsonObject.extractResponsesMessageOutputText(): String {
        (this["content"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull?.let { return it }
        return (this["content"]?.arr() ?: emptyList())
            .mapNotNull { part ->
                val partObject = part.obj() ?: return@mapNotNull null
                when (partObject.str("type")) {
                    "output_text", "text", null -> partObject.str("text")
                    else -> null
                }
            }
            .joinToString("")
    }

    private fun JsonObject.extractResponsesMessageRefusalText(): String =
        (this["content"]?.arr() ?: emptyList())
            .mapNotNull { it.obj()?.str("refusal") }
            .filter { it.isNotBlank() }
            .joinToString("")

    private fun JsonObject.responsesFinishReason(): String? {
        val status = this.str("status")
        val incompleteReason = this["incomplete_details"]?.obj()?.str("reason")
        return incompleteReason ?: status?.takeIf { it != "completed" }
    }

    private fun parseResponsesTokenUsage(obj: JsonObject?): TokenUsage? {
        if (obj == null) return null
        return TokenUsage(
            promptTokens = obj.int("input_tokens") ?: 0,
            completionTokens = obj.int("output_tokens") ?: 0,
            totalTokens = obj.int("total_tokens") ?: 0,
            cachedTokens = obj["input_tokens_details"]?.obj()?.int("cached_tokens") ?: 0,
        )
    }

    /** Pure-Kotlin replacement for the Android `java.net.URL(...).host`. */
    private fun hostOf(baseUrl: String): String {
        val afterScheme = baseUrl.substringAfter("://", baseUrl)
        val authority = afterScheme.substringBefore('/')
        return authority.substringBefore('?').substringBefore('#')
            .substringAfter('@')      // strip userinfo
            .substringBefore(':')     // strip port
            .lowercase()
    }

    private fun responsesIsModelAllowTemperature(model: Model): Boolean {
        val modelId = model.modelId.lowercase()
        return !model.modelId.isOpenAiGpt6() &&
            !ModelRegistry.OPENAI_O_MODELS.match(model.modelId) &&
            !ModelRegistry.GPT_5.match(model.modelId) &&
            !modelId.startsWith("gpt-5") &&
            !modelId.contains("codex")
    }

    /** 仅 MiMo 且本次声明了工具时启用正文 XML 工具调用兜底，见 [MiMoTextToolCallRecovery]。 */
    private fun mimoTextToolCallRecovery(
        providerSetting: ProviderSetting.OpenAI,
        params: TextGenerationParams,
    ): MiMoTextToolCallRecovery? {
        if (params.tools.isEmpty()) return null
        val host = hostOf(providerSetting.baseUrl)
        if (!isMiMoProvider(providerSetting, host, params.model.modelId)) return null
        return MiMoTextToolCallRecovery(params.tools)
    }

    private fun isMiMoProvider(
        providerSetting: ProviderSetting.OpenAI,
        host: String,
        modelId: String,
    ): Boolean {
        val lowerModelId = modelId.lowercase()
        return providerSetting.brand == OpenAIBrand.MIMO ||
            providerSetting.authMode == OpenAIAuthMode.MIMO_CODING_PLAN ||
            host.endsWith("xiaomimimo.com") ||
            lowerModelId.contains("mimo")
    }

    private data class ResponseProviderCapabilities(
        val supportsReasoningSummary: Boolean = true,
        val supportEncryptedContent: Boolean = true,
    )

    private fun resolveResponseProviderCapabilities(
        host: String,
        brand: OpenAIBrand,
    ): ResponseProviderCapabilities =
        when {
            brand == OpenAIBrand.MIMO || host.endsWith("xiaomimimo.com") ->
                ResponseProviderCapabilities(
                    supportsReasoningSummary = false,
                    supportEncryptedContent = false,
                )

            host == "ark.cn-beijing.volces.com" -> ResponseProviderCapabilities(
                supportsReasoningSummary = false,
                supportEncryptedContent = false,
            )

            host == "cli-chat-proxy.grok.com" -> ResponseProviderCapabilities(
                supportsReasoningSummary = false,
                supportEncryptedContent = false,
            )

            else -> ResponseProviderCapabilities()
        }

    private val siliconFlowThinkingModels = setOf(
        "Pro/moonshotai/Kimi-K2.5",
        "Pro/zai-org/GLM-5",
        "Pro/zai-org/GLM-5.1",
        "Pro/zai-org/GLM-4.7",
        "deepseek-ai/DeepSeek-V3.2",
        "Pro/deepseek-ai/DeepSeek-V3.2",
        "Qwen/Qwen3.5-397B-A17B",
        "Qwen/Qwen3.5-122B-A10B",
        "Qwen/Qwen3.5-35B-A3B",
        "Qwen/Qwen3.5-27B",
        "Qwen/Qwen3.5-9B",
        "Qwen/Qwen3.5-4B",
        "zai-org/GLM-4.6",
        "Qwen/Qwen3-8B",
        "Qwen/Qwen3-14B",
        "Qwen/Qwen3-32B",
        "Qwen/Qwen3-30B-A3B",
        "tencent/Hunyuan-A13B-Instruct",
        "zai-org/GLM-4.5V",
        "deepseek-ai/DeepSeek-V3.1-Terminus",
        "Pro/deepseek-ai/DeepSeek-V3.1-Terminus",
        "deepseek-ai/DeepSeek-V4-Flash",
        "Pro/deepseek-ai/DeepSeek-V4-Flash",
        "deepseek-ai/DeepSeek-V4-Pro",
        "Pro/deepseek-ai/DeepSeek-V4-Pro",
    )

    private fun JsonElement?.responseContentOrNull(): String? =
        (this as? JsonPrimitive)?.contentOrNull
}

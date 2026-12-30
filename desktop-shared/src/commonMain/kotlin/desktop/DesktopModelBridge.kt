@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class)

package desktop

import app.amber.ai.core.ReasoningLevel
import app.amber.ai.provider.CustomHeader
import app.amber.ai.provider.CustomBody
import app.amber.ai.provider.Modality
import app.amber.ai.provider.GoogleAuthMode
import app.amber.ai.provider.Model
import app.amber.ai.provider.ModelAbility
import app.amber.ai.provider.OpenAIAuthMode
import app.amber.ai.provider.fixedBaseUrl
import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.registry.ModelRegistry
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.uuid.Uuid

private val modelJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

@Serializable
internal data class DesktopModelOptions(
    val id: String,
    val modelID: String,
    val name: String = "",
    val enabled: Boolean = true,
    val contextWindowTokens: Int? = null,
    val temperature: Float? = null,
    val maxOutputTokens: Int? = null,
    val reasoning: ReasoningLevel = ReasoningLevel.OFF,
    val supportedReasoningLevels: List<String>? = null,
    val customHeaders: Map<String, String> = emptyMap(),
    val customBody: String? = null,
    val supportsVision: Boolean? = null,
    val inputModalities: List<String>? = null,
)

@Serializable
internal data class DesktopCatalogModel(
    val modelID: String,
    val name: String,
    val contextWindowTokens: Int? = null,
    val maxOutputTokens: Int? = null,
    val supportsVision: Boolean? = null,
    val inputModalities: List<String>? = null,
    val metadataLabel: String? = null,
    val supportedReasoningLevels: List<String>? = null,
)

internal fun desktopModelParams(json: String): TextGenerationParams {
    val options = modelJson.decodeFromString<DesktopModelOptions>(json)
    require(options.enabled) { "Model is disabled" }
    require(options.modelID.isNotBlank()) { "Model ID is required" }
    require(options.contextWindowTokens == null || options.contextWindowTokens > 0) { "Context window must be positive" }
    require(options.maxOutputTokens == null || options.maxOutputTokens > 0) { "Output token limit must be positive" }
    require(options.temperature == null || (options.temperature.isFinite() && options.temperature in 0f..2f)) { "Temperature must be between zero and two" }
    val wireID = options.modelID.trim()
    // A continuation can raise effort while reusing the chat model. Its capabilities
    // must not depend on the first request's effort. Honor explicit catalog opt-out.
    val abilities = if (options.supportedReasoningLevels?.isEmpty() == true) {
        ModelRegistry.MODEL_ABILITIES.getData(wireID)
    } else {
        ModelRegistry.chatAbilities(wireID, emptyList())
    }.toMutableSet()
    // Tools are attached only when the user enables agent tools; the registry must not silently drop them
    // for model IDs it does not recognise (gateway aliases, new releases).
    abilities += ModelAbility.TOOL
    if (options.reasoning.isEnabled) abilities += ModelAbility.REASONING
    val inputModalities = if (options.inputModalities != null) {
        options.inputModalities.mapNotNull { token ->
            when (token.trim().lowercase()) {
                "text" -> Modality.TEXT
                "image" -> Modality.IMAGE
                "audio" -> Modality.AUDIO
                "video" -> Modality.VIDEO
                else -> null
            }
        }.toMutableSet().also { parsed ->
            if (parsed.isEmpty()) parsed += Modality.TEXT
        }
    } else {
        ModelRegistry.MODEL_INPUT_MODALITIES.getData(wireID).toMutableSet().also { defaults ->
            when (options.supportsVision) {
                true -> defaults += Modality.IMAGE
                false -> defaults -= Modality.IMAGE
                null -> Unit
            }
        }
    }
    val headers = options.customHeaders.map { (name, value) ->
        require(name.isNotBlank() && name.all { it.isLetterOrDigit() && it.code < 128 || it in "!#$%&'*+-.^_`|~" }) { "Invalid header name" }
        require('\r' !in value && '\n' !in value) { "Invalid header value" }
        CustomHeader(name, value)
    }
    val body = options.customBody?.takeIf { it.isNotBlank() }?.let {
        modelJson.parseToJsonElement(it) as? JsonObject ?: error("Custom body must be a JSON object")
    }
    return TextGenerationParams(
        model = Model(
            id = Uuid.parse(options.id), modelId = wireID,
            displayName = options.name.ifBlank { wireID },
            inputModalities = inputModalities.toList(),
            outputModalities = ModelRegistry.MODEL_OUTPUT_MODALITIES.getData(wireID),
            abilities = abilities.toList(),
            contextWindowTokens = options.contextWindowTokens ?: ModelRegistry.MODEL_CONTEXT_WINDOW.getData(wireID),
        ),
        temperature = options.temperature, maxTokens = options.maxOutputTokens, reasoningLevel = options.reasoning,
        customHeaders = headers, customBody = body?.map { (key, value) -> CustomBody(key, value) }.orEmpty(),
    )
}

internal fun desktopCatalogJSON(models: List<Model>, authMode: OpenAIAuthMode? = null): String = modelJson.encodeToString(models.map { model ->
    val hasExplicitRichMetadata = model.metadataLabel != null
    val resolvedModalities = if (model.inputModalities.size > 1 || hasExplicitRichMetadata || authMode == OpenAIAuthMode.CHATGPT_SIWC) {
        model.inputModalities
    } else {
        (model.inputModalities + ModelRegistry.MODEL_INPUT_MODALITIES.getData(model.modelId)).distinct()
    }
    val supportsVision = Modality.IMAGE in resolvedModalities
    DesktopCatalogModel(
        modelID = model.modelId,
        name = model.displayName.ifBlank { model.modelId },
        contextWindowTokens = model.contextWindowTokens ?: ModelRegistry.MODEL_CONTEXT_WINDOW.getData(model.modelId),
        maxOutputTokens = model.maxOutputTokens,
        supportsVision = supportsVision,
        inputModalities = resolvedModalities.map { it.name.lowercase() },
        metadataLabel = model.metadataLabel,
        supportedReasoningLevels = model.supportedReasoningLevels,
    )
}.distinctBy { it.modelID })

internal fun desktopAuthenticatedConfiguration(kind: String, id: String, name: String, baseUrl: String,
    apiKey: String, authMode: String): ProviderSetting {
    val provider = DesktopProviderBridge.configuration(kind, id, name, baseUrl, apiKey)
    return when (authMode) {
        "apiKey" -> provider
        "codexOAuth" -> {
            require(provider is ProviderSetting.OpenAI && kind == "responses") { "Codex OAuth requires Responses protocol" }
            provider.copy(authMode = OpenAIAuthMode.CODEX_OAUTH, useResponseApi = true)
        }
        "chatgptSiwc" -> {
            require(provider is ProviderSetting.OpenAI && kind == "responses") { "Sign in with ChatGPT requires Responses protocol" }
            provider.copy(
                authMode = OpenAIAuthMode.CHATGPT_SIWC,
                brand = app.amber.ai.provider.OpenAIBrand.OPENAI,
                baseUrl = OpenAIAuthMode.CHATGPT_SIWC.fixedBaseUrl() ?: "https://api.openai.com/v1",
                useResponseApi = true,
            )
        }
        // Coding / Token plans: same key, plan endpoint; KMP pins the base URL and adds the plan User-Agent.
        "zhipuCodingPlan", "kimiCodingPlan", "mimoCodingPlan", "minimaxTokenPlan" -> {
            require(provider is ProviderSetting.OpenAI && kind == "openai") { "Coding plans use the OpenAI-compatible protocol" }
            val mode = when (authMode) {
                "zhipuCodingPlan" -> OpenAIAuthMode.ZHIPU_CODING_PLAN
                "kimiCodingPlan" -> OpenAIAuthMode.KIMI_CODING_PLAN
                "mimoCodingPlan" -> OpenAIAuthMode.MIMO_CODING_PLAN
                else -> OpenAIAuthMode.MINIMAX_TOKEN_PLAN
            }
            provider.copy(authMode = mode, baseUrl = mode.fixedBaseUrl() ?: provider.baseUrl)
        }
        "grokOAuth" -> {
            require(provider is ProviderSetting.OpenAI && kind == "openai") { "Grok OAuth requires OpenAI-compatible protocol" }
            provider
        }
        "antigravityOAuth" -> {
            require(provider is ProviderSetting.Google) { "Antigravity OAuth requires Gemini protocol" }
            provider.copy(authMode = GoogleAuthMode.ANTIGRAVITY_OAUTH)
        }
        else -> error("Unsupported authentication mode")
    }
}

internal fun desktopCodexHeaders(params: TextGenerationParams, accountID: String?, originator: String): TextGenerationParams {
    val reserved = setOf("openai-beta", "originator", "chatgpt-account-id")
    return params.copy(customHeaders = params.customHeaders.filterNot { it.name.lowercase() in reserved } + buildList {
        add(CustomHeader("OpenAI-Beta", "responses=experimental"))
        add(CustomHeader("originator", originator))
        if (!accountID.isNullOrBlank()) add(CustomHeader("ChatGPT-Account-Id", accountID))
    })
}

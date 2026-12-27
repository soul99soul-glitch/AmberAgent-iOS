package app.amber.cloud.config

import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.GeminiDecisionConfig
import app.amber.cloud.proactive.ProactiveDecisionPreFilter
import app.amber.cloud.rules.ProceduralRuleRecord
import app.amber.cloud.rules.ProceduralRuleStatus
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.cloud.soul.SoulStateDto
import app.amber.cloud.tasks.CloudSearch
import app.amber.cloud.tasks.PublicHttp
import app.amber.core.settings.PromptRendererVersion
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicReference

/** Existing vault is the single durable owner; immutable snapshots are the only runtime publication point. */
class CloudConfigurationManager internal constructor(
    private val vault: EnvelopeCredentialVault,
    private val gatewayId: String,
    private val bootstrap: CloudDaemonConfig,
    private val clockSeconds: () -> Long = { System.currentTimeMillis() / 1000 },
    private val modelFactory: (CloudDaemonConfig, String?) -> CloudModelClient = { config, key -> configuredModelClient(config, key, allowUnconfigured = true) },
    private val http: PublicHttp = PublicHttp(),
    private val proactiveL2ModelFactory: (CloudDaemonConfig, String?) -> CloudModelClient? = { config, key ->
        CloudProactiveL2Judge.configuredModelClientOrNull(config = config, rawKey = key)
    },
    private val publicDigUseMainModel: Boolean = true,
    private val geminiDecisionPreFilterFactory: (CloudDaemonConfig, String?) -> ProactiveDecisionPreFilter? = { config, key ->
        CloudConfigLoader.createGeminiDecisionPreFilterOrNull(config = config, rawKey = key)
    },
) {
    @Serializable private data class RequestRecord(val deviceId: String, val requestId: String, val operationHash: String, val revision: Int)
    @Serializable private data class State(
        val revision: Int, val model: ManagedModelSettings, val search: ManagedSearchSettings,
        val requests: List<RequestRecord> = emptyList(),
        val proactiveL2: ManagedProactiveL2Settings? = null,
        val geminiDecisions: ManagedGeminiDecisionsSettings? = null,
    ) {
        fun resolvedProactiveL2(bootstrap: CloudDaemonConfig): ManagedProactiveL2Settings =
            proactiveL2 ?: ManagedProactiveL2Settings(
                provider = bootstrap.proactiveL2Provider,
                modelId = bootstrap.proactiveL2Model,
                baseUrl = bootstrap.proactiveL2BaseUrl,
            )

        fun resolvedGeminiDecisions(bootstrap: CloudDaemonConfig): ManagedGeminiDecisionsSettings =
            geminiDecisions ?: ManagedGeminiDecisionsSettings(
                enabled = bootstrap.geminiDecisionsEnabled,
                modelId = bootstrap.geminiDecisionsModel,
                endpoint = bootstrap.geminiDecisionsEndpoint,
            )
    }
    private val json = Json { encodeDefaults = true }
    private var state = vault.getSecret(STATE_KEY)?.let { json.decodeFromString<State>(it) }
        ?: State(
            0,
            ManagedModelSettings(bootstrap.modelProvider, bootstrap.modelId, bootstrap.modelBaseUrl),
            ManagedSearchSettings(bootstrap.searchSources.split(',').map(String::trim).filter(String::isNotEmpty), bootstrap.searchMode),
        )
    private var keys = KEY_NAMES.values.associateWith(vault::getSecret)
    private val active = AtomicReference(buildSnapshot(state, keys))
    private val encryption = ConfigurationEncryption(vault, gatewayId)

    val modelClient: CloudModelClient = object : CloudModelClient {
        override val mailDestination get() = snapshot().model.mailDestination
        override val supportsBoundedOutput: Boolean
            get() = snapshot().model.supportsBoundedOutput

        override suspend fun generateReply(messages: List<app.amber.ai.ui.UIMessage>, tools: List<app.amber.ai.core.Tool>): app.amber.ai.ui.UIMessage {
            val pinned = currentCoroutineContext()[RuntimeConfigurationSnapshot] ?: snapshot()
            return pinned.model.generateReply(messages, tools)
        }

        override suspend fun generateReplyBounded(
            messages: List<app.amber.ai.ui.UIMessage>,
            tools: List<app.amber.ai.core.Tool>,
            maxOutputTokens: Int,
        ): app.amber.ai.ui.UIMessage {
            val pinned = currentCoroutineContext()[RuntimeConfigurationSnapshot] ?: snapshot()
            return pinned.model.generateReplyBounded(messages, tools, maxOutputTokens)
        }

        override suspend fun streamReply(
            messages: List<app.amber.ai.ui.UIMessage>,
            tools: List<app.amber.ai.core.Tool>,
            onActivity: (app.amber.cloud.runtime.StreamActivity) -> Unit,
        ): app.amber.ai.ui.UIMessage {
            val pinned = currentCoroutineContext()[RuntimeConfigurationSnapshot] ?: snapshot()
            return pinned.model.streamReply(messages, tools, onActivity)
        }
    }
    fun snapshot(): RuntimeConfigurationSnapshot = active.get()

    private var renderer = vault.getSecret(RENDERER_KEY)?.let(PromptRendererVersion::valueOf)
    @Synchronized fun promptRendererVersion(): PromptRendererVersion = renderer ?: bootstrap.promptRendererVersion

    /** The owner tool never receives the vault, credential values or an import/export envelope. */
    @Synchronized internal fun agentView(domain: String): JsonObject = buildJsonObject {
        fun credential(name: String) = buildJsonObject {
            put("configured", !keys[KEY_NAMES.getValue(name)].isNullOrBlank())
            put("writable", false)
            put("credentialRef", name)
        }
        when (domain) {
            "models" -> {
                put("modelId", safeAgentText(state.model.modelId))
                put("proactiveL2ModelId", safeAgentText(state.resolvedProactiveL2(bootstrap).modelId))
                val decisions = state.resolvedGeminiDecisions(bootstrap)
                put("geminiDecisionsEnabled", decisions.enabled)
                put("geminiDecisionsActive", snapshot().geminiDecisionPreFilter != null)
                put("geminiDecisionsModelId", safeAgentText(decisions.modelId))
            }
            "providers" -> {
                put("provider", safeAgentText(state.model.provider))
                fun putEndpoint(key: String, raw: String) {
                    val url = runCatching { URI(raw) }.getOrNull()
                    if (url != null && url.userInfo == null && url.rawQuery == null && url.rawFragment == null)
                        put(key, safeAgentText(raw))
                }
                putEndpoint("baseUrl", state.model.baseUrl)
                putEndpoint("geminiDecisionsEndpoint", state.resolvedGeminiDecisions(bootstrap).endpoint)
                put("modelCredential", credential("modelApiKey"))
                put("proactiveL2Credential", credential("proactiveL2ApiKey"))
                put("geminiDecisionsCredential", credential("geminiDecisionsApiKey"))
            }
            "search" -> {
                put("mode", state.search.mode)
                put("sources", JsonArray(state.search.sources.map { JsonPrimitive(it) }))
                put("exaCredential", credential("exaApiKey"))
                put("braveCredential", credential("braveApiKey"))
            }
        }
    }

    @Synchronized internal fun safeAgentText(value: String): String {
        if ("PRIVATE KEY-----" in value || keys.values.filterNotNull().any { it.isNotBlank() && (it == value || it.length >= 8 && value.contains(it)) }) {
            return CredentialRedactor.MASK
        }
        return CredentialRedactor.redact(value)
    }

    /** Called under the same lock as agentView for the complete read / modify / read sequence. */
    @Synchronized internal fun patchAgentSettings(domain: String, values: JsonObject, reset: Boolean) {
        fun text(field: String) = values[field]?.jsonPrimitive?.content?.trim()
        val model = state.model
        val l2 = state.resolvedProactiveL2(bootstrap)
        val gd = state.resolvedGeminiDecisions(bootstrap)
        val patch = when (domain) {
            "models" -> ConfigurationPatch(
                model = text("modelId")?.let { ModelSettingsPatch(model.provider, it, model.baseUrl) },
                proactiveL2 = text("proactiveL2ModelId")?.let {
                    ProactiveL2SettingsPatch(PROACTIVE_L2_MODE_DEDICATED, l2.provider, it, l2.baseUrl)
                },
                geminiDecisions = if ("geminiDecisionsEnabled" in values || "geminiDecisionsModelId" in values) {
                    val id = text("geminiDecisionsModelId") ?: gd.modelId
                    require(id.isNotBlank() && id.length <= 200 && !id.any(Char::isISOControl))
                    GeminiDecisionsSettingsPatch(values["geminiDecisionsEnabled"]?.jsonPrimitive?.boolean ?: gd.enabled, id)
                } else null,
            )
            "providers" -> ConfigurationPatch(
                model = if ("provider" in values || "baseUrl" in values) ModelSettingsPatch(
                    text("provider") ?: model.provider, model.modelId, text("baseUrl") ?: model.baseUrl,
                ) else null,
                geminiDecisions = text("geminiDecisionsEndpoint")?.let {
                    // Validate even when the prefilter is inactive. applyPatch also rejects credential forwarding.
                    val uri = URI.create(it)
                    require(uri.scheme == "https" && !uri.host.isNullOrBlank() &&
                        uri.userInfo == null && uri.rawQuery == null && uri.rawFragment == null)
                    GeminiDecisionsSettingsPatch(gd.enabled, endpoint = it)
                },
            )
            "search" -> ConfigurationPatch(search = ManagedSearchSettings(
                if (reset && "sources" in values) bootstrap.searchSources.split(',').map(String::trim).filter(String::isNotBlank)
                else values["sources"]?.jsonArray?.map { it.jsonPrimitive.content.trim() } ?: state.search.sources,
                if (reset && "mode" in values) bootstrap.searchMode else text("mode") ?: state.search.mode,
            ))
            "settings" -> {
                val renderer = if (reset) null else PromptRendererVersion.valueOf(requireNotNull(text("promptRendererVersion")).uppercase())
                if (this.renderer != renderer) {
                    vault.updateSecrets(mapOf(RENDERER_KEY to renderer?.name))
                    this.renderer = renderer
                }
                return
            }
            else -> fail(422, "unsupported")
        }
        applyPatch(patch, null, emptyMap(), null)
    }

    @Synchronized fun view(device: PairedDevice): ConfigurationView {
        requireManagementDevice(device)
        fun configured(name: String) = ConfiguredCredential(!keys[KEY_NAMES.getValue(name)].isNullOrBlank())
        val snap = snapshot()
        val l2 = state.resolvedProactiveL2(bootstrap)
        val l2KeyConfigured = !keys[CloudConfigLoader.KEY_PROACTIVE_L2_API_KEY].isNullOrBlank()
        val effectiveStatus = when {
            snap.proactiveL2Model?.supportsBoundedOutput == true -> PROACTIVE_L2_STATUS_DEDICATED
            publicDigUseMainModel && snap.model.supportsBoundedOutput -> PROACTIVE_L2_STATUS_FOLLOW_MAIN
            else -> PROACTIVE_L2_STATUS_UNAVAILABLE
        }
        fun publicLookupField(value: String): String = value.takeUnless {
            keys.values.filterNotNull().any { secret ->
                secret.isNotBlank() && (value == secret || secret.length >= 8 && value.contains(secret))
            }
        }.orEmpty()
        val publicLookupUrl = runCatching { URI(l2.baseUrl) }.getOrNull()
            ?.takeIf { it.userInfo == null && it.rawQuery == null && it.rawFragment == null }
            ?.let { publicLookupField(l2.baseUrl) }.orEmpty()
        val gd = state.resolvedGeminiDecisions(bootstrap)
        val gdKeyConfigured = !keys[CloudConfigLoader.KEY_GEMINI_DECISIONS_API_KEY].isNullOrBlank()
        val gdEndpointUrl = runCatching { URI(gd.endpoint) }.getOrNull()
            ?.takeIf { it.userInfo == null && it.rawQuery == null && it.rawFragment == null }
            ?.let { publicLookupField(gd.endpoint) }.orEmpty()
        return ConfigurationView(
            gatewayId,
            state.revision,
            state.model,
            state.search,
            ConfiguredCredentials(
                configured("modelApiKey"),
                configured("exaApiKey"),
                configured("braveApiKey"),
                configured("proactiveL2ApiKey"),
                configured("geminiDecisionsApiKey"),
            ),
            mailModelDestination = snap.model.mailDestination,
            proactiveL2 = ProactiveL2ModelView(
                effectiveStatus = effectiveStatus,
                provider = publicLookupField(l2.provider),
                modelId = publicLookupField(l2.modelId),
                baseUrl = publicLookupUrl,
                apiKeyConfigured = l2KeyConfigured,
            ),
            geminiDecisions = GeminiDecisionsModelView(
                enabled = gd.enabled,
                effectiveActive = snap.geminiDecisionPreFilter != null,
                modelId = publicLookupField(gd.modelId),
                endpoint = gdEndpointUrl,
                apiKeyConfigured = gdKeyConfigured,
            ),
        )
    }

    fun importKey(device: PairedDevice): ConfigurationImportKey {
        requireManagementDevice(device)
        return encryption.publicKey(device.id, clockSeconds())
    }

    /**
     * Builds strictly non-secret metadata for the single-scan pairing QR payload.
     */
    @Synchronized fun buildBootstrapHint(soulRevision: Long, activeRulesCount: Int): PairingBootstrapHint {
        val hasEncrypted = keys.values.any { !it.isNullOrBlank() }
        return PairingBootstrapHint(
            syncSupported = true,
            configRevision = state.revision,
            provider = state.model.provider,
            authMode = state.model.authMode.ifBlank { "apiKey" },
            siwcConfigured = state.model.siwcConfigured,
            hasEncryptedCredentials = hasEncrypted,
            soulRevision = soulRevision,
            activeRulesCount = activeRulesCount,
        )
    }

    /**
     * Exports the single-scan pairing bootstrap bundle over an authenticated or newly paired TLS-pinned session.
     *
     * - Plaintext API keys are NEVER placed in top-level fields; they are ONLY sealed inside [PairingBootstrapSnapshot.encryptedConfigJwe]
     *   when [clientPublicJwk] is supplied.
     * - Only [ProceduralRuleStatus.ACTIVE] rules are included in the snapshot.
     */
    @Synchronized fun exportBootstrapSnapshot(
        device: PairedDevice,
        clientPublicJwk: JsonObject?,
        soul: SoulStateDto?,
        activeRules: List<ProceduralRuleRecord>,
    ): PairingBootstrapSnapshot {
        requireManagementDevice(device)
        val now = clockSeconds()
        val sealedJwe = clientPublicJwk?.let { jwk ->
            val bundle = BootstrapEnvelopePayload(
                version = 1,
                gatewayId = gatewayId,
                deviceId = device.id,
                issuedAt = now,
                expiresAt = now + 300,
                configRevision = state.revision,
                model = state.model,
                search = state.search,
                credentials = BootstrapCredentialBundle(
                    modelApiKey = keys[CloudConfigLoader.KEY_MODEL_API_KEY]?.takeIf { it.isNotBlank() },
                    exaApiKey = keys[KEY_NAMES.getValue("exaApiKey")]?.takeIf { it.isNotBlank() },
                    braveApiKey = keys[KEY_NAMES.getValue("braveApiKey")]?.takeIf { it.isNotBlank() },
                ),
            )
            val plaintextBytes = json.encodeToString(bundle).toByteArray()
            try {
                ConfigurationEncryption.encryptForClient(jwk, plaintextBytes, type = "amber-bootstrap+jwe")
            } finally {
                plaintextBytes.fill(0)
            }
        }
        return PairingBootstrapSnapshot(
            version = 1,
            configuration = view(device),
            encryptedConfigJwe = sealedJwe,
            soul = soul,
            activeRules = activeRules.filter { it.status == ProceduralRuleStatus.ACTIVE },
            importKey = importKey(device),
        )
    }

    @Synchronized fun update(device: PairedDevice, compact: String): ConfigurationReceipt {
        requireManagementDevice(device)
        val bytes = encryption.decrypt(compact)
        val payload = try { json.decodeFromString<ConfigurationEnvelopePayload>(bytes.decodeToString()) }
            catch (_: Exception) { throw ConfigurationApiException(400, "invalid_request") }
            finally { bytes.fill(0) }
        if (payload.version != 1 || payload.gatewayId != gatewayId || payload.deviceId != device.id) fail(400, "invalid_envelope")
        if (!Regex("[A-Za-z0-9._:-]{1,128}").matches(payload.requestId) || payload.expectedRevision < 0) fail(400, "invalid_request")
        val patch = payload.configuration
        val mutations = mutations(payload.credentials, patch?.proactiveL2)
        // Canonical typed patch + selected operations; excludes envelope randomness and expiry so a client can re-seal a retry.
        fun operationHash(configuration: ConfigurationPatch?): String {
            val operation = buildJsonObject {
                put("configuration", json.encodeToJsonElement(configuration))
                put("credentials", JsonObject(mutations.toSortedMap().mapValues { (_, value) -> value?.let(::JsonPrimitive) ?: JsonNull }))
            }
            return MessageDigest.getInstance("SHA-256").digest(operation.toString().toByteArray()).joinToString("") { "%02x".format(it) }
        }
        val model = patch?.model
        val hash = operationHash(patch)
        state.requests.firstOrNull { it.deviceId == device.id && it.requestId == payload.requestId }?.let {
            if (it.operationHash != "v2:$hash" && it.operationHash != hash) {
                // Early Stage 3 receipts materialized both defaults even when the client omitted them.
                if (it.operationHash.startsWith("v2:") || model == null) fail(409, "request_id_conflict")
                val oldModel = model.copy(authMode = model.authMode ?: "apiKey", siwcConfigured = model.siwcConfigured ?: false)
                if (it.operationHash != operationHash(patch.copy(model = oldModel))) fail(409, "request_id_conflict")
            }
            return ConfigurationReceipt(payload.requestId, it.revision, state.revision, true)
        }
        val now = clockSeconds()
        if (payload.expiresAt <= now) fail(410, "envelope_expired")
        if (payload.issuedAt < now - 300 || payload.issuedAt > now + 60 || payload.expiresAt <= payload.issuedAt || payload.expiresAt - payload.issuedAt > 300) fail(400, "invalid_envelope")
        if (payload.expectedRevision != state.revision) throw ConfigurationApiException(409, "revision_conflict", state.revision)
        applyPatch(patch, payload.credentials, mutations, RequestRecord(device.id, payload.requestId, "v2:$hash", state.revision + 1))
        return ConfigurationReceipt(payload.requestId, state.revision, state.revision, false)
    }

    private fun applyPatch(
        patch: ConfigurationPatch?,
        credentials: CredentialPatch?,
        mutations: Map<String, String?>,
        receipt: RequestRecord?,
    ) {
        val model = patch?.model
        val nextModel = model?.let {
            val settings = it.settings()
            if (destination(settings) == destination(state.model)) settings.copy(
                authMode = if (it.authMode == null) state.model.authMode else settings.authMode,
                siwcConfigured = it.siwcConfigured ?: state.model.siwcConfigured,
            ) else settings
        } ?: state.model
        if (model != null) validateRemoteModel(nextModel)
        val candidateKeys = keys.toMutableMap().apply { putAll(mutations) }.toMap()
        val l2KeyName = CloudConfigLoader.KEY_PROACTIVE_L2_API_KEY
        val currentProactiveL2 = state.resolvedProactiveL2(bootstrap)
        val lookupPatch = patch?.proactiveL2 ?: mutations[l2KeyName]?.let {
            ProactiveL2SettingsPatch(PROACTIVE_L2_MODE_DEDICATED,
                currentProactiveL2.provider, currentProactiveL2.modelId, currentProactiveL2.baseUrl)
        }
        val nextProactiveL2 = resolveNextProactiveL2(
            patch = lookupPatch,
            current = currentProactiveL2,
            credentialMutation = credentials?.proactiveL2ApiKey,
            candidateKey = candidateKeys[l2KeyName],
        )
        val gdKeyName = CloudConfigLoader.KEY_GEMINI_DECISIONS_API_KEY
        val currentGeminiDecisions = state.resolvedGeminiDecisions(bootstrap)
        val nextGeminiDecisions = resolveNextGeminiDecisions(
            patch = patch?.geminiDecisions,
            current = currentGeminiDecisions,
            credentialMutation = credentials?.geminiDecisionsApiKey,
            candidateKey = candidateKeys[gdKeyName],
        )
        val next = state.copy(
            revision = state.revision + 1,
            model = nextModel,
            search = patch?.search ?: state.search,
            requests = if (receipt == null) state.requests else state.requests + receipt,
            proactiveL2 = if (lookupPatch != null || l2KeyName in mutations) {
                nextProactiveL2
            } else state.proactiveL2,
            geminiDecisions = if (patch?.geminiDecisions != null || gdKeyName in mutations) {
                nextGeminiDecisions
            } else state.geminiDecisions,
        )
        validateSearch(next.search)
        // Retention is not permission to forward a credential to a different provider/address.
        if (!keys[CloudConfigLoader.KEY_MODEL_API_KEY].isNullOrBlank() && destination(state.model) != destination(next.model) &&
            CloudConfigLoader.KEY_MODEL_API_KEY !in mutations) fail(422, "credential_action_required")
        if (!keys[l2KeyName].isNullOrBlank() && l2KeyName !in mutations &&
            !sameProactiveL2Destination(currentProactiveL2, nextProactiveL2)
        ) fail(422, "credential_action_required")
        if (!keys[gdKeyName].isNullOrBlank() && gdKeyName !in mutations &&
            currentGeminiDecisions.endpoint.trim().trimEnd('/') != nextGeminiDecisions.endpoint.trim().trimEnd('/')
        ) fail(422, "credential_action_required")
        val allSecrets = (keys.values + candidateKeys.values).filterNotNull().filter(String::isNotBlank)
        val outwardValues = listOf(next.model.provider, next.model.modelId, next.model.baseUrl, next.search.mode, receipt?.requestId.orEmpty()) + next.search.sources
        if (allSecrets.any { secret ->
                outwardValues.any { it == secret || secret.length >= 8 && it.contains(secret) }
            }) fail(422, "invalid_configuration")
        val l2OutwardValues = listOf(nextProactiveL2.provider, nextProactiveL2.modelId, nextProactiveL2.baseUrl)
        if (allSecrets.any { secret ->
                l2OutwardValues.any { it == secret || secret.length >= 8 && it.contains(secret) }
            }) fail(400, "invalid_configuration")
        val gdOutwardValues = listOf(nextGeminiDecisions.modelId, nextGeminiDecisions.endpoint)
        if (allSecrets.any { secret ->
                gdOutwardValues.any { it == secret || secret.length >= 8 && it.contains(secret) }
            }) fail(400, "invalid_configuration")
        if (receipt == null && state == next.copy(revision = state.revision)) return
        commit(next, candidateKeys, mutations)
    }

    private fun commit(next: State, candidateKeys: Map<String, String?>, mutations: Map<String, String?>) {
        val candidate = try { buildSnapshot(next, candidateKeys) }
            catch (_: Exception) { fail(422, "invalid_configuration") }
        // All validation/client construction precedes a single existing-vault atomic replacement.
        // A failed write leaves both the old snapshot and persisted revision/credentials intact.
        vault.updateSecrets(mutations + (STATE_KEY to json.encodeToString(next)))
        state = next
        keys = candidateKeys
        active.set(candidate)
    }

    private fun buildSnapshot(config: State, credentials: Map<String, String?>): RuntimeConfigurationSnapshot {
        validateSearch(config.search)
        val l2 = config.resolvedProactiveL2(bootstrap)
        val gd = config.resolvedGeminiDecisions(bootstrap)
        val runtime = bootstrap.copy(
            modelProvider = config.model.provider,
            modelId = config.model.modelId,
            modelBaseUrl = config.model.baseUrl,
            searchSources = config.search.sources.joinToString(","),
            searchMode = config.search.mode,
            proactiveL2Provider = l2.provider,
            proactiveL2Model = l2.modelId,
            proactiveL2BaseUrl = l2.baseUrl,
            geminiDecisionsEnabled = gd.enabled,
            geminiDecisionsModel = gd.modelId,
            geminiDecisionsEndpoint = gd.endpoint,
        )
        val model = credentialSafeModel(modelFactory(runtime, credentials[CloudConfigLoader.KEY_MODEL_API_KEY]), credentials.values)
        val proactiveL2Model = proactiveL2ModelFactory(runtime, credentials[CloudConfigLoader.KEY_PROACTIVE_L2_API_KEY])
            ?.let { credentialSafeModel(it, credentials.values) }
        val geminiDecisionPreFilter = geminiDecisionPreFilterFactory(runtime, credentials[CloudConfigLoader.KEY_GEMINI_DECISIONS_API_KEY])
        val search = CloudSearch(http, vault, config.search.sources, config.search.mode, credentialLookup = { credentials[it] })
        return RuntimeConfigurationSnapshot(config.revision, model, search, proactiveL2Model, geminiDecisionPreFilter)
    }

    private fun mutations(patch: CredentialPatch?, proactiveL2Patch: ProactiveL2SettingsPatch?): Map<String, String?> {
        val values = mapOf(
            "modelApiKey" to patch?.modelApiKey,
            "exaApiKey" to patch?.exaApiKey,
            "braveApiKey" to patch?.braveApiKey,
            "proactiveL2ApiKey" to patch?.proactiveL2ApiKey,
            "geminiDecisionsApiKey" to patch?.geminiDecisionsApiKey,
        )
        return buildMap {
            for ((name, change) in values) {
                if (change == null) continue
                val invalidStatus = if (name == "proactiveL2ApiKey" || name == "geminiDecisionsApiKey") 400 else 422
                val value = change.value?.trim().orEmpty()
                when (change.action) {
                    "replace" -> if (value.isNotEmpty()) {
                        if (value.length > 16_384 || value.any(Char::isISOControl) || CredentialRedactor.isPlaceholderCredential(value)) fail(invalidStatus, "invalid_configuration")
                        put(KEY_NAMES.getValue(name), value)
                    }
                    "delete" -> { if (value.isNotEmpty()) fail(invalidStatus, "invalid_configuration"); put(KEY_NAMES.getValue(name), null) }
                    else -> fail(invalidStatus, "invalid_configuration")
                }
            }
            if (proactiveL2Patch?.mode?.trim()?.lowercase() == PROACTIVE_L2_MODE_FOLLOW_MAIN) {
                val explicitL2 = patch?.proactiveL2ApiKey
                if (explicitL2 != null && explicitL2.action == "replace" && !explicitL2.value.isNullOrBlank()) {
                    fail(400, "invalid_configuration")
                }
                put(CloudConfigLoader.KEY_PROACTIVE_L2_API_KEY, null)
            }
        }
    }

    private fun resolveNextProactiveL2(
        patch: ProactiveL2SettingsPatch?,
        current: ManagedProactiveL2Settings,
        credentialMutation: CredentialMutation?,
        candidateKey: String?,
    ): ManagedProactiveL2Settings {
        if (patch == null) return current
        return when (patch.mode.trim().lowercase()) {
            PROACTIVE_L2_MODE_FOLLOW_MAIN -> current
            PROACTIVE_L2_MODE_DEDICATED -> {
                if (credentialMutation?.action == "delete") fail(400, "invalid_configuration")
                val provider = patch.provider?.trim()?.lowercase().orEmpty()
                if (provider !in SUPPORTED_PROACTIVE_L2_PROVIDERS) fail(400, "invalid_configuration")
                val modelId = patch.modelId?.trim().orEmpty()
                if (modelId.isBlank() || modelId.length > 200 || modelId.any(Char::isISOControl)) fail(400, "invalid_configuration")
                val baseUrl = patch.baseUrl?.trim()?.trimEnd('/').orEmpty()
                if (baseUrl.isBlank() || baseUrl.any(Char::isISOControl)) fail(400, "invalid_configuration")
                val uri = runCatching { URI(baseUrl) }.getOrNull()
                if (uri == null || uri.scheme != "https" || uri.host.isNullOrBlank() ||
                    uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null
                ) fail(400, "invalid_configuration")
                if (candidateKey.isNullOrBlank()) fail(400, "invalid_configuration")
                ManagedProactiveL2Settings(provider = provider, modelId = modelId, baseUrl = baseUrl)
            }
            else -> fail(400, "invalid_configuration")
        }
    }

    private fun resolveNextGeminiDecisions(
        patch: GeminiDecisionsSettingsPatch?,
        current: ManagedGeminiDecisionsSettings,
        credentialMutation: CredentialMutation?,
        candidateKey: String?,
    ): ManagedGeminiDecisionsSettings {
        if (patch == null) {
            return if (credentialMutation?.action == "delete") {
                current.copy(enabled = false)
            } else {
                current
            }
        }
        if (!patch.enabled) {
            val nextModel = patch.modelId?.trim()?.takeIf { it.isNotEmpty() } ?: current.modelId
            val nextEndpoint = patch.endpoint?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() } ?: current.endpoint
            return ManagedGeminiDecisionsSettings(enabled = false, modelId = nextModel, endpoint = nextEndpoint)
        }
        if (credentialMutation?.action == "delete" || candidateKey.isNullOrBlank()) fail(400, "invalid_configuration")
        val modelId = (patch.modelId ?: current.modelId).trim().ifBlank { GeminiDecisionConfig.DEFAULT_MODEL }
        if (modelId.length > 200 || modelId.any(Char::isISOControl)) fail(400, "invalid_configuration")
        val endpoint = (patch.endpoint ?: current.endpoint).trim().trimEnd('/').ifBlank { GeminiDecisionConfig.DEFAULT_ENDPOINT }
        if (endpoint.any(Char::isISOControl)) fail(400, "invalid_configuration")
        val uri = runCatching { URI(endpoint) }.getOrNull()
        if (uri == null || uri.scheme != "https" || uri.host.isNullOrBlank() ||
            uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null
        ) fail(400, "invalid_configuration")
        return ManagedGeminiDecisionsSettings(enabled = true, modelId = modelId, endpoint = endpoint)
    }

    private fun sameProactiveL2Destination(first: ManagedProactiveL2Settings, second: ManagedProactiveL2Settings): Boolean {
        fun provider(value: String) = value.trim().lowercase().let { if (it == "anthropic") "claude" else it }
        fun url(value: String) = value.trim().trimEnd('/')
        if (provider(first.provider) != provider(second.provider)) return false
        val firstUrl = url(first.baseUrl)
        val secondUrl = url(second.baseUrl)
        return firstUrl == secondUrl || runCatching { URI(firstUrl) == URI(secondUrl) }.getOrDefault(false)
    }

    private fun destination(model: ManagedModelSettings): String {
        val provider = model.provider.trim().lowercase()
        val url = model.baseUrl.trim().ifBlank { if (provider == "claude") "https://api.anthropic.com/v1" else "https://api.openai.com/v1" }.trimEnd('/')
        return "$provider|$url"
    }

    private fun validateRemoteModel(model: ManagedModelSettings) {
        if (model.provider.trim().lowercase() !in setOf("openai", "claude") || model.modelId.isBlank() || model.modelId.length > 200 || model.modelId.any(Char::isISOControl)) fail(422, "invalid_configuration")
        if (model.authMode.trim().ifEmpty { "apiKey" } !in SUPPORTED_AUTH_MODES) fail(422, "invalid_configuration")
        if (model.baseUrl.isBlank()) return
        val uri = runCatching { URI(model.baseUrl.trim()) }.getOrNull()
        if (uri == null || uri.scheme != "https" || uri.host.isNullOrBlank() || uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null) fail(422, "invalid_configuration")
    }

    private fun validateSearch(search: ManagedSearchSettings) {
        if (search.mode !in setOf("fallback", "aggregate") || search.sources.isEmpty() || search.sources.distinct().size != search.sources.size ||
            !setOf("bing", "duckduckgo", "exa", "brave").containsAll(search.sources)) fail(422, "invalid_configuration")
    }

    companion object {
        private const val RENDERER_KEY = "daemon.prompt-renderer.v1"
        const val STATE_KEY = "daemon.configuration.state.v1"
        const val PROACTIVE_L2_MODE_FOLLOW_MAIN = "follow_main"
        const val PROACTIVE_L2_MODE_DEDICATED = "dedicated"
        const val PROACTIVE_L2_STATUS_DEDICATED = "dedicated"
        const val PROACTIVE_L2_STATUS_FOLLOW_MAIN = "follow_main"
        const val PROACTIVE_L2_STATUS_UNAVAILABLE = "unavailable"
        val SUPPORTED_AUTH_MODES = setOf("apiKey", "chatgptSiwc", "plan")
        val SUPPORTED_PROACTIVE_L2_PROVIDERS = setOf("openai", "claude", "anthropic", "deepseek")
        val KEY_NAMES = mapOf(
            "modelApiKey" to "model.api_key",
            "exaApiKey" to "search.exa_key",
            "braveApiKey" to "search.brave_key",
            "proactiveL2ApiKey" to CloudConfigLoader.KEY_PROACTIVE_L2_API_KEY,
            "geminiDecisionsApiKey" to CloudConfigLoader.KEY_GEMINI_DECISIONS_API_KEY,
        )
        internal fun hasManagedProactiveL2(vault: EnvelopeCredentialVault): Boolean =
            vault.getSecret(STATE_KEY)?.let { Json.decodeFromString<State>(it).proactiveL2 != null } ?: false

        internal fun hasManagedGeminiDecisions(vault: EnvelopeCredentialVault): Boolean =
            vault.getSecret(STATE_KEY)?.let { Json.decodeFromString<State>(it).geminiDecisions != null } ?: false

        fun requireManagementDevice(device: PairedDevice) {
            if (!device.trustedApprovalSurface || device.platform !in setOf("ios", "macos", "android", "harmony")) throw ConfigurationApiException(403, "untrusted_device")
        }
        private fun fail(status: Int, code: String): Nothing = throw ConfigurationApiException(status, code)
    }
}

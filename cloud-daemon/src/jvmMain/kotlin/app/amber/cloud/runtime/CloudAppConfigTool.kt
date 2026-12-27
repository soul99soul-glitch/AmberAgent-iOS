package app.amber.cloud.runtime

import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.config.ConfigurationApiException
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.tasks.schema
import app.amber.core.model.ConversationMemoryMode
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*

/** Only real daemon settings. Device preferences remain on the device that owns them. */
internal object CloudAppConfigTool {
    private const val SWITCHES = "daemon.tool-capabilities.v1"
    private val managed = setOf("models", "search", "providers", "settings")
    private val switches = setOf("history_tools", "network_tools", "memory_tools", "workspace_files", "terminal", "ssh_remote")
    private val writable = mapOf(
        "settings" to setOf("promptRendererVersion"),
        "models" to setOf("modelId", "proactiveL2ModelId", "geminiDecisionsEnabled", "geminiDecisionsModelId"),
        "providers" to setOf("provider", "baseUrl", "geminiDecisionsEndpoint"),
        "search" to setOf("mode", "sources"),
        "memory" to setOf("mode"),
        "notifications" to setOf("dailyMaxNotifications", "pushHidePreview"),
        "proactive" to setOf("quietHoursEnabled", "quietHoursStart", "quietHoursEnd", "dailyMaxPushes",
            "pulseTime", "pulseEnabled", "commitmentExtractionEnabled", "autoReactionsEnabled",
            "heartbeatIntervalMinutes", "heartbeatMaxDigsPerDay", "heartbeatMaxTokensPerDay", "heartbeatMaxDeliveriesPerDay"),
        "persona_bots" to setOf("displayName", "tagline", "userAddressing", "avatarPresetId"),
        "extensions" to switches,
        "permissions" to emptySet(),
        "sync" to emptySet(),
        "execution" to emptySet(),
        "cloud" to emptySet(),
    )
    private val resettable = mapOf("settings" to setOf("promptRendererVersion"), "search" to setOf("sources", "mode"))
    private val allowedArgs = setOf("action", "domain", "key", "value", "values")

    fun definition(kernel: CloudAgentKernel): CloudToolDefinition {
        val capabilities = kernel.toolRegistry.capabilities
        kernel.vault.getSecret(SWITCHES)?.let { persisted ->
            Json.decodeFromString<Map<String, Boolean>>(persisted).filterKeys { it in switches }
                .forEach { (name, enabled) -> capabilities.setEnabled(name, enabled) }
        }
        val lock = Mutex()
        return CloudToolDefinition(
            name = "app_config",
            description = "云端设置。先 list_domains，get 查看字段。set/upsert 用 values 或 key 和 value；delete 仅重置支持的 key。只读凭据状态，请勿传入密钥。memory.mode 作用于云端主对话。整理扫描间隔和预算与主动巡检共享，修改 proactive.heartbeatIntervalMinutes 和 heartbeatMaxTokensPerDay。",
            ownerOnly = true, highRisk = false, effect = ToolEffect.SIDE_EFFECT,
            parameters = schema("""{
                "action":{"type":"string","enum":["list_domains","get","set","upsert","delete"]},
                "domain":{"type":"string"},"key":{"type":"string"},"value":{},
                "values":{"type":"object","minProperties":1}
            }""", "action"),
        ) { args ->
            try {
                lock.withLock { execute(kernel, args) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: ConfigurationApiException) {
                errorResponse(if (e.code == "credential_action_required") "requires_user_action" else "invalid_value")
            } catch (_: IllegalArgumentException) {
                errorResponse("invalid_value")
            } catch (_: java.time.DateTimeException) {
                errorResponse("invalid_value")
            } catch (_: Exception) {
                // Never return provider/vault exception messages or raw arguments to the model.
                errorResponse("configuration_unavailable")
            }
        }
    }

    private suspend fun execute(kernel: CloudAgentKernel, args: JsonObject): JsonObject {
        if (!allowedArgs.containsAll(args.keys)) return errorResponse("unsupported")
        val action = args.stringField("action")
        val manager = kernel.configurationManager
        val domains = writable.filterKeys { manager != null || it !in managed }
        if (action == "list_domains") {
            if (args.keys != setOf("action")) return errorResponse("invalid_arguments")
            return buildJsonObject {
                put("ok", true)
                put("domains", JsonArray(domains.keys.map { JsonPrimitive(it) }))
                put("writable", JsonObject(domains.mapValues { (_, fields) -> JsonArray(fields.map { JsonPrimitive(it) }) }))
                put("resettable", JsonObject(resettable.filterKeys { it in domains }.mapValues { (_, fields) -> JsonArray(fields.map { JsonPrimitive(it) }) }))
            }
        }
        val domain = args.stringField("domain") ?: return errorResponse("unsupported")
        val fields = domains[domain] ?: return errorResponse("unsupported")
        val key = args.stringField("key")
        val reset = action == "delete"
        val patch = when (action) {
            "get" -> {
                if ("value" in args || "values" in args) return errorResponse("invalid_arguments")
                null
            }
            "set", "upsert" -> {
                when {
                    key == null && "value" !in args -> args["values"] as? JsonObject ?: return errorResponse("invalid_arguments")
                    key != null && "values" !in args && "value" in args -> JsonObject(mapOf(key to args.getValue("value")))
                    else -> return errorResponse("invalid_arguments")
                }
            }
            "delete" -> {
                if (key == null || key !in resettable[domain].orEmpty() || "value" in args || "values" in args)
                    return errorResponse("unsupported")
                JsonObject(mapOf(key to JsonNull))
            }
            else -> return errorResponse("unsupported")
        }
        if (patch != null) {
            if (patch.isEmpty()) return errorResponse("empty_write")
            if (!fields.containsAll(patch.keys)) return errorResponse("unsupported")
            if (!reset) validate(kernel, patch)
        }
        if (domain == "memory") {
            val storage = kernel.conversationStorage
            val current = storage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode
            if (patch == null) {
                if (current == null && key == "mode") return errorResponse("not_found")
                val gate = kernel.proactiveEngine.restraintGate.statusSnapshot(kernel.clockMs())
                return read(domain, key, buildJsonObject {
                    current?.let { put("mode", it.wireName) }
                    put("recallCandidateLimit", CloudMemoryStore.DEFAULT_RECALL_CANDIDATES)
                    put("heartbeatIntervalMinutes", gate.heartbeatIntervalMinutes)
                    put("heartbeatMaxTokensPerDay", gate.heartbeatMaxTokensPerDay)
                })
            }
            if (current == null) return errorResponse("not_found")
            val before = buildJsonObject { put("mode", current.wireName) }
            val next = when (patch.stringField("mode")) {
                "enabled" -> ConversationMemoryMode.ENABLED
                "disabled" -> ConversationMemoryMode.DISABLED
                else -> return errorResponse("invalid_value")
            }
            if (current == ConversationMemoryMode.POLLUTED) return errorResponse("requires_user_action")
            if (next != current && !storage.updateMemoryMode(PRIMARY_CONVERSATION_ID, next)) return errorResponse("conflict")
            val actual = storage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode
            if (actual != next) return errorResponse("conflict")
            return result(domain, before, buildJsonObject { put("mode", actual.wireName) }, "next_turn")
        }

        val owner = when (domain) {
            in managed -> requireNotNull(manager)
            "proactive", "notifications" -> kernel.proactiveEngine.restraintGate
            "persona_bots" -> kernel.soulStore
            else -> kernel.toolRegistry.capabilities
        }
        return synchronized(owner) {
            val before = view(kernel, domain)
            if (patch == null) return@synchronized read(domain, key, before)
            when (domain) {
                in managed -> {
                    if (domain == "settings" && kernel.promptRendererVersionOverride != null)
                        return@synchronized errorResponse("unsupported")
                    requireNotNull(manager).patchAgentSettings(domain, patch, reset)
                }
                "proactive", "notifications" -> updateRestraint(kernel, patch)
                "extensions" -> {
                    val caps = kernel.toolRegistry.capabilities
                    val next = caps.snapshot().filterKeys { it in switches } + patch.mapValues { it.value.jsonPrimitive.boolean }
                    kernel.vault.putSecret(SWITCHES, Json.encodeToString(next))
                    next.forEach { (name, enabled) -> caps.setEnabled(name, enabled) }
                }
                "persona_bots" -> {
                    require(patch.stringField("displayName")?.isNotBlank() != false)
                    val receipt = kernel.soulStore.executeToolUpdate(patch, ownerAuthorized = true)
                    if (receipt["ok"]?.jsonPrimitive?.booleanOrNull != true) return@synchronized errorResponse("invalid_value")
                }
                else -> return@synchronized errorResponse("unsupported")
            }
            val after = view(kernel, domain)
            if (before == after && !reset && patch.any { (name, value) -> value != after[name] })
                return@synchronized errorResponse("unchanged")
            val effective = if (domain in managed || domain == "persona_bots") "next_turn" else "immediate"
            result(domain, before, after, effective)
        }
    }

    private fun view(kernel: CloudAgentKernel, domain: String): JsonObject = buildJsonObject {
        val manager = kernel.configurationManager
        when (domain) {
            "settings" -> {
                put("promptRendererVersion", kernel.promptRendererVersion().name.lowercase())
                put("timezone", kernel.timezone.id)
            }
            "models", "providers", "search" -> requireNotNull(manager).agentView(domain).forEach { (name, value) -> put(name, value) }
            "permissions" -> {
                put("autoApproveOrdinaryTools", kernel.autoApproveOrdinaryTools)
                put("workerApprovals", kernel.workerApprovals)
            }
            "execution" -> with(kernel.orchestrationKernel.config) {
                put("workerApprovalTtlMs", workerApprovalTtlMs)
                put("contextWindowTokens", kernel.contextWindowTokens)
                put("maxConcurrentWorkers", maxConcurrentWorkers)
                put("maxRecoveryAttempts", maxRecoveryAttempts)
                put("runningQuietNudgeMs", runningQuietNudgeMs)
                put("recoveryRedeliverDelayMs", recoveryRedeliverDelayMs)
                put("longToolExemptionMs", longToolExemptionMs)
            }
            "sync" -> {
                put("memoryRevision", kernel.memoryStore.currentMemoryRev())
                put("soulRevision", kernel.soulStore.currentRevision())
            }
            "cloud" -> {
                put("pairedDeviceCount", kernel.gatewayState.loadDevicesStrict().size)
                manager?.let { put("configurationRevision", it.snapshot().revision) }
            }
            "persona_bots" -> with(kernel.soulStore.get()) {
                put("displayName", safe(kernel, displayName))
                put("tagline", safe(kernel, tagline))
                put("userAddressing", safe(kernel, userAddressing))
                put("avatarPresetId", safe(kernel, avatarPresetId))
            }
            "extensions" -> kernel.toolRegistry.capabilities.snapshot().filterKeys { it in switches }.forEach { (k, v) -> put(k, v) }
            "proactive", "notifications" -> with(kernel.proactiveEngine.restraintGate.statusSnapshot(kernel.clockMs())) {
                if (domain == "notifications") {
                    put("dailyMaxNotifications", dailyMaxNotifications)
                    put("pushHidePreview", pushHidePreview)
                } else {
                    put("quietHoursEnabled", quietHoursEnabled)
                    put("quietHoursStart", quietHoursStart)
                    put("quietHoursEnd", quietHoursEnd)
                    put("dailyMaxPushes", dailyMaxPushes)
                    put("pulseEnabled", pulseEnabled)
                    put("pulseTime", pulseTime)
                    put("commitmentExtractionEnabled", commitmentExtractionEnabled)
                    put("autoReactionsEnabled", autoReactionsEnabled)
                    put("heartbeatIntervalMinutes", heartbeatIntervalMinutes)
                    put("heartbeatMaxDigsPerDay", heartbeatMaxDigsPerDay)
                    put("heartbeatMaxTokensPerDay", heartbeatMaxTokensPerDay)
                    put("heartbeatMaxDeliveriesPerDay", heartbeatMaxDeliveriesPerDay)
                }
            }
        }
    }

    private fun validate(kernel: CloudAgentKernel, patch: JsonObject) {
        for ((name, value) in patch) {
            when (name) {
                "sources" -> require(value is JsonArray && value.all { it is JsonPrimitive && it.isString })
                "dailyMaxPushes", "dailyMaxNotifications", "heartbeatIntervalMinutes", "heartbeatMaxDigsPerDay",
                "heartbeatMaxTokensPerDay", "heartbeatMaxDeliveriesPerDay" ->
                    require(value is JsonPrimitive && !value.isString && value.intOrNull != null)
                in switches, "pulseEnabled", "commitmentExtractionEnabled", "autoReactionsEnabled",
                "geminiDecisionsEnabled", "quietHoursEnabled", "pushHidePreview" ->
                    require(value is JsonPrimitive && !value.isString && value.booleanOrNull != null)
                else -> {
                    require(value is JsonPrimitive && value.isString)
                    require(value.content == safe(kernel, value.content) && !CredentialRedactor.isPlaceholderCredential(value.content))
                }
            }
        }
    }

    private fun updateRestraint(kernel: CloudAgentKernel, patch: JsonObject) {
        fun flag(key: String) = patch[key]?.jsonPrimitive?.boolean
        fun number(key: String) = patch[key]?.jsonPrimitive?.int
        kernel.proactiveEngine.restraintGate.updateConfig(
            quietHoursEnabled = flag("quietHoursEnabled"),
            quietHoursStart = patch.stringField("quietHoursStart"),
            quietHoursEnd = patch.stringField("quietHoursEnd"),
            dailyMaxPushes = number("dailyMaxPushes"),
            dailyMaxNotifications = number("dailyMaxNotifications"),
            pulseTime = patch.stringField("pulseTime"),
            pulseEnabled = flag("pulseEnabled"),
            commitmentExtractionEnabled = flag("commitmentExtractionEnabled"),
            autoReactionsEnabled = flag("autoReactionsEnabled"),
            heartbeatIntervalMinutes = number("heartbeatIntervalMinutes"),
            heartbeatMaxDigsPerDay = number("heartbeatMaxDigsPerDay"),
            heartbeatMaxTokensPerDay = number("heartbeatMaxTokensPerDay"),
            heartbeatMaxDeliveriesPerDay = number("heartbeatMaxDeliveriesPerDay"),
            pushHidePreview = flag("pushHidePreview"),
            nowEpochMs = kernel.clockMs(),
        )
    }

    private fun safe(kernel: CloudAgentKernel, value: String): String {
        if ("PRIVATE KEY-----" in value) return CredentialRedactor.MASK
        return kernel.configurationManager?.safeAgentText(value) ?: CredentialRedactor.redact(value)
    }

    private fun JsonObject.stringField(name: String): String? {
        val field = this[name] ?: return null
        require(field is JsonPrimitive && field.isString)
        return field.content
    }

    private fun read(domain: String, key: String?, view: JsonObject): JsonObject {
        if (key != null && key !in view) return errorResponse("unsupported")
        return buildJsonObject {
            put("ok", true)
            put("domain", domain)
            put("writable", if (key == null) JsonArray(writable.getValue(domain).map(::JsonPrimitive)) else JsonPrimitive(key in writable.getValue(domain)))
            put("value", if (key == null) view else view.getValue(key))
        }
    }

    private fun result(domain: String, before: JsonObject, after: JsonObject, effective: String) = buildJsonObject {
        put("ok", true)
        put("domain", domain)
        put("status", if (before == after) "unchanged" else "updated")
        put("before", before)
        put("after", after)
        put("effective", effective)
    }

    private fun errorResponse(code: String) = buildJsonObject {
        put("ok", false)
        put("error", code)
    }
}

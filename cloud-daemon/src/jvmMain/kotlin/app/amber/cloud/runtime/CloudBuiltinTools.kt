package app.amber.cloud.runtime

import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.DeviceInvokeOutcome
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.HealthDetailQueryResponseDto
import app.amber.cloud.gateway.HealthSummaryQueryResponseDto
import app.amber.cloud.gateway.HealthSyncStore
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.orchestration.DialogueEventStore
import app.amber.cloud.proactive.SelfWakeupNote
import app.amber.core.model.ConversationMemoryMode
import kotlinx.serialization.json.JsonPrimitive
import app.amber.cloud.proactive.ProactiveMonitorRecord
import app.amber.cloud.proactive.ProactiveMonitorStore
import app.amber.cloud.proactive.ProactiveWakeupRecord
import app.amber.cloud.proactive.ProactiveWakeupStore
import app.amber.cloud.proactive.ProactiveWebhookRecord
import app.amber.cloud.proactive.ProactiveWebhookStore
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.core.storage.conversation.JsonConversationStorage
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.io.File
import java.time.Instant
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.ZonedDateTime
import kotlin.uuid.Uuid

/**
 * 注册 `amberd` 云端守护进程内置工具（历史检索、长期记忆、受管工作区写入、终端命令、SSH 配置、JS 沙箱与 Recipe 门禁）。
 */
internal object CloudBuiltinTools {

    private val toolJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    fun registerAll(
        toolRegistry: CloudToolRegistry,
        conversationStorage: JsonConversationStorage,
        contextManager: CloudContextManager,
        memoryStore: CloudMemoryStore,
        vault: EnvelopeCredentialVault,
        workspaceDir: File,
        deviceContextStore: DeviceContextSnapshotStore? = null,
        healthSyncStore: HealthSyncStore? = null,
        deviceToolMailbox: DeviceToolMailbox? = null,
        pairedIosDevicesProvider: () -> List<PairedDevice> = { emptyList() },
        deviceToolExecutor: DeviceToolInvokeExecutor? = null,
        proactiveMonitorStore: ProactiveMonitorStore? = null,
        proactiveWebhookStore: ProactiveWebhookStore? = null,
        proactiveWakeupStore: ProactiveWakeupStore? = null,
        proactiveZoneIdProvider: () -> ZoneId = { ZoneId.of("Asia/Shanghai") },
        proactiveClockMs: () -> Long = { System.currentTimeMillis() },
        dialogue: DialogueEventStore? = null,
    ) {
        toolRegistry.register(
            CloudToolDefinition(
                name = "history_search",
                description = "检索历史会话记录（自动脱敏并附带 stale 标记）",
                highRisk = false,
                effect = ToolEffect.PURE,
                requiredCapability = "history_tools",
                parameters = app.amber.cloud.tasks.schema("{\"query\":{\"type\":\"string\"},\"message_id\":{\"type\":\"string\"},\"conversation_id\":{\"type\":\"string\"}}"),
            ) { args ->
                val query = args["query"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                val convIdStr = args["conversation_id"]?.jsonPrimitive?.contentOrNull
                val targetId = convIdStr?.let { runCatching { Uuid.parse(it) }.getOrNull() } ?: PRIMARY_CONVERSATION_ID
                val conv = conversationStorage.loadConversation(targetId)
                val coveredIds = contextManager.loadLatestCheckpoint(targetId.toString())
                    ?.compact?.sourceMessageIds?.toSet().orEmpty()
                val hits = conv?.messageNodes?.mapIndexedNotNull { idx, node ->
                    val msg = node.currentMessage
                    val combined = msg.toText()
                    if (query.isNotEmpty() && combined.contains(query, ignoreCase = true)) {
                        val safeSnippet = CredentialRedactor.redact(combined.take(240))
                        buildJsonObject {
                            put("message_id", msg.id.toString())
                            put("index", idx)
                            put("role", msg.role.name.lowercase())
                            put("snippet", safeSnippet)
                            put("stale", msg.id.toString() in coveredIds)
                            put("redacted", safeSnippet != combined.take(240))
                        }
                    } else null
                }.orEmpty().take(12)
                buildJsonObject {
                    put("ok", true)
                    put("hits", buildJsonArray { hits.forEach { add(it) } })
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "history_fetch",
                description = "按 message_id 获取单条历史消息原文（强制脱敏）",
                highRisk = false,
                effect = ToolEffect.PURE,
                requiredCapability = "history_tools",
                parameters = app.amber.cloud.tasks.schema("{\"query\":{\"type\":\"string\"},\"message_id\":{\"type\":\"string\"},\"conversation_id\":{\"type\":\"string\"}}"),
            ) { args ->
                val messageId = args["message_id"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val convIdStr = args["conversation_id"]?.jsonPrimitive?.contentOrNull
                val targetId = convIdStr?.let { runCatching { Uuid.parse(it) }.getOrNull() } ?: PRIMARY_CONVERSATION_ID
                val conv = conversationStorage.loadConversation(targetId)
                val coveredIds = contextManager.loadLatestCheckpoint(targetId.toString())
                    ?.compact?.sourceMessageIds?.toSet().orEmpty()
                val found = conv?.messageNodes?.withIndex()?.firstOrNull { (_, node) ->
                    node.currentMessage.id.toString().equals(messageId, ignoreCase = true)
                }
                if (found == null) {
                    buildJsonObject {
                        put("ok", false)
                        put("error", "这条消息不在当前会话记录中；请用 history_search 重新定位。")
                    }
                } else {
                    val raw = found.value.currentMessage.toText()
                    val safe = CredentialRedactor.redact(raw)
                    buildJsonObject {
                        put("ok", true)
                        put("message_id", found.value.currentMessage.id.toString())
                        put("index", found.index)
                        put("role", found.value.currentMessage.role.name.lowercase())
                        put("stale", found.value.currentMessage.id.toString() in coveredIds)
                        put("text", safe.take(4_000))
                        put("redacted", safe != raw)
                    }
                }
            }
        )

        fun writeMemory(args: JsonObject, agentId: String): JsonObject {
            val content = args["content"]?.jsonPrimitive?.contentOrNull.orEmpty()
            val record = memoryStore.upsertMemory(content = content, agentId = agentId)
            return buildJsonObject {
                put("ok", true)
                put("id", record.id)
                put("content", record.content)
            }
        }
        toolRegistry.register(
            CloudToolDefinition(
                name = "memory_write",
                description = "写入或更新长期记忆",
                highRisk = false,
                effect = ToolEffect.SIDE_EFFECT,
                requiredCapability = "memory_tools",
                taskHandler = { args, context -> writeMemory(args, context.agentId) },
                handler = { args -> writeMemory(args, GLOBAL_MEMORY_AGENT_ID) },
            )
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "workspace_file_write",
                description = "在云端受管工作区写入文件",
                highRisk = false,
                effect = ToolEffect.SIDE_EFFECT,
                requiredCapability = "workspace_files",
            ) { args ->
                val relPath = args["path"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                val content = args["content"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val target = File(workspaceDir, relPath).canonicalFile
                require(target.path.startsWith(workspaceDir.canonicalPath)) { "禁止越界写入工作区外路径" }
                target.parentFile?.mkdirs()
                target.writeText(content)
                buildJsonObject {
                    put("ok", true)
                    put("path", relPath)
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "terminal_exec",
                description = "执行高风险终端命令（须在授信原生 App 前台批准）",
                highRisk = true,
                effect = ToolEffect.SIDE_EFFECT,
                requiredCapability = "terminal",
            ) { args ->
                val cmd = args["command"]?.jsonPrimitive?.contentOrNull.orEmpty()
                buildJsonObject {
                    put("ok", false)
                    put("error", "宿主终端执行未接入；任务脚本请用 process_run（需要任务身份与OS隔离）")
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "ssh_profile_create",
                description = "创建高风险 SSH 主机凭据配置",
                highRisk = true,
                effect = ToolEffect.SIDE_EFFECT,
                requiredCapability = "ssh_remote",
            ) { args ->
                val host = args["host"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val password = args["password"]?.jsonPrimitive?.contentOrNull.orEmpty()
                if (password.isNotEmpty()) {
                    vault.putSecret("ssh:$host:password", password)
                }
                buildJsonObject {
                    put("ok", true)
                    put("host", host)
                    put("password", CredentialRedactor.MASK)
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "js_sandbox_eval",
                description = "执行受控 JS 沙箱脚本（默认关闭）",
                highRisk = false,
                effect = ToolEffect.PURE,
                requiredCapability = "js_sandbox",
            ) { args ->
                buildJsonObject {
                    put("ok", false)
                    put("error", "JS运行时未接入，请使用已隔离的 process_run")
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "recipe_run",
                description = "调用一个已注册工具，继承真实调用者权限和任务作用域；参数为tool/args，不支持命名配方或steps",
                parameters = app.amber.cloud.tasks.schema("{\"tool\":{\"type\":\"string\"},\"args\":{\"type\":\"object\"}}", "tool", "args"),
                highRisk = false,
                effect = ToolEffect.PURE,
            ) { args ->
                val stepTool = args["tool"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val stepArgs = args["args"]?.jsonObject ?: JsonObject(emptyMap())
                toolRegistry.executeGate(stepTool, stepArgs, ExecutionScope.RECIPE)
            }
        )

        if (deviceContextStore != null) {
            toolRegistry.register(
                CloudToolDefinition(
                    name = "device_context_read",
                    description = "只读读取主人已配对 iOS 设备主动共享的近期上下文摘要（日历/提醒/Artifact），返回不可信数据包裹结果",
                    parameters = app.amber.cloud.tasks.schema("{\"domain\":{\"type\":\"string\",\"enum\":[\"all\",\"calendar\",\"reminders\",\"artifacts\"]},\"deviceId\":{\"type\":\"string\"}}"),
                    highRisk = false,
                    effect = ToolEffect.PURE,
                    ownerOnly = true,
                ) { args ->
                    val domain = args["domain"]?.jsonPrimitive?.contentOrNull ?: "all"
                    val deviceId = args["deviceId"]?.jsonPrimitive?.contentOrNull
                    deviceContextStore.readForOwnerDevices(
                        pairedIosDevices = pairedIosDevicesProvider(),
                        domainFilter = domain,
                        requestedDeviceId = deviceId,
                    )
                }
            )
        }

        if (deviceToolExecutor != null) {
            toolRegistry.register(deviceToolExecutor.toolDefinition())
            toolRegistry.register(deviceToolExecutor.deviceListToolDefinition())
            toolRegistry.register(deviceToolExecutor.deviceCallToolDefinition())
        }

        if (proactiveMonitorStore != null) {
            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_monitor_create",
                    description = "创建一条 Watchtower 静默网页巡检规则（仅允许公开 http/https URL，有变化才提醒；支持 delivery_mode：immediate 即时提醒或 digest 汇总至晨报）",
                    parameters = app.amber.cloud.tasks.schema(
                        "{\"title\":{\"type\":\"string\"},\"url\":{\"type\":\"string\"},\"conditionPrompt\":{\"type\":\"string\"},\"intervalMinutes\":{\"type\":\"integer\"},\"enabled\":{\"type\":\"boolean\"},\"delivery_mode\":{\"type\":\"string\",\"enum\":[\"immediate\",\"digest\"]}}",
                        "url",
                    ),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val url = args["url"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val title = args["title"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val condition = args["conditionPrompt"]?.jsonPrimitive?.contentOrNull
                        ?: args["condition_prompt"]?.jsonPrimitive?.contentOrNull
                        ?: ""
                    val interval = args["intervalMinutes"]?.jsonPrimitive?.intOrNull
                        ?: args["interval_minutes"]?.jsonPrimitive?.intOrNull
                        ?: 15
                    val enabled = args["enabled"]?.jsonPrimitive?.booleanOrNull ?: true
                    runCatching {
                        val rawDeliveryModeEl = (args["delivery_mode"] ?: args["deliveryMode"])
                            ?.takeUnless { it is JsonNull }
                        val deliveryMode = if (rawDeliveryModeEl != null) {
                            val prim = rawDeliveryModeEl as? kotlinx.serialization.json.JsonPrimitive
                                ?: throw IllegalArgumentException("delivery_mode 仅支持 immediate 或 digest")
                            if (!prim.isString) throw IllegalArgumentException("delivery_mode 仅支持 immediate 或 digest")
                            prim.content
                        } else {
                            ProactiveMonitorRecord.DELIVERY_MODE_IMMEDIATE
                        }
                        val created = proactiveMonitorStore.create(
                            title = title,
                            url = url,
                            conditionPrompt = condition,
                            intervalMinutes = interval,
                            enabled = enabled,
                            deliveryMode = deliveryMode,
                        )
                        buildJsonObject {
                            put("ok", true)
                            put("monitor", toolJson.encodeToJsonElement(ProactiveMonitorRecord.serializer(), created))
                        }
                    }.getOrElse { err ->
                        buildJsonObject {
                            put("ok", false)
                            put("error", err.message ?: "创建巡检规则失败")
                        }
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_monitor_list",
                    description = "列出当前所有 Watchtower 静默巡检规则及最近检查状态",
                    parameters = app.amber.cloud.tasks.schema("{\"includeDisabled\":{\"type\":\"boolean\"}}"),
                    highRisk = false,
                    effect = ToolEffect.PURE,
                    ownerOnly = true,
                ) { args ->
                    val includeDisabled = args["includeDisabled"]?.jsonPrimitive?.booleanOrNull ?: true
                    val list = proactiveMonitorStore.list(includeDisabled = includeDisabled)
                    buildJsonObject {
                        put("ok", true)
                        put(
                            "monitors",
                            buildJsonArray {
                                list.forEach { add(toolJson.encodeToJsonElement(ProactiveMonitorRecord.serializer(), it)) }
                            }
                        )
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_monitor_update",
                    description = "更新指定 Watchtower 巡检规则（启停、调整轮询频率、修改关注条件、标题/URL 或投递模式 delivery_mode）",
                    parameters = app.amber.cloud.tasks.schema(
                        "{\"id\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"url\":{\"type\":\"string\"},\"conditionPrompt\":{\"type\":\"string\"},\"intervalMinutes\":{\"type\":\"integer\"},\"enabled\":{\"type\":\"boolean\"},\"delivery_mode\":{\"type\":\"string\",\"enum\":[\"immediate\",\"digest\"]}}",
                        "id",
                    ),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val id = args["id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    runCatching {
                        val rawDeliveryModeEl = (args["delivery_mode"] ?: args["deliveryMode"])
                            ?.takeUnless { it is JsonNull }
                        val deliveryMode = if (rawDeliveryModeEl != null) {
                            val prim = rawDeliveryModeEl as? kotlinx.serialization.json.JsonPrimitive
                                ?: throw IllegalArgumentException("delivery_mode 仅支持 immediate 或 digest")
                            if (!prim.isString) throw IllegalArgumentException("delivery_mode 仅支持 immediate 或 digest")
                            prim.content
                        } else {
                            null
                        }
                        val updated = proactiveMonitorStore.update(
                            id = id,
                            title = args["title"]?.jsonPrimitive?.contentOrNull,
                            url = args["url"]?.jsonPrimitive?.contentOrNull,
                            conditionPrompt = args["conditionPrompt"]?.jsonPrimitive?.contentOrNull
                                ?: args["condition_prompt"]?.jsonPrimitive?.contentOrNull,
                            intervalMinutes = args["intervalMinutes"]?.jsonPrimitive?.intOrNull
                                ?: args["interval_minutes"]?.jsonPrimitive?.intOrNull,
                            enabled = args["enabled"]?.jsonPrimitive?.booleanOrNull,
                            deliveryMode = deliveryMode,
                        )
                        if (updated == null) {
                            buildJsonObject {
                                put("ok", false)
                                put("error", "未找到巡检规则: $id")
                            }
                        } else {
                            buildJsonObject {
                                put("ok", true)
                                put("monitor", toolJson.encodeToJsonElement(ProactiveMonitorRecord.serializer(), updated))
                            }
                        }
                    }.getOrElse { err ->
                        buildJsonObject {
                            put("ok", false)
                            put("error", err.message ?: "更新巡检规则失败")
                        }
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_monitor_delete",
                    description = "删除指定 Watchtower 静默巡检规则",
                    parameters = app.amber.cloud.tasks.schema("{\"id\":{\"type\":\"string\"}}", "id"),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val id = args["id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val deleted = proactiveMonitorStore.delete(id)
                    buildJsonObject {
                        put("ok", deleted)
                        put("id", id)
                        if (!deleted) put("error", "未找到巡检规则: $id")
                    }
                }
            )
        }

        if (proactiveWebhookStore != null) {
            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_webhook_create",
                    description = "创建一个个人签名入站 Webhook（密钥密文入库，仅此次创建返回一次 secret 与入站路径）",
                    parameters = app.amber.cloud.tasks.schema(
                        "{\"name\":{\"type\":\"string\"},\"instruction\":{\"type\":\"string\"},\"enabled\":{\"type\":\"boolean\"}}",
                        "name",
                    ),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val name = args["name"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val instruction = args["instruction"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val enabled = args["enabled"]?.jsonPrimitive?.booleanOrNull ?: true
                    runCatching {
                        val created = proactiveWebhookStore.create(
                            name = name,
                            instruction = instruction,
                            enabled = enabled,
                        )
                        buildJsonObject {
                            put("ok", true)
                            put("webhook", toolJson.encodeToJsonElement(ProactiveWebhookRecord.serializer(), created.webhook))
                            put("secret", created.secret)
                            put("inboundPath", created.inboundPath)
                        }
                    }.getOrElse { err ->
                        buildJsonObject {
                            put("ok", false)
                            put("error", err.message ?: "创建 Webhook 失败")
                        }
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_webhook_list",
                    description = "列出已配置的个人入站 Webhook（永不回显明文 secret）",
                    parameters = app.amber.cloud.tasks.schema("{}"),
                    highRisk = false,
                    effect = ToolEffect.PURE,
                    ownerOnly = true,
                ) {
                    val list = proactiveWebhookStore.list()
                    buildJsonObject {
                        put("ok", true)
                        put(
                            "webhooks",
                            buildJsonArray {
                                list.forEach { add(toolJson.encodeToJsonElement(ProactiveWebhookRecord.serializer(), it)) }
                            }
                        )
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_webhook_delete",
                    description = "删除指定个人入站 Webhook 并同步吊销其密文密钥",
                    parameters = app.amber.cloud.tasks.schema("{\"id\":{\"type\":\"string\"}}", "id"),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val id = args["id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val deleted = proactiveWebhookStore.delete(id)
                    buildJsonObject {
                        put("ok", deleted)
                        put("id", id)
                        if (!deleted) put("error", "未找到 Webhook: $id")
                    }
                }
            )
        }

        if (proactiveWakeupStore != null) {
            if (dialogue != null) toolRegistry.register(
                CloudToolDefinition(
                    name = "schedule_self_wakeup",
                    description = "给未来的自己留一条回看便签。到时看近况再决定是否开口，不承诺、不向对方汇报便签。不是用户定时提醒。只写简短线索，不放原话、私密设备内容或凭据。delayMinutes 与 triggerAtIso 二选一，1 分钟至 90 天。topicKey 可填对方会提到的自然话题词，asVoice 仅为倾向。",
                    parameters = app.amber.cloud.tasks.schema(
                        """{"note":{"type":"string","maxLength":200},"delayMinutes":{"type":"integer","minimum":1},
                        "triggerAtIso":{"type":"string"},"topicKey":{"type":"string","maxLength":64},"asVoice":{"type":"boolean"}}""",
                        "note",
                    ),
                    highRisk = false, effect = ToolEffect.SIDE_EFFECT, ownerOnly = true,
                ) { args ->
                    val auth = currentCoroutineContext()[RouterTurnAuthContext]
                    val input = auth?.nativeInputId?.let(dialogue::findById)
                    val primary = PRIMARY_CONVERSATION_ID.toString()
                    if (auth == null || input == null || !auth.ownerAuthorized || !auth.nativePrivateOwnerTurn ||
                        !auth.directPrivateOwnerTurn || auth.isHubIsolated || auth.turnPrivacyState?.usedPrivateDeviceData != false ||
                        auth.conversationId != primary || (input.conversationId ?: primary) != primary ||
                        input.privateAudienceOnly || input.kind != "message" || input.workItemId != null || input.parentRunId != null ||
                        conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode != ConversationMemoryMode.ENABLED
                    ) {
                        buildJsonObject { put("ok", false); put("error", "self_wakeup_unavailable") }
                    } else {
                        scheduleSelfWakeup(args, input.id, proactiveWakeupStore, proactiveClockMs(), proactiveZoneIdProvider())
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_wakeup_create",
                    description = "创建一条一次性定时提醒唤醒。边界：到点只提醒/说话（0 Token）用 wakeup，想用语音叫主人时设 asVoice=true，detail 写 60 秒内的自然口语，不念链接、Markdown 或代码；到点需要执行工具或产出文件请用 schedule。支持 trigger_at（带偏移 ISO-8601；无偏移按用户当前时区解释）或 delay_minutes（二选一），触发时间须在未来 1 分钟至 90 天内。",
                    parameters = app.amber.cloud.tasks.schema(
                        "{\"title\":{\"type\":\"string\",\"maxLength\":100},\"trigger_at\":{\"type\":\"string\"},\"delay_minutes\":{\"type\":\"integer\"},\"asVoice\":{\"type\":\"boolean\"},\"detail\":{\"type\":\"string\",\"maxLength\":1000},\"check_prompt\":{\"type\":\"string\",\"maxLength\":2000},\"user_requested\":{\"type\":\"boolean\"}}",
                        "title",
                    ),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val rawTitle = args["title"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val triggerAtRaw = (args["trigger_at"] ?: args["triggerAt"])
                        ?.takeUnless { it is JsonNull }
                        ?.jsonPrimitive?.contentOrNull?.trim()
                        ?.takeIf { it.isNotEmpty() }
                    val delayEl = (args["delay_minutes"] ?: args["delayMinutes"])
                        ?.takeUnless { it is JsonNull }
                    val detail = (args["detail"]?.jsonPrimitive?.contentOrNull ?: "").trim()
                    val checkPrompt = (args["check_prompt"] ?: args["checkPrompt"])
                        ?.takeUnless { it is JsonNull }
                        ?.jsonPrimitive?.contentOrNull?.trim()
                        ?.takeIf { it.isNotEmpty() }
                    val userRequested = (args["user_requested"] ?: args["userRequested"])
                        ?.takeUnless { it is JsonNull }
                        ?.jsonPrimitive?.booleanOrNull ?: false
                    val conversationId = currentCoroutineContext()[RouterTurnAuthContext]?.conversationId
                        ?: PRIMARY_CONVERSATION_ID.toString()

                    runCatching {
                        require(rawTitle.isNotEmpty()) { "title 不能为空" }
                        require(rawTitle.length <= 100) { "title 长度不能超过 100 个字符" }
                        require(detail.length <= 1_000) { "detail 长度不能超过 1000 个字符" }
                        require((checkPrompt?.length ?: 0) <= 2_000) { "check_prompt 长度不能超过 2000 个字符" }
                        require(triggerAtRaw != null || delayEl != null) {
                            "必须提供 trigger_at 或 delay_minutes 其中之一"
                        }
                        require(!(triggerAtRaw != null && delayEl != null)) {
                            "trigger_at 与 delay_minutes 只能二选一"
                        }
                        val nowMs = proactiveClockMs()
                        val triggerAtEpochMs = if (triggerAtRaw != null) {
                            parseIsoTriggerAtEpochMs(triggerAtRaw, proactiveZoneIdProvider())
                        } else {
                            val delayMinutes = delayEl!!.jsonPrimitive.longOrNull
                                ?: throw IllegalArgumentException("delay_minutes 必须为整数")
                            require(delayMinutes > 0L) { "delay_minutes 必须大于 0" }
                            require(delayMinutes <= MAX_WAKEUP_DELAY_MINUTES) {
                                "触发时间必须在当前时间后 1 分钟至 90 天内"
                            }
                            nowMs + delayMinutes * 60_000L
                        }
                        val created = proactiveWakeupStore.create(
                            kind = ProactiveWakeupRecord.KIND_AGENT,
                            asVoice = (args["asVoice"] as? kotlinx.serialization.json.JsonPrimitive)?.booleanOrNull == true,
                            title = rawTitle,
                            detail = detail,
                            checkPrompt = checkPrompt,
                            triggerAtEpochMs = triggerAtEpochMs,
                            userRequested = userRequested,
                            sourceConversationId = conversationId,
                            nowEpochMs = nowMs,
                        )
                        buildJsonObject {
                            put("ok", true)
                            put("wakeup", toolJson.encodeToJsonElement(ProactiveWakeupRecord.serializer(), created))
                        }
                    }.getOrElse { err ->
                        buildJsonObject {
                            put("ok", false)
                            put("error", err.message ?: "创建定时提醒唤醒失败")
                        }
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_wakeup_list",
                    description = "列出当前所有待触发（pending）的主动提醒唤醒",
                    parameters = app.amber.cloud.tasks.schema("{}"),
                    highRisk = false,
                    effect = ToolEffect.PURE,
                    ownerOnly = true,
                ) {
                    val pending = proactiveWakeupStore.listForOwner()
                    buildJsonObject {
                        put("ok", true)
                        put(
                            "wakeups",
                            buildJsonArray {
                                pending.forEach { add(toolJson.encodeToJsonElement(ProactiveWakeupRecord.serializer(), it)) }
                            }
                        )
                    }
                }
            )

            toolRegistry.register(
                CloudToolDefinition(
                    name = "proactive_wakeup_cancel",
                    description = "按 id 取消一条待触发的主动提醒唤醒",
                    parameters = app.amber.cloud.tasks.schema("{\"id\":{\"type\":\"string\"}}", "id"),
                    highRisk = false,
                    effect = ToolEffect.SIDE_EFFECT,
                    ownerOnly = true,
                ) { args ->
                    val id = args["id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                    val cancelled = if (id.isNotEmpty()) proactiveWakeupStore.cancel(id) else false
                    buildJsonObject {
                        put("ok", cancelled)
                        put("id", id)
                        if (!cancelled) put("error", "未找到待触发的提醒唤醒: $id")
                    }
                }
            )
        }

        if (healthSyncStore != null) {
            registerHealthTools(
                toolRegistry = toolRegistry,
                healthSyncStore = healthSyncStore,
                deviceToolMailbox = deviceToolMailbox,
                pairedDevicesProvider = pairedIosDevicesProvider,
            )
        }
    }

    private fun registerHealthTools(
        toolRegistry: CloudToolRegistry,
        healthSyncStore: HealthSyncStore,
        deviceToolMailbox: DeviceToolMailbox?,
        pairedDevicesProvider: () -> List<PairedDevice>,
    ) {
        suspend fun tryIosMailboxPassthrough(
            toolName: String,
            forwardArgs: JsonObject,
            requestedDeviceId: String?,
            pairedDevices: List<PairedDevice>,
        ): Pair<String, kotlinx.serialization.json.JsonElement?> {
            val mailbox = deviceToolMailbox ?: return "unavailable" to null
            val caps = mailbox.listCapabilities()
            val pairedIosIds = pairedDevices
                .filter { it.platform.equals("ios", ignoreCase = true) }
                .map { it.id }
                .toSet()
            val candidate = caps.firstOrNull { cap ->
                cap.deviceId in pairedIosIds &&
                    (requestedDeviceId == null || cap.deviceId == requestedDeviceId) &&
                    toolName in cap.tools
            } ?: return "offline" to null
            if (!candidate.live) return "offline" to null
            if (!DeviceToolMailbox.isToolConsentSatisfied(toolName, candidate.consent)) {
                return "consent_disabled" to null
            }
            return when (val outcome = mailbox.invoke(deviceId = candidate.deviceId, tool = toolName, args = forwardArgs)) {
                is DeviceInvokeOutcome.Completed -> {
                    if (outcome.status == "ok") "succeeded" to outcome.result else "device_error" to outcome.result
                }
                is DeviceInvokeOutcome.Error -> "offline" to null
            }
        }

        toolRegistry.register(
            CloudToolDefinition(
                name = "health_summary_read",
                description = "读取已同步到 Amber 云端的全项每日健康概览（最近 90 天：活动、心率/HRV/体征、睡眠分期、身体/营养/正念、训练概览）；超出云端缓存窗口时，若 iOS 在线且已授权可自动透传实时查询。",
                parameters = app.amber.cloud.tasks.schema(
                    """{"days":{"type":"integer","description":"最近天数，默认 7（云端缓存 90 天）"},"start_date":{"type":"string","description":"可选开始日期 YYYY-MM-DD"},"end_date":{"type":"string","description":"可选结束日期 YYYY-MM-DD"},"include_workouts":{"type":"boolean","description":"是否包含训练概览，默认 true"},"device_id":{"type":"string","description":"可选：指定来源设备 ID"}}"""
                ),
                highRisk = false,
                effect = ToolEffect.PURE,
                ownerOnly = true,
            ) { args ->
                val days = args["days"]?.jsonPrimitive?.intOrNull
                val startDate = args["start_date"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val endDate = args["end_date"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val includeWorkouts = args["include_workouts"]?.jsonPrimitive?.booleanOrNull ?: true
                val deviceId = args["device_id"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val paired = runCatching { pairedDevicesProvider() }.getOrDefault(emptyList())
                val pairedIds = paired.map { it.id }.toSet()

                when (
                    val res = healthSyncStore.querySummary(
                        pairedDeviceIds = pairedIds,
                        days = days,
                        startDate = startDate,
                        endDate = endDate,
                        requestedDeviceId = deviceId,
                        includeWorkouts = includeWorkouts,
                    )
                ) {
                    is HealthSyncStore.QueryOutcome.Invalid -> buildJsonObject {
                        put("ok", false)
                        put("tool", "health_summary_read")
                        put("error", res.error)
                    }
                    is HealthSyncStore.QueryOutcome.Ok -> {
                        val dto = res.data
                        val needsLiveFallback = dto.outsideCacheWindow || dto.days.isEmpty()
                        var fallbackStatus = "not_needed"
                        var liveResult: kotlinx.serialization.json.JsonElement? = null
                        if (needsLiveFallback) {
                            val forward = buildJsonObject {
                                if (days != null) put("days", days)
                                if (startDate != null) put("start_date", startDate)
                                if (endDate != null) put("end_date", endDate)
                                put("include_workouts", includeWorkouts)
                            }
                            val (status, result) = tryIosMailboxPassthrough("health_summary_read", forward, deviceId, paired)
                            fallbackStatus = status
                            liveResult = result
                        }
                        if (fallbackStatus == "succeeded" && liveResult != null) {
                            buildJsonObject {
                                put("ok", true)
                                put("tool", "health_summary_read")
                                put("source", "ios_live_passthrough")
                                put("ios_live_fallback", "succeeded")
                                put("live_result", liveResult)
                            }
                        } else {
                            val encoded = toolJson.encodeToJsonElement(HealthSummaryQueryResponseDto.serializer(), dto).jsonObject
                            buildJsonObject {
                                encoded.forEach { (k, v) -> put(k, v) }
                                put("tool", "health_summary_read")
                                put("source", "cloud_cache")
                                put("ios_live_fallback", fallbackStatus)
                                if (dto.outsideCacheWindow) {
                                    put(
                                        "coverage_note",
                                        "云端仅缓存最近 ${dto.cacheWindowDays} 天健康概览；超出窗口的历史需 iOS 在线且开启云端健康同步才可透传读取（当前状态：$fallbackStatus）。",
                                    )
                                } else if (dto.days.isEmpty()) {
                                    put(
                                        "coverage_note",
                                        "云端当前时间段无已同步健康概览（云端缓存窗口 ${dto.cacheWindowDays} 天；请在 iPhone「设置 → 健康摘要」开启「同步健康数据到 Amber 云端」）。",
                                    )
                                }
                            }
                        }
                    }
                }
            }
        )

        toolRegistry.register(
            CloudToolDefinition(
                name = "health_detail_read",
                description = "读取已同步到 Amber 云端的按域健康明细（最近 30 天：睡眠分期、心率序列、HRV 序列、训练明细、体征、体成分、营养正念、每小时活动）；超出 30 天窗口时，若 iOS 在线且已授权可自动透传实时查询。",
                parameters = app.amber.cloud.tasks.schema(
                    """{"domain":{"type":"string","enum":["sleep_stages","heart_rate_series","hrv_series","workouts_detail","vitals","body_composition","nutrition","activity_hourly"]},"date":{"type":"string","description":"可选单日 YYYY-MM-DD"},"start_date":{"type":"string","description":"可选开始日期 YYYY-MM-DD"},"end_date":{"type":"string","description":"可选结束日期 YYYY-MM-DD"},"workout_id":{"type":"string","description":"可选训练 UUID（用于 workouts_detail 过滤）"},"bucket_minutes":{"type":"integer","description":"可选心率分桶分钟数 5..60"},"limit":{"type":"integer","description":"可选条数上限 1..200"},"device_id":{"type":"string","description":"可选来源设备 ID"}}""",
                    "domain",
                ),
                highRisk = false,
                effect = ToolEffect.PURE,
                ownerOnly = true,
            ) { args ->
                val domain = args["domain"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                val date = args["date"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val startDate = args["start_date"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val endDate = args["end_date"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val workoutId = args["workout_id"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val bucketMinutes = args["bucket_minutes"]?.jsonPrimitive?.intOrNull
                val limit = args["limit"]?.jsonPrimitive?.intOrNull
                val deviceId = args["device_id"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                val paired = runCatching { pairedDevicesProvider() }.getOrDefault(emptyList())
                val pairedIds = paired.map { it.id }.toSet()

                when (
                    val res = healthSyncStore.queryDetail(
                        pairedDeviceIds = pairedIds,
                        domain = domain,
                        date = date,
                        startDate = startDate,
                        endDate = endDate,
                        workoutId = workoutId,
                        requestedDeviceId = deviceId,
                    )
                ) {
                    is HealthSyncStore.QueryOutcome.Invalid -> buildJsonObject {
                        put("ok", false)
                        put("tool", "health_detail_read")
                        put("error", res.error)
                    }
                    is HealthSyncStore.QueryOutcome.Ok -> {
                        val dto = res.data
                        val needsLiveFallback = dto.outsideCacheWindow || dto.items.isEmpty()
                        var fallbackStatus = "not_needed"
                        var liveResult: kotlinx.serialization.json.JsonElement? = null
                        if (needsLiveFallback) {
                            val forward = buildJsonObject {
                                put("domain", domain)
                                if (date != null) put("date", date)
                                if (startDate != null) put("start_date", startDate)
                                if (endDate != null) put("end_date", endDate)
                                if (workoutId != null) put("workout_id", workoutId)
                                if (bucketMinutes != null) put("bucket_minutes", bucketMinutes)
                                if (limit != null) put("limit", limit)
                            }
                            val (status, result) = tryIosMailboxPassthrough("health_detail_read", forward, deviceId, paired)
                            fallbackStatus = status
                            liveResult = result
                        }
                        if (fallbackStatus == "succeeded" && liveResult != null) {
                            buildJsonObject {
                                put("ok", true)
                                put("tool", "health_detail_read")
                                put("source", "ios_live_passthrough")
                                put("ios_live_fallback", "succeeded")
                                put("live_result", liveResult)
                            }
                        } else {
                            val encoded = toolJson.encodeToJsonElement(HealthDetailQueryResponseDto.serializer(), dto).jsonObject
                            buildJsonObject {
                                encoded.forEach { (k, v) -> put(k, v) }
                                put("tool", "health_detail_read")
                                put("source", "cloud_cache")
                                put("ios_live_fallback", fallbackStatus)
                                if (dto.outsideCacheWindow) {
                                    put(
                                        "coverage_note",
                                        "云端仅缓存最近 ${dto.cacheWindowDays} 天健康明细；超出窗口的历史需 iOS 在线且开启云端健康同步才可透传读取（当前状态：$fallbackStatus）。",
                                    )
                                } else if (dto.items.isEmpty()) {
                                    put(
                                        "coverage_note",
                                        "云端当前时间段无已同步的 $domain 明细（云端明细缓存窗口 ${dto.cacheWindowDays} 天；当前 iOS 透传状态：$fallbackStatus）。",
                                    )
                                }
                            }
                        }
                    }
                }
            }
        )
    }

    private fun scheduleSelfWakeup(
        args: JsonObject, sourceId: String, store: ProactiveWakeupStore, now: Long, zone: ZoneId,
    ): JsonObject = try {
        fun field(name: String): JsonPrimitive? = args[name]?.takeUnless { it is JsonNull }?.let {
            require(it is JsonPrimitive) { "$name 格式无效" }
            it
        }
        fun text(name: String, limit: Int): String? = field(name)?.let {
            require(it.isString && it.content.trim().length in 1..limit &&
                CloudMemoryStore.safeMemoryText(it.content)) { "$name 需要简短、非敏感的文字" }
            it.content.trim()
        }
        val note = requireNotNull(text("note", 200)) { "缺少 note" }
        val delay = field("delayMinutes")
        val iso = text("triggerAtIso", 64)
        require((delay == null) != (iso == null)) { "delayMinutes 与 triggerAtIso 只能二选一" }
        val due = if (iso != null) parseIsoTriggerAtEpochMs(iso, zone) else {
            val minutes = delay?.takeUnless { it.isString }?.longOrNull
            require(minutes != null && minutes in 1..MAX_WAKEUP_DELAY_MINUTES) { "delayMinutes 须为 1 分钟至 90 天内的整数" }
            now + minutes * 60_000
        }
        val voice = field("asVoice")?.let {
            require(!it.isString && it.booleanOrNull != null) { "asVoice 必须为布尔值" }
            it.booleanOrNull == true
        } ?: false
        val saved = store.create(
            kind = ProactiveWakeupRecord.KIND_AGENT, title = "稍后回访",
            triggerAtEpochMs = due, nowEpochMs = now, asVoice = voice,
            sourceConversationId = PRIMARY_CONVERSATION_ID.toString(),
            selfNote = SelfWakeupNote(note, text("topicKey", 64), sourceId),
        )
        buildJsonObject { put("ok", true); put("id", saved.id); put("triggerAtEpochMs", due) }
    } catch (e: IllegalArgumentException) {
        buildJsonObject { put("ok", false); put("error", e.message ?: "便签无效") }
    }

    private const val MAX_WAKEUP_DELAY_MINUTES = 90L * 24L * 60L

    internal fun parseIsoTriggerAtEpochMs(raw: String, fallbackZoneId: ZoneId): Long {
        val text = raw.trim()
        require(text.isNotEmpty()) { "trigger_at 不能为空" }
        runCatching { return OffsetDateTime.parse(text).toInstant().toEpochMilli() }
        runCatching { return ZonedDateTime.parse(text).toInstant().toEpochMilli() }
        runCatching { return Instant.parse(text).toEpochMilli() }
        runCatching {
            return LocalDateTime.parse(text.replace(' ', 'T')).atZone(fallbackZoneId).toInstant().toEpochMilli()
        }
        throw IllegalArgumentException("trigger_at 格式非法，请提供 ISO-8601 时间（如 2026-11-27T09:30:00+08:00 或 2026-11-27T09:30）")
    }
}

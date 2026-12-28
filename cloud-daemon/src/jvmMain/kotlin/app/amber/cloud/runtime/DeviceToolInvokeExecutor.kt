package app.amber.cloud.runtime

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.DeviceInvokeOutcome
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.gateway.WorkItemOrchestrationTracker
import app.amber.cloud.gateway.WorkerDeviceCallAuthContext
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.security.CredentialRedactor
import app.amber.core.model.MemoryScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

private const val CONNECTED_DEVICES_OPEN_TAG = "<connected-devices>"

/**
 * Per-turn privacy state shared across tool calls within a single Router turn.
 * Once a personal mail or local history tool is accessed, automatic memory writes, conversation
 * tagging, commitment extraction, and cross-channel/IM fanout are blocked for that turn.
 */
class TurnPrivacyState(privateSource: Boolean = false, val mailDestination: String? = null) {
    val usedPrivateMailSource = AtomicBoolean(privateSource)
    val usedPrivateHistorySource = AtomicBoolean(false)
    @Volatile var historyDeviceId: String? = null
        private set
    val usedPrivateDeviceData: Boolean
        get() = usedPrivateMailSource.get() || usedPrivateHistorySource.get()
    private val mailReadCount = AtomicInteger(0)
    @Volatile var mailSource: Pair<String, String>? = null
        private set

    @Synchronized
    fun pinMailSource(deviceId: String, binding: String): Boolean {
        val selected = deviceId to binding
        if (mailSource == null) mailSource = selected
        return mailSource == selected
    }

    fun markPrivateMailAccessed() {
        usedPrivateMailSource.set(true)
    }

    fun markPrivateHistoryAccessed(deviceId: String? = null) {
        usedPrivateHistorySource.set(true)
        if (deviceId != null) historyDeviceId = deviceId
    }

    fun tryConsumeMailReadSlot(maxPerTurn: Int = DeviceToolInvokeExecutor.MAX_MAIL_READS_PER_TURN): Boolean {
        while (true) {
            val current = mailReadCount.get()
            if (current >= maxPerTurn) return false
            if (mailReadCount.compareAndSet(current, current + 1)) return true
        }
    }

    fun currentMailReadCount(): Int = mailReadCount.get()
}

/**
 * Ephemerally attaches `<connected-devices>...</connected-devices>` to the last [MessageRole.USER] message
 * without touching any [MessageRole.SYSTEM] prefix or mutating stored history.
 *
 * In V2, prepends as a leading text part BEFORE the user's original text/attachments.
 */
fun appendConnectedDevicesToLastUserMessage(
    messages: List<UIMessage>,
    connectedDevicesBlock: String?,
    rendererVersion: app.amber.core.settings.PromptRendererVersion =
        app.amber.core.settings.SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION,
): List<UIMessage> {
    val block = connectedDevicesBlock?.trim()?.takeIf { it.isNotEmpty() } ?: return messages
    val lastUserIdx = messages.indexOfLast { it.role == MessageRole.USER }
    if (lastUserIdx < 0) return messages
    val target = messages[lastUserIdx]
    if (target.parts.any { it is UIMessagePart.Text && it.text.contains(CONNECTED_DEVICES_OPEN_TAG) }) {
        return messages
    }
    return messages.toMutableList().apply {
        this[lastUserIdx] = if (rendererVersion == app.amber.core.settings.PromptRendererVersion.V2) {
            val part = UIMessagePart.Text(
                text = "$block\n\n",
                metadata = JsonObject(
                    mapOf(
                        app.amber.core.settings.SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_KEY to
                            JsonPrimitive(app.amber.core.settings.SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_VALUE),
                    )
                ),
            )
            target.copy(parts = listOf(part) + target.parts)
        } else {
            target.copy(parts = target.parts + UIMessagePart.Text("\n\n$block"))
        }
    }
}

/**
 * Single cloud-side entry executor for `device_tool_invoke` (P3 L1 read-only tools).
 *
 * Enforces:
 * - Static cloud-side schema validation (devices never supply schemas/descriptions)
 * - Static L1 risk check (unknown / L2 / L3 tools rejected)
 * - Strict owner private chat authorization (`device_tool_forbidden` for non-owner / worker / hub-isolated / mixed batch)
 * - Personal mail privacy boundaries: native owner private chat only, max 3 reads/turn, <=200-char excerpts,
 *   no cached snapshot or cross-Mac fallback, `<untrusted_device_data>` prompt fencing
 * - Fallback chain for calendar/reminders (`DeviceContextSnapshotStore`) and memory (`CloudMemoryStore`)
 */
class DeviceToolInvokeExecutor(
    private val gatewayState: CloudGatewayState,
    private val memoryStore: CloudMemoryStore,
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val mailbox: DeviceToolMailbox get() = gatewayState.deviceToolMailbox

    fun toolDefinition(): CloudToolDefinition = CloudToolDefinition(
        name = "device_tool_invoke",
        description = "调用主人已配对且授权的跨端设备工具（支持状态查询、远端唤醒解锁、剪贴板、媒体桥接、Android 虚拟屏、日历、提醒、历史、记忆与受限邮件读取）。当 device_status 返回 keyguardLocked=true 且 canRemoteWake=true 时，可先调用 device_wake（参数 bringToForeground，默认 true）点亮屏幕并解散无密码锁屏，再继续调用剪贴板/相册/虚拟屏工具。可指定 targetDeviceId/device 或 targetPlatform，默认自动匹配首个在线且授权的设备。",
        highRisk = false,
        effect = ToolEffect.NETWORK_READ,
        ownerOnly = true,
        parameters = app.amber.cloud.tasks.schema(
            """{
              "device":{"type":"string","description":"目标设备 ID 或 auto"},
              "targetDeviceId":{"type":"string","description":"可选：指定目标设备 ID（与 device 等价）"},
              "targetPlatform":{"type":"string","enum":["ios","macos","android","harmony"],"description":"可选：限定目标平台"},
              "tool":{"type":"string","enum":["local_mail_search","local_mail_read","local_calendar_list","local_reminders_list","local_history_search","local_memory_search","device_status","device_wake","device_clipboard_read","device_clipboard_write","device_media_search","device_media_latest","device_media_read","android_virtual_screen_screenshot","android_virtual_screen_run"]},
              "args":{"type":"object","description":"对应设备工具的结构化参数（device_wake 支持可选布尔参数 bringToForeground，默认 true）"},
              "timeoutMs":{"type":"integer","description":"可选：覆盖超时时间（毫秒），device_wake 默认 30000，虚拟屏任务最高 60000"}
            }""",
            "tool",
        ),
        handler = { args -> execute(args) },
    )

    fun deviceListToolDefinition(): CloudToolDefinition = CloudToolDefinition(
        name = "device_list",
        description = "列出主人已配对的设备、在线状态与已授权能力列表（供跨设备调用与编排前核对目标设备）。",
        highRisk = false,
        effect = ToolEffect.PURE,
        ownerOnly = true,
        allowWorkerOwnerDelegated = true,
        parameters = app.amber.cloud.tasks.schema("{}"),
        handler = { executeDeviceList() },
    )

    fun deviceCallToolDefinition(): CloudToolDefinition = CloudToolDefinition(
        name = "device_call",
        description = "在主人已授权范围内远程调用指定已配对设备的工具（支持跨设备多步编排，复用 relayId 传递文件，自动推送 orchestration.step_updated 进度卡片）。",
        highRisk = false,
        effect = ToolEffect.NETWORK_READ,
        ownerOnly = true,
        allowWorkerOwnerDelegated = true,
        parameters = app.amber.cloud.tasks.schema(
            """{
              "deviceId":{"type":"string","description":"目标设备 ID"},
              "tool":{"type":"string","description":"目标设备已声明并授权的工具名；block_run 仅接收已授权的命名积木 name 与 inputs"},
              "arguments":{"type":"object","description":"工具参数对象"},
              "stepId":{"type":"string","description":"可选：编排步骤 ID（如 s1、s2）"},
              "stepTitle":{"type":"string","description":"可选：展示在进度卡片上的步骤标题"},
              "taskTitle":{"type":"string","description":"可选：展示在进度卡片上的任务标题"},
              "timeoutMs":{"type":"integer","description":"可选：超时毫秒数"}
            }""",
            "deviceId",
            "tool",
        ),
        handler = { args -> executeDeviceCall(args) },
    )

    suspend fun executeDeviceList(): JsonElement {
        val turnAuth = currentCoroutineContext()[RouterTurnAuthContext]
        val workerAuth = currentCoroutineContext()[WorkerDeviceCallAuthContext]
        val authorized = (turnAuth != null && turnAuth.ownerAuthorized && !turnAuth.isHubIsolated) ||
            (workerAuth != null && workerAuth.ownerAuthorized)
        if (!authorized) {
            return errorResponse("device_tool_forbidden", "当前会话或身份无权查询主人设备列表")
        }
        val paired = runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList())
        val capsById = mailbox.listCapabilities().associateBy { it.deviceId }
        return buildJsonArray {
            for (dev in paired) {
                val cap = capsById[dev.id]
                val enabledTools = cap?.tools
                    ?.filter { it !in ToolRiskPolicy.P3_PRIVATE_DATA_TOOLS && DeviceToolMailbox.isToolConsentSatisfied(it, cap.consent) }
                    .orEmpty()
                add(
                    buildJsonObject {
                        put("deviceId", dev.id)
                        put("name", dev.name)
                        put("platform", dev.platform)
                        put("online", cap?.live == true)
                        put("pushReachable", gatewayState.isDevicePushReachable(dev))
                        put("lastActiveAt", cap?.updatedAtMs ?: (dev.lastSeenAt * 1_000.0).toLong())
                        put("capabilities", buildJsonArray { enabledTools.forEach { add(JsonPrimitive(it)) } })
                        cap?.toolSpecs?.let { specs ->
                            put("toolSpecs", JsonArray(specs.filterNot { spec ->
                                ((spec as? JsonObject)?.get("name") as? JsonPrimitive)?.content in ToolRiskPolicy.P3_PRIVATE_DATA_TOOLS
                            }))
                        }
                    },
                )
            }
        }
    }

    suspend fun executeDeviceCall(rawArgs: JsonObject): JsonObject {
        val turnAuth = currentCoroutineContext()[RouterTurnAuthContext]
        val workerAuth = currentCoroutineContext()[WorkerDeviceCallAuthContext]
        val authorized = (turnAuth != null && turnAuth.ownerAuthorized && !turnAuth.isHubIsolated) ||
            (workerAuth != null && workerAuth.ownerAuthorized)
        if (!authorized) {
            return errorResponse("device_tool_forbidden", "当前会话或身份无权调用主人设备工具")
        }

        val deviceId = (rawArgs["deviceId"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim().orEmpty()
        if (deviceId.isEmpty() || deviceId.length > 128 || deviceId.any(Char::isISOControl)) {
            return errorResponse("invalid_args", "缺少合法的 deviceId")
        }
        val toolName = (rawArgs["tool"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim().orEmpty()
        if (toolName.isEmpty() || toolName.length > 128 || toolName.any(Char::isISOControl)) {
            return errorResponse("invalid_args", "缺少合法的 tool")
        }
        if (toolName in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "device" to deviceId, "status" to "forbidden_mail_tool"))
            return errorResponse("device_tool_forbidden", "私人邮件能力不支持通过 device_call 或云端 Worker 调用", deviceId = deviceId)
        }
        if (toolName in ToolRiskPolicy.P3_PRIVATE_HISTORY_TOOLS) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "device" to deviceId, "status" to "forbidden_private_history_tool"))
            return errorResponse("device_tool_forbidden", "本机历史检索仅支持主人原生私聊会话通过私密通道调用，不支持 device_call 或云端 Worker 调用", deviceId = deviceId)
        }
        if (toolName !in ToolRiskPolicy.P3_CLIENT_CALLABLE_TOOLS) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "device" to deviceId, "status" to "device_unsupported"))
            return errorResponse("device_unsupported", "工具 $toolName 不在允许的跨设备调用白名单内", deviceId = deviceId)
        }
        val arguments = when (val argEl = rawArgs["arguments"] ?: rawArgs["args"]) {
            null, JsonNull -> JsonObject(emptyMap())
            is JsonObject -> argEl
            else -> return errorResponse("invalid_args", "arguments 必须是对象")
        }
        val blockArgs = if (toolName == ToolRiskPolicy.BLOCK_RUN) {
            if (turnAuth?.turnPrivacyState?.usedPrivateDeviceData == true)
                return errorResponse("device_tool_forbidden", "私人来源不能转发给跨端积木")
            val depth = currentCoroutineContext()[BlockPath]?.names.orEmpty().size + 1
            if (depth > 4) return errorResponse("depth_exceeded", "积木调用深度超限")
            if ("depth" in arguments) return errorResponse("invalid_args", "深度由执行器计算")
            DeviceToolMailbox.blockArguments(arguments, depth)
                ?: return errorResponse("invalid_args", "仅支持命名积木 name 和 inputs")
        } else null
        val requestedTimeoutMs = rawArgs["timeoutMs"]?.let {
            (it as? JsonPrimitive)?.longOrNull ?: return errorResponse("invalid_args", "timeoutMs 必须是整数")
        }

        val pairedDevices = runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList())
        val targetDevice = pairedDevices.firstOrNull { it.id == deviceId }
            ?: return errorResponse("device_not_found", "目标设备未配对或不存在", deviceId = deviceId)
        val requester = if (toolName == DeviceToolMailbox.SCREEN_RECORD_TOOL || toolName == DeviceToolMailbox.MAC_RUN_TASK || toolName == ToolRiskPolicy.BLOCK_RUN) {
            pairedDevices.firstOrNull { it.id == workerAuth?.sourceDeviceId }
        } else null
        if (toolName == DeviceToolMailbox.SCREEN_RECORD_TOOL && requester == null) {
            return errorResponse("device_tool_forbidden", "录屏需要从已配对的设备发起", deviceId = deviceId)
        }

        val caps = mailbox.capabilitiesOf(deviceId)
            ?: return errorResponse("device_offline", "目标设备当前不在线", deviceId = deviceId)
        val canWakeStandby = !caps.live &&
            !DeviceToolMailbox.isWakeupForbiddenTool(toolName) &&
            toolName in caps.tools &&
            DeviceToolMailbox.isToolConsentSatisfied(toolName, caps.consent) &&
            gatewayState.isDeviceStandbyWakeable(targetDevice)
        if (!caps.live && !canWakeStandby) {
            return errorResponse("device_offline", "目标设备当前不在线", deviceId = deviceId)
        }
        if (toolName !in caps.tools) {
            return errorResponse("device_unsupported", "目标设备未开放该能力：$toolName", deviceId = deviceId)
        }
        if (!DeviceToolMailbox.isToolConsentSatisfied(toolName, caps.consent)) {
            return errorResponse("device_denied", "目标设备未开启该能力授权开关", deviceId = deviceId)
        }

        val stepIdHint = (rawArgs["stepId"] as? JsonPrimitive)?.contentOrNull
        val stepTitleHint = (rawArgs["stepTitle"] as? JsonPrimitive)?.contentOrNull
        val taskTitleHint = (rawArgs["taskTitle"] as? JsonPrimitive)?.contentOrNull
        val trackedStepId: String? = if (workerAuth != null && toolName != DeviceToolMailbox.VIDEO_WATCH_TOOL) {
            val (stepId, runningCard) = gatewayState.orchestrationTracker.beginStep(
                workItemId = workerAuth.workItemId,
                sourceDeviceId = workerAuth.sourceDeviceId ?: "cloud-daemon",
                sourceDeviceName = workerAuth.sourceDeviceName ?: gatewayState.identity.name,
                taskTitle = taskTitleHint ?: workerAuth.taskTitle,
                conversationId = workerAuth.conversationId,
                stepId = stepIdHint,
                stepTitle = stepTitleHint,
                targetDeviceId = targetDevice.id,
                targetDeviceName = targetDevice.name,
                tool = toolName,
            )
            gatewayState.publishOrchestrationStepUpdated(
                card = runningCard,
                conversationId = workerAuth.conversationId,
                targetDeviceId = workerAuth.sourceDeviceId,
            )
            stepId
        } else null

        val effectiveArgs = blockArgs ?: if (
            workerAuth?.sourceDeviceId != null &&
            (toolName == DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL ||
                toolName == DeviceToolMailbox.SCREEN_RECORD_TOOL ||
                toolName == DeviceToolMailbox.MAC_RUN_TASK)
        ) {
            JsonObject(arguments + ("targetDeviceId" to JsonPrimitive(workerAuth.sourceDeviceId)))
        } else {
            arguments
        }
        val defaultTimeout = when {
            toolName == DeviceToolMailbox.VIDEO_WATCH_TOOL -> DeviceToolMailbox.VIDEO_WATCH_EXECUTION_TIMEOUT_MS
            toolName in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS ||
                toolName in ToolRiskPolicy.P3_CROSS_DEVICE_SCREEN_TOOLS ||
                toolName == DeviceToolMailbox.MAC_RUN_TASK -> DeviceToolMailbox.DEFAULT_VIRTUAL_SCREEN_TIMEOUT_MS
            toolName == DeviceToolMailbox.DEVICE_WAKE_TOOL -> DeviceToolMailbox.DEFAULT_WAKE_TIMEOUT_MS
            canWakeStandby -> DeviceToolMailbox.MAX_TIMEOUT_MS
            else -> DeviceToolMailbox.DEFAULT_TIMEOUT_MS
        }
        val outcome = mailbox.invoke(
            deviceId = deviceId,
            tool = toolName,
            args = effectiveArgs,
            timeoutMs = requestedTimeoutMs ?: defaultTimeout,
            background = false,
            requester = requester,
            conversationId = workerAuth?.conversationId,
            macTaskWorkerId = workerAuth?.workItemId,
            workerStepId = trackedStepId,
            workerStepTitle = stepTitleHint,
        )

        val response = when (outcome) {
            is DeviceInvokeOutcome.Completed -> {
                gatewayState.recordAudit(
                    "device-call",
                    mapOf("tool" to toolName, "device" to deviceId, "status" to outcome.status, "callId" to outcome.callId),
                )
                val stepSucceeded = outcome.status == "ok"
                if (workerAuth != null && trackedStepId != null) {
                    val (relayId, attachments) = WorkItemOrchestrationTracker.extractRelayAndAttachments(outcome.result)
                    val summary = WorkItemOrchestrationTracker.extractOutputSummary(outcome.result)
                    val updatedCard = gatewayState.orchestrationTracker.completeStep(
                        workItemId = workerAuth.workItemId,
                        stepId = trackedStepId,
                        stepStatus = if (stepSucceeded) "done" else "failed",
                        callId = outcome.callId,
                        outputSummary = summary,
                        relayId = relayId,
                        attachments = attachments,
                    )
                    if (updatedCard != null) {
                        gatewayState.publishOrchestrationStepUpdated(
                            card = updatedCard,
                            conversationId = workerAuth.conversationId,
                            targetDeviceId = workerAuth.sourceDeviceId,
                        )
                    }
                }
                if (stepSucceeded) {
                    buildJsonObject {
                        put("callId", outcome.callId)
                        put("status", "completed")
                        put("result", outcome.result)
                        put("error", JsonNull)
                    }
                } else {
                    val code = when (outcome.status) {
                        "denied" -> "device_denied"
                        "unsupported" -> "device_unsupported"
                        "device_locked" -> "device_locked"
                        else -> mailbox.deviceErrorCode(outcome.result)
                    }
                    val msg = WorkItemOrchestrationTracker.extractOutputSummary(outcome.result) ?: "目标设备执行失败"
                    buildJsonObject {
                        put("callId", outcome.callId)
                        put("status", "failed")
                        put("result", JsonNull)
                        put("error", buildJsonObject { put("code", code); put("message", CredentialRedactor.redact(msg)) })
                    }
                }
            }
            is DeviceInvokeOutcome.Error -> {
                gatewayState.recordAudit(
                    "device-call",
                    mapOf("tool" to toolName, "device" to deviceId, "status" to outcome.code),
                )
                if (workerAuth != null && trackedStepId != null) {
                    val updatedCard = gatewayState.orchestrationTracker.completeStep(
                        workItemId = workerAuth.workItemId,
                        stepId = trackedStepId,
                        stepStatus = "failed",
                        callId = outcome.callId,
                        outputSummary = outcome.message,
                        relayId = null,
                    )
                    if (updatedCard != null) {
                        gatewayState.publishOrchestrationStepUpdated(
                            card = updatedCard,
                            conversationId = workerAuth.conversationId,
                            targetDeviceId = workerAuth.sourceDeviceId,
                        )
                    }
                }
                buildJsonObject {
                    put("callId", outcome.callId.orEmpty())
                    put("status", "failed")
                    put("result", JsonNull)
                    put("error", buildJsonObject { put("code", outcome.code); put("message", CredentialRedactor.redact(outcome.message)) })
                }
            }
        }
        return response
    }

    suspend fun execute(rawArgs: JsonObject): JsonObject {
        val turnAuth = currentCoroutineContext()[RouterTurnAuthContext]
        if (turnAuth == null || !turnAuth.ownerAuthorized || turnAuth.isHubIsolated || !turnAuth.directPrivateOwnerTurn || turnAuth.turnPrivacyState == null) {
            return errorResponse("device_tool_forbidden", "当前会话或身份无权调用主人设备工具")
        }

        // Reject attempts by model to spoof background execution or inject unknown top-level arguments.
        val unknownRoot = rawArgs.keys - ALLOWED_ROOT_ARGS
        if (unknownRoot.isNotEmpty()) {
            return errorResponse("invalid_args", "不允许未声明参数: ${unknownRoot.sorted().joinToString(",")}")
        }

        val toolName = (rawArgs["tool"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
        if (toolName.isEmpty()) {
            return errorResponse("invalid_args", "缺少 tool 参数")
        }
        if (toolName == "local_mail_delta") {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "status" to "forbidden_background_only"))
            return errorResponse("device_tool_forbidden", "local_mail_delta 仅限已授权的后台邮件跟进调度器调用")
        }
        if (ToolRiskPolicy.classifyDeviceTool(toolName) != ToolRiskLevel.L1) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "status" to "rejected_non_l1"))
            return errorResponse("device_unsupported", "工具 $toolName 不在允许的 P3 L1 只读白名单内")
        }

        val isMailTool = toolName in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS
        val isHistoryTool = toolName in ToolRiskPolicy.P3_PRIVATE_HISTORY_TOOLS
        if (isMailTool && !turnAuth.nativePrivateOwnerTurn) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "status" to "forbidden_non_native"))
            return errorResponse("device_tool_forbidden", "私人邮件查询仅限已认证主人的原生私聊会话")
        }
        if (isHistoryTool && !turnAuth.nativePrivateOwnerTurn) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "status" to "forbidden_non_native"))
            return errorResponse("device_tool_forbidden", "本机历史检索仅限已认证主人的原生私聊会话")
        }

        val deviceArg = rawArgs["targetDeviceId"] ?: rawArgs["device"]
        val requestedDevice = deviceArg?.let {
            (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content?.trim()
                ?: return errorResponse("invalid_args", "device/targetDeviceId 必须是设备 ID 或 auto")
        }.orEmpty().ifEmpty { "auto" }
        val targetPlatform = rawArgs["targetPlatform"]?.let {
            val value = (it as? JsonPrimitive)?.takeIf { prim -> prim.isString }?.content?.trim()?.lowercase()
                ?: return errorResponse("invalid_args", "targetPlatform 必须是 ios/macos/android/harmony")
            if (value.isNotEmpty() && value !in DeviceToolMailbox.ALLOWED_PLATFORMS) {
                return errorResponse("invalid_args", "不支持的目标平台: $value")
            }
            value.takeIf { v -> v.isNotEmpty() }
        }
        val requestedTimeoutMs = rawArgs["timeoutMs"]?.let {
            (it as? JsonPrimitive)?.longOrNull ?: return errorResponse("invalid_args", "timeoutMs 必须是整数")
        }
        val innerArgs = rawArgs["args"]?.let { it as? JsonObject ?: return errorResponse("invalid_args", "args 必须是对象") }
            ?: JsonObject(emptyMap())
        val validatedArgs = validateToolArgs(toolName, innerArgs)
            ?: return errorResponse("invalid_args", "工具 $toolName 的参数不合法或超出安全边界")

        if (isMailTool) {
            // Mark private mail access BEFORE dispatching so even partial/timeout turns never leak to tagger/extractor/memory.
            turnAuth.turnPrivacyState.markPrivateMailAccessed()
            if (toolName == "local_mail_read") {
                val allowed = turnAuth.turnPrivacyState.tryConsumeMailReadSlot(MAX_MAIL_READS_PER_TURN)
                if (!allowed) {
                    return errorResponse("mail_read_limit_exceeded", "单轮对话最多读取 $MAX_MAIL_READS_PER_TURN 封邮件摘录")
                }
            }
        } else if (isHistoryTool) {
            // H-06: Mark private history access BEFORE dispatching so results stay audience-scoped and
            // excluded from auto memory extraction/tagging/IM fanout, without adding mail account/credential checks.
            turnAuth.turnPrivacyState.markPrivateHistoryAccessed()
        }

        val pairedDevices = runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList())
        val pinned = if (isMailTool) turnAuth.turnPrivacyState.mailSource else null
        if (pinned != null && requestedDevice != "auto" && requestedDevice != pinned.first) {
            return errorResponse("device_denied", "本轮邮件查询已绑定其他设备")
        }
        val historyDevice = turnAuth.turnPrivacyState.historyDeviceId.takeIf { isHistoryTool }
        if (historyDevice != null && requestedDevice != "auto" && requestedDevice != historyDevice) {
            return errorResponse("device_denied", "本轮历史查询已绑定其他设备")
        }
        val target = historyDevice ?: pinned?.first ?: requestedDevice
        val fallbackDevices = if (targetPlatform == null) pairedDevices
            else pairedDevices.filter { it.platform.trim().equals(targetPlatform, ignoreCase = true) }
        return when (val selection = mailbox.selectTargetDevice(target, toolName, pairedDevices, pinned?.second, targetPlatform = targetPlatform)) {
            is DeviceToolMailbox.DeviceSelectionResult.Error -> {
                if (!isMailTool && selection.code in setOf("no_capable_device", "device_offline") &&
                    (requestedDevice == "auto" || pairedDevices.any { it.id == requestedDevice })) {
                    tryOfflineFallback(toolName, validatedArgs, fallbackDevices, requestedDevice)
                        ?: errorResponse(selection.code, selection.message, deviceId = selection.deviceId)
                } else {
                    gatewayState.recordAudit(
                        "device-call",
                        mapOf("tool" to toolName, "device" to (selection.deviceId ?: requestedDevice), "status" to selection.code),
                    )
                    errorResponse(selection.code, selection.message, deviceId = selection.deviceId)
                }
            }

            is DeviceToolMailbox.DeviceSelectionResult.Offline -> {
                val targetPaired = pairedDevices.firstOrNull { it.id == selection.deviceId }
                val canWakeStandby = !isMailTool &&
                    !DeviceToolMailbox.isWakeupForbiddenTool(toolName) &&
                    targetPaired != null &&
                    gatewayState.isDeviceStandbyWakeable(targetPaired)
                if (canWakeStandby) {
                    if (isHistoryTool) turnAuth.turnPrivacyState.markPrivateHistoryAccessed(selection.deviceId)
                    val defaultStandbyTimeout = if (toolName == DeviceToolMailbox.DEVICE_WAKE_TOOL) {
                        DeviceToolMailbox.DEFAULT_WAKE_TIMEOUT_MS
                    } else {
                        DeviceToolMailbox.MAX_TIMEOUT_MS
                    }
                    val effectiveTimeout = requestedTimeoutMs ?: defaultStandbyTimeout
                    when (val outcome = mailbox.invoke(
                        deviceId = selection.deviceId,
                        tool = toolName,
                        args = validatedArgs,
                        timeoutMs = effectiveTimeout,
                        background = false,
                    )) {
                        is DeviceInvokeOutcome.Completed -> return handleInvokeOutcome(toolName, selection.deviceId, outcome)
                        is DeviceInvokeOutcome.Error -> {
                            if (outcome.code == "device_offline") {
                                val fallback = tryOfflineFallback(toolName, validatedArgs, fallbackDevices, selection.deviceId)
                                if (fallback != null) return fallback
                            }
                            return handleInvokeOutcome(toolName, selection.deviceId, outcome)
                        }
                    }
                }
                // Target device is not live: never queue; degrade for eligible non-mail tools or return device_offline.
                if (!isMailTool) {
                    val fallback = tryOfflineFallback(toolName, validatedArgs, fallbackDevices, selection.deviceId)
                    if (fallback != null) return fallback
                }
                gatewayState.recordAudit(
                    "device-call",
                    mapOf("tool" to toolName, "device" to selection.deviceId, "status" to "device_offline"),
                )
                errorResponse("device_offline", "目标设备当前离线，未排队等待", deviceId = selection.deviceId)
            }

            is DeviceToolMailbox.DeviceSelectionResult.Selected -> {
                if (isMailTool && (selection.accountBinding == null ||
                        !turnAuth.turnPrivacyState.pinMailSource(selection.deviceId, selection.accountBinding))) {
                    return errorResponse("device_denied", "本轮邮件查询的账号绑定已变化")
                }
                if (isHistoryTool) turnAuth.turnPrivacyState.markPrivateHistoryAccessed(selection.deviceId)
                val defaultTimeout = when {
                    toolName in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS -> {
                        val requestedSec = validatedArgs["timeoutSeconds"]?.jsonPrimitive?.longOrNull
                        requestedSec?.let { it * 1_000L } ?: DeviceToolMailbox.DEFAULT_VIRTUAL_SCREEN_TIMEOUT_MS
                    }
                    toolName == DeviceToolMailbox.DEVICE_WAKE_TOOL -> DeviceToolMailbox.DEFAULT_WAKE_TIMEOUT_MS
                    else -> DeviceToolMailbox.DEFAULT_TIMEOUT_MS
                }
                val effectiveTimeout = requestedTimeoutMs ?: defaultTimeout
                val outcome = mailbox.invoke(
                    deviceId = selection.deviceId,
                    tool = toolName,
                    args = validatedArgs,
                    timeoutMs = effectiveTimeout,
                    background = false,
                    requiredAccountBinding = selection.accountBinding,
                    requiredMailDestination = turnAuth.turnPrivacyState.mailDestination,
                )
                handleInvokeOutcome(toolName, selection.deviceId, outcome)
            }
        }
    }

    private fun handleInvokeOutcome(
        toolName: String,
        deviceId: String,
        outcome: DeviceInvokeOutcome,
    ): JsonObject = when (outcome) {
        is DeviceInvokeOutcome.Error -> {
            gatewayState.recordAudit(
                "device-call",
                mapOf("tool" to toolName, "device" to deviceId, "status" to outcome.code),
            )
            errorResponse(
                code = outcome.code,
                message = outcome.message,
                deviceId = outcome.deviceId ?: deviceId,
                reason = outcome.reason,
                retryAfterSeconds = outcome.retryAfterSeconds,
            )
        }

        is DeviceInvokeOutcome.Completed -> {
            gatewayState.recordAudit(
                "device-call",
                mapOf(
                    "tool" to toolName,
                    "device" to deviceId,
                    "status" to outcome.status,
                    "durationMs" to (outcome.durationMs?.toString() ?: "0"),
                ),
            )
            when (outcome.status) {
                "ok" -> formatLiveSuccess(toolName, deviceId, outcome.capturedAtMs, outcome.result)
                "denied" -> errorResponse("device_denied", "设备本地拒绝了该只读能力调用", deviceId = deviceId)
                "unsupported" -> errorResponse("device_unsupported", "设备本地不支持工具 $toolName", deviceId = deviceId)
                "device_locked" -> errorResponse("device_locked", "目标设备已锁屏或钥匙串已锁定，无法在后台读取", deviceId = deviceId)
                else -> {
                    val obj = outcome.result as? JsonObject
                    val reason = ((obj?.get("reason") ?: obj?.get("error")) as? JsonPrimitive)?.contentOrNull?.take(64)
                    val retryAfter = (obj?.get("retryAfter") as? JsonPrimitive)?.longOrNull
                        ?: (obj?.get("retryAfterSeconds") as? JsonPrimitive)?.longOrNull
                    val msg = (obj?.get("message") as? JsonPrimitive)?.contentOrNull
                        ?.let { CredentialRedactor.redact(it).take(240) }
                        ?: "设备执行失败"
                    errorResponse(
                        code = mailbox.deviceErrorCode(outcome.result),
                        message = msg,
                        deviceId = deviceId,
                        reason = reason,
                        retryAfterSeconds = retryAfter,
                    )
                }
            }
        }
    }

    private fun formatLiveSuccess(
        toolName: String,
        deviceId: String,
        capturedAtMs: Long,
        rawResult: JsonElement,
    ): JsonObject {
        val sanitized = when (toolName) {
            "local_mail_read" -> sanitizeMailReadResult(rawResult)
            "local_mail_search" -> sanitizeMailSearchResult(rawResult)
            "local_memory_search" -> sanitizeMemorySearchResult(rawResult)
            else -> sanitizeGenericElement(rawResult)
        }
        val sanitizedObj = sanitized as? JsonObject
        val truncated = (sanitizedObj?.get("truncated") as? JsonPrimitive)?.booleanOrNull
            ?: (sanitizedObj?.get("hasMore") as? JsonPrimitive)?.booleanOrNull
            ?: false
        val effectiveCapturedAt = (sanitizedObj?.get("capturedAtMs") as? JsonPrimitive)?.longOrNull ?: capturedAtMs
        val serializedPayload = json.encodeToString(JsonElement.serializer(), sanitized)
        val fenced = wrapUntrustedDeviceData(
            deviceId = deviceId,
            capturedAtMs = effectiveCapturedAt,
            source = "live",
            truncated = truncated,
            content = serializedPayload,
        )
        return buildJsonObject {
            put("ok", true)
            put("deviceId", deviceId)
            put("tool", toolName)
            put("source", "live")
            put("capturedAtMs", effectiveCapturedAt)
            put("truncated", truncated)
            put("privateData", toolName in ToolRiskPolicy.P3_PRIVATE_DATA_TOOLS)
            put("untrusted_device_data", fenced)
        }
    }

    private fun tryOfflineFallback(
        toolName: String,
        args: JsonObject,
        pairedDevices: List<PairedDevice>,
        requestedDevice: String,
    ): JsonObject? {
        val now = clockMs()
        return when (toolName) {
            "local_calendar_list", "local_reminders_list" -> {
                val snapshots = pairedDevices.asSequence()
                    .filter { requestedDevice == "auto" || it.id == requestedDevice }
                    .mapNotNull { device ->
                        (gatewayState.deviceContextStore.read(device.id, now) as? DeviceContextSnapshotStore.ReadResult.Active)?.snapshot
                    }
                    .filter { if (toolName == "local_calendar_list") it.domains.calendarUpcoming != null else it.domains.remindersDue != null }
                val selected = snapshots.maxByOrNull { it.capturedAtEpochMs } ?: return null
                val capturedAt = selected.capturedAtEpochMs
                val fallbackDeviceId = selected.deviceId
                val payload = if (toolName == "local_calendar_list") {
                    val fromMs = args.getValue("fromMs").jsonPrimitive.longOrNull ?: return null
                    val toMs = args.getValue("toMs").jsonPrimitive.longOrNull ?: return null
                    json.encodeToString(selected.domains.calendarUpcoming!!.items.filter { it.startMs < toMs && it.endMs > fromMs })
                } else {
                    val limit = args.getValue("limit").jsonPrimitive.intOrNull ?: return null
                    json.encodeToString(selected.domains.remindersDue!!.items.take(limit))
                }
                val fenced = wrapUntrustedDeviceData(
                    deviceId = fallbackDeviceId,
                    capturedAtMs = capturedAt,
                    source = "cached_snapshot",
                    truncated = false,
                    content = payload,
                )
                gatewayState.recordAudit(
                    "device-call",
                    mapOf("tool" to toolName, "device" to fallbackDeviceId, "status" to "fallback_cached_snapshot"),
                )
                buildJsonObject {
                    put("ok", true)
                    put("deviceId", fallbackDeviceId)
                    put("tool", toolName)
                    put("source", "cached_snapshot")
                    put("capturedAtMs", capturedAt)
                    put("truncated", false)
                    put("untrusted_device_data", fenced)
                }
            }

            "local_memory_search" -> {
                val query = args["query"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val limit = (args["limit"]?.jsonPrimitive?.intOrNull ?: 5).coerceIn(1, 10)
                val recalled = memoryStore.recallForPrompt(
                    query = query,
                    limit = limit,
                    agentId = GLOBAL_MEMORY_AGENT_ID,
                    requireMatch = true,
                ).filter { rec ->
                    !rec.archived &&
                        rec.scope != MemoryScope.SHORT_TERM &&
                        !isSensitiveMemoryText(rec.content)
                }
                val items = buildJsonArray {
                    for (rec in recalled) {
                        add(
                            buildJsonObject {
                                put("id", rec.id)
                                put("scope", rec.scope.name.lowercase())
                                put("kind", rec.kind.name.lowercase())
                                put("content", CredentialRedactor.redact(rec.content).take(400))
                                put("updatedAt", rec.updatedAt)
                            }
                        )
                    }
                }
                val payload = json.encodeToString(
                    JsonObject.serializer(),
                    buildJsonObject {
                        put("items", items)
                        put("count", recalled.size)
                        put("truncated", false)
                    },
                )
                val fenced = wrapUntrustedDeviceData(
                    deviceId = "cloud-memory",
                    capturedAtMs = now,
                    source = "cloud_memory",
                    truncated = false,
                    content = payload,
                )
                gatewayState.recordAudit(
                    "device-call",
                    mapOf("tool" to toolName, "device" to "cloud-memory", "status" to "fallback_cloud_memory"),
                )
                buildJsonObject {
                    put("ok", true)
                    put("deviceId", "cloud-memory")
                    put("tool", toolName)
                    put("source", "cloud_memory")
                    put("capturedAtMs", now)
                    put("truncated", false)
                    put("untrusted_device_data", fenced)
                }
            }

            else -> null
        }
    }

    internal fun validateToolArgs(toolName: String, args: JsonObject): JsonObject? {
        return when (toolName) {
            "local_mail_search" -> {
                val allowedKeys = setOf("filter", "limit")
                if ((args.keys - allowedKeys).isNotEmpty()) return null
                val limit = (args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 5)
                if (limit !in 1..5) return null
                val filterEl = args["filter"]
                val filterObj = when (filterEl) {
                    null, JsonNull -> JsonObject(emptyMap())
                    is JsonObject -> filterEl
                    else -> return null
                }
                val allowedFilterKeys = setOf("query", "from", "to", "subject", "threadId", "afterEpochSec", "beforeEpochSec", "days")
                if ((filterObj.keys - allowedFilterKeys).isNotEmpty()) return null
                val normalizedFilter = buildJsonObject {
                    filterObj["query"]?.let { el ->
                        val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
                        if (s.length > 200) return null
                        if (s.isNotEmpty()) put("query", s)
                    }
                    filterObj["from"]?.let { el ->
                        val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
                        if (s.length > 160) return null
                        if (s.isNotEmpty()) put("from", s)
                    }
                    filterObj["to"]?.let { el ->
                        val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
                        if (s.length > 160) return null
                        if (s.isNotEmpty()) put("to", s)
                    }
                    filterObj["subject"]?.let { el ->
                        val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
                        if (s.length > 200) return null
                        if (s.isNotEmpty()) put("subject", s)
                    }
                    filterObj["threadId"]?.let { el ->
                        val s = (el as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
                        if (s.length > 128 || !SAFE_ID_REGEX.matches(s)) return null
                        put("threadId", s)
                    }
                    val afterSec = filterObj["afterEpochSec"]?.let { (it as? JsonPrimitive)?.longOrNull ?: return null }
                    val beforeSec = filterObj["beforeEpochSec"]?.let { (it as? JsonPrimitive)?.longOrNull ?: return null }
                    if (afterSec != null && afterSec < 0L) return null
                    if (beforeSec != null && beforeSec < 0L) return null
                    if (afterSec != null && beforeSec != null && beforeSec <= afterSec) return null
                    val days = filterObj["days"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null }
                    if (days != null && days !in 1..365) return null
                    if (afterSec != null) put("afterEpochSec", afterSec)
                    if (beforeSec != null) put("beforeEpochSec", beforeSec)
                    put("days", days ?: DEFAULT_MAIL_SEARCH_DAYS)
                }
                buildJsonObject {
                    put("filter", normalizedFilter)
                    put("limit", limit)
                }
            }

            "local_mail_read" -> {
                if ((args.keys - setOf("mailRef")).isNotEmpty()) return null
                val mailRef = (args["mailRef"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim().orEmpty()
                if (mailRef.isEmpty() || mailRef.length > 128 || !SAFE_ID_REGEX.matches(mailRef)) return null
                buildJsonObject { put("mailRef", mailRef) }
            }

            "local_calendar_list" -> {
                if ((args.keys - setOf("fromMs", "toMs")).isNotEmpty()) return null
                val fromMs = (args["fromMs"] as? JsonPrimitive)?.longOrNull ?: return null
                val toMs = (args["toMs"] as? JsonPrimitive)?.longOrNull ?: return null
                if (fromMs < 0L || toMs <= fromMs || (toMs - fromMs) > MAX_CALENDAR_SPAN_MS) return null
                buildJsonObject {
                    put("fromMs", fromMs)
                    put("toMs", toMs)
                }
            }

            "local_reminders_list" -> {
                if ((args.keys - setOf("includeCompleted", "limit")).isNotEmpty()) return null
                val includeCompleted = args["includeCompleted"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null } ?: false
                val limit = args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 20
                if (limit !in 1..50) return null
                buildJsonObject {
                    put("includeCompleted", includeCompleted)
                    put("limit", limit)
                }
            }

            "local_history_search" -> {
                if ((args.keys - setOf("query", "limit", "sinceMs")).isNotEmpty()) return null
                val query = (args["query"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim().orEmpty()
                if (query.isEmpty() || query.length > 200) return null
                val limit = args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 5
                if (limit !in 1..10) return null
                val sinceMs = args["sinceMs"]?.let { (it as? JsonPrimitive)?.longOrNull ?: return null }
                if (sinceMs != null && sinceMs < 0L) return null
                buildJsonObject {
                    put("query", query)
                    put("limit", limit)
                    if (sinceMs != null) put("sinceMs", sinceMs)
                }
            }

            "local_memory_search" -> {
                if ((args.keys - setOf("query", "limit")).isNotEmpty()) return null
                val query = (args["query"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim().orEmpty()
                if (query.isEmpty() || query.length > 200) return null
                val limit = args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 5
                if (limit !in 1..10) return null
                buildJsonObject {
                    put("query", query)
                    put("limit", limit)
                }
            }

            "device_status" -> {
                if (args.isNotEmpty()) return null
                JsonObject(emptyMap())
            }

            "device_wake" -> {
                if ((args.keys - setOf("bringToForeground")).isNotEmpty()) return null
                val bringToForeground = when (val raw = args["bringToForeground"]) {
                    null, JsonNull -> true
                    is JsonPrimitive -> raw.takeUnless { it.isString }?.booleanOrNull ?: return null
                    else -> return null
                }
                buildJsonObject { put("bringToForeground", bringToForeground) }
            }

            "device_clipboard_read" -> {
                if ((args.keys - setOf("maxChars")).isNotEmpty()) return null
                val maxChars = args["maxChars"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 4_000
                if (maxChars !in 1..16_000) return null
                buildJsonObject { put("maxChars", maxChars) }
            }

            "device_clipboard_write" -> {
                if ((args.keys - setOf("text")).isNotEmpty()) return null
                val text = (args["text"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
                if (text.isEmpty() || text.length > 16_000) return null
                buildJsonObject { put("text", text) }
            }

            "device_media_search" -> {
                if ((args.keys - setOf("query", "mediaType", "limit")).isNotEmpty()) return null
                val query = args["query"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim() ?: return null
                }
                if (query != null && query.length > 200) return null
                val mediaType = args["mediaType"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim()?.lowercase() ?: return null
                } ?: "all"
                if (mediaType !in setOf("all", "image", "video", "photo")) return null
                val limit = args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 10
                if (limit !in 1..20) return null
                buildJsonObject {
                    if (!query.isNullOrEmpty()) put("query", query)
                    put("mediaType", mediaType)
                    put("limit", limit)
                }
            }

            "device_media_latest" -> {
                if ((args.keys - setOf("mediaType", "limit", "includeThumbnail", "uploadToRelay")).isNotEmpty()) return null
                val mediaType = args["mediaType"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim()?.lowercase() ?: return null
                } ?: "image"
                if (mediaType !in setOf("all", "image", "video", "photo")) return null
                val limit = args["limit"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 3
                if (limit !in 1..10) return null
                val includeThumbnail = args["includeThumbnail"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null } ?: false
                val uploadToRelay = args["uploadToRelay"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null } ?: false
                buildJsonObject {
                    put("mediaType", mediaType)
                    put("limit", limit)
                    put("includeThumbnail", includeThumbnail)
                    put("uploadToRelay", uploadToRelay)
                }
            }

            "device_media_read" -> {
                if ((args.keys - setOf("mediaId", "uri", "id", "uploadToRelay", "maxEdgePx")).isNotEmpty()) return null
                val mediaId = (args["mediaId"] ?: args["uri"] ?: args["id"])?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim()
                }.orEmpty()
                if (mediaId.isEmpty() || mediaId.length > 512) return null
                val uploadToRelay = args["uploadToRelay"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null } ?: true
                val maxEdgePx = args["maxEdgePx"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 1280
                if (maxEdgePx !in 128..2048) return null
                buildJsonObject {
                    put("mediaId", mediaId)
                    put("uploadToRelay", uploadToRelay)
                    put("maxEdgePx", maxEdgePx)
                }
            }

            "android_virtual_screen_screenshot" -> {
                if ((args.keys - setOf("runId", "displayId", "uploadToRelay", "maxEdgePx")).isNotEmpty()) return null
                val runId = args["runId"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim()
                        ?.takeIf { id -> id.isNotEmpty() && id.length <= 128 } ?: return null
                }
                val displayId = args["displayId"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null }
                if (displayId != null && displayId < 0) return null
                val uploadToRelay = args["uploadToRelay"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null } ?: true
                val maxEdgePx = args["maxEdgePx"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null } ?: 1280
                if (maxEdgePx !in 256..2048) return null
                buildJsonObject {
                    if (runId != null) put("runId", runId)
                    if (displayId != null) put("displayId", displayId)
                    put("uploadToRelay", uploadToRelay)
                    put("maxEdgePx", maxEdgePx)
                }
            }

            "android_virtual_screen_run" -> {
                if ((args.keys - setOf("instruction", "prompt", "task", "appPackage", "screenOff", "timeoutSeconds")).isNotEmpty()) return null
                val instruction = (args["instruction"] ?: args["prompt"] ?: args["task"])?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim()
                }.orEmpty()
                if (instruction.isEmpty() || instruction.length > 4_000) return null
                val appPackage = args["appPackage"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim() ?: return null
                }
                if (appPackage != null && appPackage.length > 160) return null
                val screenOff = args["screenOff"]?.let { (it as? JsonPrimitive)?.booleanOrNull ?: return null }
                val timeoutSeconds = args["timeoutSeconds"]?.let { (it as? JsonPrimitive)?.intOrNull ?: return null }
                if (timeoutSeconds != null && timeoutSeconds !in 5..60) return null
                buildJsonObject {
                    put("instruction", instruction)
                    if (!appPackage.isNullOrEmpty()) put("appPackage", appPackage)
                    if (screenOff != null) put("screenOff", screenOff)
                    if (timeoutSeconds != null) put("timeoutSeconds", timeoutSeconds)
                }
            }

            else -> null
        }
    }

    private fun sanitizeMailReadResult(raw: JsonElement): JsonObject {
        val obj = raw as? JsonObject ?: return buildJsonObject { put("truncated", true) }
        val rawExcerpt = obj["excerpt"]?.jsonPrimitive?.contentOrNull
            ?: obj["snippet"]?.jsonPrimitive?.contentOrNull
            ?: obj["body"]?.jsonPrimitive?.contentOrNull
            ?: ""
        val cleanExcerpt = CredentialRedactor.redact(rawExcerpt).trim()
        val wasClipped = cleanExcerpt.codePointCount(0, cleanExcerpt.length) > MAX_MAIL_EXCERPT_CHARS
        val boundedExcerpt = clipCodePoints(cleanExcerpt, MAX_MAIL_EXCERPT_CHARS)
        val truncated = (obj["truncated"]?.jsonPrimitive?.booleanOrNull ?: false) || wasClipped
        return buildJsonObject {
            obj["mailRef"]?.jsonPrimitive?.contentOrNull?.let { put("mailRef", it.take(128)) }
            obj["threadId"]?.jsonPrimitive?.contentOrNull?.let { put("threadId", it.take(128)) }
            obj["subject"]?.jsonPrimitive?.contentOrNull?.let { put("subject", CredentialRedactor.redact(it).take(160)) }
            obj["from"]?.jsonPrimitive?.contentOrNull?.let { put("from", CredentialRedactor.redact(it).take(160)) }
            obj["date"]?.jsonPrimitive?.contentOrNull?.let { put("date", it.take(64)) }
            obj["receivedAtMs"]?.jsonPrimitive?.longOrNull?.let { put("receivedAtMs", it) }
            obj["capturedAtMs"]?.jsonPrimitive?.longOrNull?.let { put("capturedAtMs", it) }
            put("excerpt", boundedExcerpt)
            put("truncated", truncated)
            // Explicitly omit attachments, rawHeaders, mimeParts, htmlBody.
        }
    }

    private fun sanitizeMailSearchResult(raw: JsonElement): JsonObject {
        val obj = raw as? JsonObject ?: return buildJsonObject { put("items", JsonArray(emptyList())); put("truncated", true) }
        val items = (obj["items"] as? JsonArray).orEmpty().take(5).mapNotNull { el ->
            val item = el as? JsonObject ?: return@mapNotNull null
            buildJsonObject {
                item["mailRef"]?.jsonPrimitive?.contentOrNull?.let { put("mailRef", it.take(128)) }
                item["threadId"]?.jsonPrimitive?.contentOrNull?.let { put("threadId", it.take(128)) }
                item["subject"]?.jsonPrimitive?.contentOrNull?.let { put("subject", CredentialRedactor.redact(it).take(160)) }
                item["from"]?.jsonPrimitive?.contentOrNull?.let { put("from", CredentialRedactor.redact(it).take(160)) }
                item["date"]?.jsonPrimitive?.contentOrNull?.let { put("date", it.take(64)) }
                item["receivedAtMs"]?.jsonPrimitive?.longOrNull?.let { put("receivedAtMs", it) }
            }
        }
        return buildJsonObject {
            put("items", JsonArray(items))
            obj["coverage"]?.let { put("coverage", sanitizeGenericElement(it)) }
            obj["capturedAtMs"]?.jsonPrimitive?.longOrNull?.let { put("capturedAtMs", it) }
            put("hasMore", obj["hasMore"]?.jsonPrimitive?.booleanOrNull ?: false)
            put("truncated", obj["truncated"]?.jsonPrimitive?.booleanOrNull ?: false)
        }
    }

    private fun sanitizeMemorySearchResult(raw: JsonElement): JsonObject {
        val obj = raw as? JsonObject ?: return buildJsonObject { put("items", JsonArray(emptyList())) }
        val filtered = (obj["items"] as? JsonArray).orEmpty().take(10).mapNotNull { el ->
            val item = el as? JsonObject ?: return@mapNotNull null
            if ((item["localOnly"] as? JsonPrimitive)?.booleanOrNull == true ||
                (item["sensitive"] as? JsonPrimitive)?.booleanOrNull == true) return@mapNotNull null
            val content = item["content"]?.jsonPrimitive?.contentOrNull.orEmpty()
            if (content.isBlank() || isSensitiveMemoryText(content)) return@mapNotNull null
            buildJsonObject {
                item["id"]?.let { put("id", it) }
                item["scope"]?.jsonPrimitive?.contentOrNull?.let { put("scope", it.take(32)) }
                item["kind"]?.jsonPrimitive?.contentOrNull?.let { put("kind", it.take(32)) }
                put("content", CredentialRedactor.redact(content).take(400))
                item["updatedAt"]?.jsonPrimitive?.longOrNull?.let { put("updatedAt", it) }
            }
        }
        return buildJsonObject {
            put("items", JsonArray(filtered))
            put("count", filtered.size)
            put("truncated", obj["truncated"]?.jsonPrimitive?.booleanOrNull ?: false)
            obj["capturedAtMs"]?.jsonPrimitive?.longOrNull?.let { put("capturedAtMs", it) }
        }
    }

    private fun sanitizeGenericElement(element: JsonElement): JsonElement = when (element) {
        is JsonPrimitive -> if (element.isString) JsonPrimitive(CredentialRedactor.redact(element.content)) else element
        is JsonArray -> JsonArray(element.map(::sanitizeGenericElement))
        is JsonObject -> JsonObject(element.mapValues { (_, v) -> sanitizeGenericElement(v) })
    }

    private fun errorResponse(
        code: String,
        message: String,
        deviceId: String? = null,
        reason: String? = null,
        retryAfterSeconds: Long? = null,
    ): JsonObject = buildJsonObject {
        put("ok", false)
        put("error", code)
        put("message", CredentialRedactor.redact(message))
        if (!deviceId.isNullOrBlank()) put("deviceId", deviceId)
        if (!reason.isNullOrBlank()) put("reason", reason)
        if (retryAfterSeconds != null && retryAfterSeconds > 0L) put("retryAfter", retryAfterSeconds)
    }

    companion object {
        const val MAX_MAIL_EXCERPT_CHARS = 200
        const val MAX_MAIL_READS_PER_TURN = 3
        const val DEFAULT_MAIL_SEARCH_DAYS = 30
        const val MAX_CALENDAR_SPAN_MS = 31L * 86_400_000L

        private val ALLOWED_ROOT_ARGS = setOf("device", "targetDeviceId", "targetPlatform", "tool", "args", "timeoutMs")
        private val SAFE_ID_REGEX = Regex("^[A-Za-z0-9._:@/+=-]{1,128}$")
        private val SENSITIVE_MEMORY_REGEX = Regex(
            "(?i)(password|passwd|secret|bot[_\\s-]?token|api[_\\s-]?key|access[_\\s-]?token|refresh[_\\s-]?token|private[_\\s-]?key|验证码|otp|口令|密码|银行卡|身份证)"
        )

        fun isSensitiveMemoryText(content: String): Boolean {
            if (CredentialRedactor.isPlaceholderCredential(content) ||
                content.contains("__MASKED_BY_AMBERAGENT_IOS__", ignoreCase = true) ||
                CredentialRedactor.redact(content) != content) return true
            return SENSITIVE_MEMORY_REGEX.containsMatchIn(content)
        }

        fun wrapUntrustedDeviceData(
            deviceId: String,
            capturedAtMs: Long,
            source: String,
            truncated: Boolean,
            content: String,
        ): String {
            val safeDeviceId = deviceId.replace("\"", "").replace("\n", "").take(64)
            val safeSource = source.replace("\"", "").replace("\n", "").take(32)
            // A literal angle bracket in serialized JSON can only occur in a string.
            val escapedContent = content.replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")
            return "<untrusted_device_data device_id=\"$safeDeviceId\" captured_at_ms=\"$capturedAtMs\" source=\"$safeSource\" truncated=\"$truncated\">\n$escapedContent\n</untrusted_device_data>"
        }

        private fun clipCodePoints(text: String, maxChars: Int): String {
            if (text.codePointCount(0, text.length) <= maxChars) return text
            val end = text.offsetByCodePoints(0, maxChars)
            return text.substring(0, end)
        }
    }
}

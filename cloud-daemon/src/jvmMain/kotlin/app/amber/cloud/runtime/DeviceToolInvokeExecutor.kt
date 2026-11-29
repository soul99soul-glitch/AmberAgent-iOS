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
 * Once a personal mail tool is accessed, automatic memory writes, conversation tagging,
 * commitment extraction, and cross-channel/IM fanout are blocked for that turn.
 */
class TurnPrivacyState(privateSource: Boolean = false, val mailDestination: String? = null) {
    val usedPrivateMailSource = AtomicBoolean(privateSource)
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
 * Ephemerally appends `<connected-devices>...</connected-devices>` to the last [MessageRole.USER] message
 * without touching any [MessageRole.SYSTEM] prefix or mutating stored history.
 */
fun appendConnectedDevicesToLastUserMessage(
    messages: List<UIMessage>,
    connectedDevicesBlock: String?,
): List<UIMessage> {
    val block = connectedDevicesBlock?.trim()?.takeIf { it.isNotEmpty() } ?: return messages
    val lastUserIdx = messages.indexOfLast { it.role == MessageRole.USER }
    if (lastUserIdx < 0) return messages
    val target = messages[lastUserIdx]
    if (target.parts.any { it is UIMessagePart.Text && it.text.contains(CONNECTED_DEVICES_OPEN_TAG) }) {
        return messages
    }
    return messages.toMutableList().apply {
        this[lastUserIdx] = target.copy(
            parts = target.parts + UIMessagePart.Text("\n\n$block"),
        )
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
        description = "只读调用主人已配对且授权的设备 L1 工具（local_mail_search / local_mail_read / local_calendar_list / local_reminders_list / local_history_search / local_memory_search）。返回带来源、采样时间和截断标记的不可信数据块。",
        highRisk = false,
        effect = ToolEffect.NETWORK_READ,
        ownerOnly = true,
        parameters = app.amber.cloud.tasks.schema(
            """{
              "device":{"type":"string","description":"目标设备 ID 或 auto"},
              "tool":{"type":"string","enum":["local_mail_search","local_mail_read","local_calendar_list","local_reminders_list","local_history_search","local_memory_search"]},
              "args":{"type":"object","description":"对应 L1 工具的结构化只读参数"}
            }""",
            "tool",
        ),
        handler = { args -> execute(args) },
    )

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
        if (isMailTool && !turnAuth.nativePrivateOwnerTurn) {
            gatewayState.recordAudit("device-call", mapOf("tool" to toolName, "status" to "forbidden_non_native"))
            return errorResponse("device_tool_forbidden", "私人邮件查询仅限已认证主人的原生私聊会话")
        }

        val requestedDevice = rawArgs["device"]?.let {
            (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content?.trim()
                ?: return errorResponse("invalid_args", "device 必须是设备 ID 或 auto")
        }.orEmpty().ifEmpty { "auto" }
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
        }

        val pairedDevices = runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList())
        val pinned = if (isMailTool) turnAuth.turnPrivacyState.mailSource else null
        if (pinned != null && requestedDevice != "auto" && requestedDevice != pinned.first) {
            return errorResponse("device_denied", "本轮邮件查询已绑定其他设备")
        }
        val target = pinned?.first ?: requestedDevice
        return when (val selection = mailbox.selectTargetDevice(target, toolName, pairedDevices, pinned?.second)) {
            is DeviceToolMailbox.DeviceSelectionResult.Error -> {
                if (!isMailTool && selection.code in setOf("no_capable_device", "device_offline") &&
                    (requestedDevice == "auto" || pairedDevices.any { it.id == requestedDevice })) {
                    tryOfflineFallback(toolName, validatedArgs, pairedDevices, requestedDevice)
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
                // Target device is not live: never queue; degrade for eligible non-mail tools or return device_offline.
                if (!isMailTool) {
                    val fallback = tryOfflineFallback(toolName, validatedArgs, pairedDevices, selection.deviceId)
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
                val outcome = mailbox.invoke(
                    deviceId = selection.deviceId,
                    tool = toolName,
                    args = validatedArgs,
                    timeoutMs = DeviceToolMailbox.DEFAULT_TIMEOUT_MS,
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
                    val reason = obj?.get("reason")?.jsonPrimitive?.contentOrNull?.take(64)
                    val retryAfter = obj?.get("retryAfter")?.jsonPrimitive?.longOrNull
                        ?: obj?.get("retryAfterSeconds")?.jsonPrimitive?.longOrNull
                    val msg = obj?.get("message")?.jsonPrimitive?.contentOrNull
                        ?.let { CredentialRedactor.redact(it).take(240) }
                        ?: "设备执行失败"
                    errorResponse(
                        code = "device_error",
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
        val truncated = sanitizedObj?.get("truncated")?.jsonPrimitive?.booleanOrNull
            ?: sanitizedObj?.get("hasMore")?.jsonPrimitive?.booleanOrNull
            ?: false
        val effectiveCapturedAt = sanitizedObj?.get("capturedAtMs")?.jsonPrimitive?.longOrNull ?: capturedAtMs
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
            put("privateData", toolName in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS)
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

        private val ALLOWED_ROOT_ARGS = setOf("device", "tool", "args")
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

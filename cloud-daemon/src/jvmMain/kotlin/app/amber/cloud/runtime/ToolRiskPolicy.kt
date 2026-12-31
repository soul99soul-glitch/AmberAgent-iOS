package app.amber.cloud.runtime

import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * Static L1/L2/L3 risk tier (deliberately static, never auto-learned):
 * - L1: read-only probes, auto-allowed
 * - L2: reversible writes, executed with post-write notification & undo/artifact summary
 * - L3: irreversible or external side-effect writes, requires explicit confirmation
 */
@Serializable
enum class ToolRiskLevel(val wireName: String) {
    L1("L1"),
    L2("L2"),
    L3("L3"),
}

@Serializable
data class ToolApprovalPreview(
    val riskLevel: String,
    val targetDevice: String,
    val targetSummary: String? = null,
    val diffPreview: String? = null,
    val requiresLocalApproval: Boolean,
)

object ToolRiskPolicy {
    const val DIFF_PREVIEW_LIMIT = 400
    const val TARGET_SUMMARY_LIMIT = 140

    val P3_PERSONAL_MAIL_TOOLS = setOf(
        "local_mail_search",
        "local_mail_read",
        "local_mail_delta",
    )

    val P3_PRIVATE_HISTORY_TOOLS = setOf(
        "local_history_search",
    )

    val P3_PRIVATE_DATA_TOOLS = P3_PERSONAL_MAIL_TOOLS + P3_PRIVATE_HISTORY_TOOLS

    val P3_VIRTUAL_SCREEN_TOOLS = setOf(
        "android_virtual_screen_screenshot",
        "android_virtual_screen_run",
    )

    val P3_CROSS_DEVICE_SCREEN_TOOLS = setOf(
        "screen.snapshot",
        "screen.record",
    )

    const val VIDEO_WATCH_TOOL = "video.watch"
    val P3_MAC_DELEGATED_TOOLS = setOf(
        VIDEO_WATCH_TOOL,
        "mac_run_task",
        "mac_open_url",
        "mac_schedule_control",
    )

    val P3_WAVE1_CROSS_DEVICE_TOOLS = setOf(
        "device_status",
        "device_wake",
        "device_clipboard_read",
        "device_clipboard_write",
        "device_media_search",
        "device_media_latest",
        "device_media_read",
    ) + P3_VIRTUAL_SCREEN_TOOLS

    val P3_HEALTH_TOOLS = setOf(
        "health_summary_read",
        "health_detail_read",
    )

    private const val MINIAPP_WRITE = "miniapp_data_write"
    val P3_MINIAPP_TOOLS = setOf("miniapp_list", "miniapp_read", MINIAPP_WRITE)

    val P3_DEVICE_L1_TOOLS = P3_PERSONAL_MAIL_TOOLS + setOf(
        "local_calendar_list",
        "local_reminders_list",
        "local_history_search",
        "local_memory_search",
    ) + P3_WAVE1_CROSS_DEVICE_TOOLS + P3_HEALTH_TOOLS + (P3_MINIAPP_TOOLS - MINIAPP_WRITE)

    const val BLOCK_RUN = "block_run"
    val P3_CLIENT_CALLABLE_TOOLS = P3_DEVICE_L1_TOOLS + BLOCK_RUN + P3_MINIAPP_TOOLS +
        P3_CROSS_DEVICE_SCREEN_TOOLS +
        P3_MAC_DELEGATED_TOOLS

    val L1_READ_ONLY_TOOLS = setOf(
        "history_search",
        "history_fetch",
        "workspace_file_list",
        "workspace_file_read",
        "workspace_file_search",
        "host_info",
        "runtime_info",
        "device_context_read",
        "device_tool_invoke",
        "device_list",
        "device_call",
        "process_wait",
        "task_finish",
        "web_search",
        "http_get",
        "agent_soul_get",
        "plugin_list",
        "tools_list",
        "tool_search",
        "schedule_list",
        "proactive_monitor_list",
        "proactive_webhook_list",
        "proactive_wakeup_list",
    ) + P3_DEVICE_L1_TOOLS

    val scheduleWriteTools = setOf("schedule_create", "schedule_update")
    val L2_REVERSIBLE_WRITE_TOOLS = scheduleWriteTools + setOf(
        "workspace_file_write",
        "workspace_file_edit",
        "memory_write",
        "agent_soul_update",
        "process_run",
        "process_stop",
        "proactive_monitor_create",
        "proactive_monitor_update",
        "proactive_monitor_delete",
        "proactive_webhook_create",
        "proactive_webhook_delete",
        "proactive_wakeup_create",
        "schedule_self_wakeup",
        "proactive_wakeup_cancel",
    )

    val L3_IRREVERSIBLE_OR_EXTERNAL_TOOLS = CloudToolRegistry.BUILTIN_HIGH_RISK_NAMES + setOf(
        "plugin_install",
    )

    /**
     * Static risk classification for P3 remote device tools.
     * Unknown or non-L1 tools always fail closed to L3 and are rejected for remote execution.
     */
    fun classifyDeviceTool(deviceToolName: String): ToolRiskLevel {
        val normalized = deviceToolName.trim()
        return if (normalized in P3_DEVICE_L1_TOOLS) ToolRiskLevel.L1 else ToolRiskLevel.L3
    }

    // Both remote block execution and mini-app writes require the same one-time approval.
    fun isBlockCall(toolName: String, args: JsonObject): Boolean =
        toolName == "device_call" && (args["tool"] as? JsonPrimitive)?.content?.trim() in setOf(BLOCK_RUN, MINIAPP_WRITE)

    val controlTools = setOf("memory_tool", "app_config", "data_manage")

    fun isRoutineScheduleWrite(name: String, args: JsonObject): Boolean =
        name in scheduleWriteTools || (name == "data_manage" &&
            args.text("domain")?.trim() in setOf("schedule", "cron") &&
            args.text("action")?.trim() in setOf("create", "update", "enable", "disable", "run_now", "delete"))

    private val destructiveDataActions = setOf(
        "note" to "clear", "todo" to "clear_completed", "device" to "unpair", "device" to "revoke",
        "conversation" to "delete", "artifact" to "delete", "miniapp" to "delete",
    )
    private val connectionKeys = setOf(
        "api_key", "apiKey", "base_url", "baseUrl", "chat_completions_path", "authMode", "customHeaders",
        "customBodies", "credentials", "token", "secret", "password", "private_key", "passphrase",
    )

    private fun sensitiveConfig(domain: String?, args: JsonObject): Boolean {
        fun sensitive(key: String, value: JsonElement?): Boolean {
            if (key in connectionKeys || (key == "execJavaScriptEnabled" && value == JsonPrimitive(true))) return true
            if (domain in setOf("cloud", "providers") &&
                key in setOf("provider", "endpoint", "url", "geminiDecisionsEndpoint")) return true
            if (domain != "permissions" && domain != "execution") return false
            return when (key) {
                "smartRiskReview" -> value == JsonPrimitive(false)
                "autoApprovalGate" -> value == JsonPrimitive("off") || value == JsonPrimitive("shadow")
                "mode", "trustProfile" -> value == JsonPrimitive("dailyAuto") || value == JsonPrimitive("fullAutonomy")
                else -> value == JsonPrimitive(true)
            }
        }
        return args.text("key")?.let { sensitive(it, args["value"]) } == true ||
            (args["values"] as? JsonObject)?.any { (key, value) -> sensitive(key, value) } == true
    }

    private fun controlRisk(name: String, args: JsonObject): ToolRiskLevel {
        val domain = args.text("domain")?.trim()?.lowercase()
        val action = args.text("action")?.trim()?.lowercase()
        if (action in setOf("get", "list", "list_domains", "read", "search", "status", "sync_status",
                "wiki_read", "wiki_search", "wiki_history")) return ToolRiskLevel.L1
        val confirm = when (name) {
            "memory_tool" -> action == "clear" || action == "purge"
            "data_manage" -> (domain to action) in destructiveDataActions ||
                action in setOf("logout", "unlink", "unbind", "purge")
            "app_config" -> action == "delete" || domain == "ssh_hosts" || sensitiveConfig(domain, args)
            else -> false
        }
        return if (confirm) ToolRiskLevel.L3 else ToolRiskLevel.L2
    }

    fun classify(
        toolName: String,
        definition: CloudToolDefinition? = null,
        args: JsonObject = JsonObject(emptyMap()),
    ): ToolRiskLevel {
        if (toolName in controlTools) return controlRisk(toolName, args)
        if (toolName == BLOCK_RUN || isBlockCall(toolName, args)) return ToolRiskLevel.L3
        if (definition?.highRisk == true || toolName in L3_IRREVERSIBLE_OR_EXTERNAL_TOOLS) return ToolRiskLevel.L3
        val declaredRead = definition?.effect == ToolEffect.PURE || definition?.effect == ToolEffect.NETWORK_READ
        if (toolName.startsWith("plugin__")) return if (declaredRead) ToolRiskLevel.L1 else ToolRiskLevel.L3
        if (toolName in L1_READ_ONLY_TOOLS || declaredRead) return ToolRiskLevel.L1
        if (toolName in L2_REVERSIBLE_WRITE_TOOLS || definition?.effect == ToolEffect.TASK_LOCAL) return ToolRiskLevel.L2
        // Unknown tools fail closed to L3.
        return ToolRiskLevel.L3
    }

    fun buildPreview(
        toolName: String,
        definition: CloudToolDefinition? = null,
        args: JsonObject = JsonObject(emptyMap()),
        targetDevice: String? = null,
        cloudExecution: Boolean = false,
    ): ToolApprovalPreview {
        val level = classify(toolName, definition, args)
        val blockTarget = if (isBlockCall(toolName, args)) args.text("deviceId") else null
        val resolvedDevice = (blockTarget ?: targetDevice)?.trim()?.takeIf { it.isNotEmpty() } ?: "cloud-daemon"
        val requiresLocal = level == ToolRiskLevel.L3 && (!cloudExecution || definition == null)
        return ToolApprovalPreview(
            riskLevel = level.wireName,
            targetDevice = resolvedDevice,
            targetSummary = buildTargetSummary(toolName, args),
            diffPreview = buildDiffPreview(toolName, args),
            requiresLocalApproval = requiresLocal,
        )
    }

    fun reversibleWriteNotification(toolName: String, args: JsonObject): String {
        val path = args.text("path")?.trim().orEmpty()
        return when (toolName) {
            "workspace_file_write" -> "已写入可逆文件 ${CredentialRedactor.redact(path.ifBlank { "(未命名)" })}（L2：可通过覆盖写回或恢复上一版撤回）"
            "workspace_file_edit" -> "已编辑可逆文件 ${CredentialRedactor.redact(path.ifBlank { "(未命名)" })}（L2：可反向替换撤回）"
            "memory_write" -> "已更新长期记忆（L2：可修改或删除该条记忆撤回）"
            "agent_soul_update" -> "已更新形象人设（L2：保留历史快照可一键回退）"
            "proactive_monitor_create", "proactive_monitor_update", "proactive_monitor_delete" -> "已更新 Watchtower 静默巡检规则（L2：可随时启停或删除）"
            "proactive_webhook_create", "proactive_webhook_delete" -> "已更新个人签名入站 Webhook 配置（L2：可随时启停或吊销）"
            "schedule_self_wakeup", "proactive_wakeup_create", "proactive_wakeup_cancel" -> "已更新定时提醒唤醒（L2：可随时查看或取消）"
            "data_manage", "memory_tool", "app_config", "schedule_create", "schedule_update" -> "已执行 `$toolName`（L2）"
            else -> "已执行可逆写入 `$toolName`（L2）"
        }
    }

    private fun sanitizeAndTruncate(raw: String?, limit: Int): String? {
        if (raw.isNullOrBlank()) return null
        val safe = CredentialRedactor.redact(raw).trim()
        if (safe.isEmpty()) return null
        return if (safe.length > limit) safe.take(limit - 1) + "…" else safe
    }

    private fun JsonObject.text(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull

    private fun buildTargetSummary(toolName: String, args: JsonObject): String? {
        val path = args.text("path")?.trim()
        val command = args.text("command")?.trim()
        val host = args.text("host")?.trim()
        val raw = when {
            !path.isNullOrEmpty() -> "$toolName: $path"
            !command.isNullOrEmpty() -> "$toolName: ${command.replace(Regex("\\s+"), " ")}"
            !host.isNullOrEmpty() -> "$toolName: $host"
            else -> toolName
        }
        return sanitizeAndTruncate(raw, TARGET_SUMMARY_LIMIT)
    }

    private fun buildDiffPreview(toolName: String, args: JsonObject): String? {
        val oldText = args.text("old")
        val replacement = args.text("replacement")
        val content = args.text("content")
        val command = args.text("command")
        val path = args.text("path")
        val raw = when {
            oldText != null && replacement != null -> "- $oldText\n+ $replacement"
            !content.isNullOrEmpty() -> buildString {
                if (!path.isNullOrBlank()) append("+++ ").append(path).append('\n')
                append(content)
            }
            !command.isNullOrEmpty() -> "$ $command"
            !path.isNullOrEmpty() -> "$toolName $path"
            args.isNotEmpty() -> args.toString()
            else -> null
        }
        return sanitizeAndTruncate(raw, DIFF_PREVIEW_LIMIT)
    }
}

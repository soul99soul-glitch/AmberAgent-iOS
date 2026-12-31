package app.amber.cloud.runtime

import app.amber.ai.core.InputSchema
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.OrchestrationHash
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.cloud.tasks.*
import app.amber.cloud.agents.MAIN_AGENT_ID
import kotlinx.coroutines.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.util.concurrent.ConcurrentHashMap

@Serializable
enum class ExecutionScope {
    MAIN_AGENT,
    SUBAGENT,
    MODEL_COUNCIL,
    JS_SANDBOX,
    RECIPE,
}

@Serializable
enum class ToolEffect {
    PURE,
    NETWORK_READ,
    TASK_LOCAL,
    SIDE_EFFECT,
}

data class CloudToolDefinition(
    val name: String,
    val description: String,
    val highRisk: Boolean,
    val effect: ToolEffect,
    val requiredCapability: String? = null,
    val parameters: InputSchema? = null,
    val taskHandler: (suspend (JsonObject, TaskCallContext) -> JsonElement)? = null,
    val ownerOnly: Boolean = false,
    val allowWorkerOwnerDelegated: Boolean = false,
    val handler: suspend (JsonObject) -> JsonElement = { throw IllegalArgumentException("工具需要已认证任务身份") },
)

/**
 * Runtime capability switches.
 *
 * Enforces Defect #8: default-disabled capabilities (e.g. `js_sandbox`) are checked at the
 * innermost execution gate so recipes, scheduled runs, or nested tool calls cannot bypass them.
 */
class CapabilityConfig(
    initialEnabled: Map<String, Boolean> = emptyMap(),
) {
    private val switches = ConcurrentHashMap<String, Boolean>().apply {
        put("history_tools", true)
        put("network_tools", true)
        put("memory_tools", true)
        put("workspace_files", true)
        put("terminal", true)
        put("ssh_remote", true)
        // Default-disabled capability (Defect #8)
        put("js_sandbox", false)
        putAll(initialEnabled)
    }

    fun isEnabled(capability: String?): Boolean {
        if (capability.isNullOrBlank()) return true
        return switches[capability] == true
    }

    fun setEnabled(capability: String, enabled: Boolean) {
        switches[capability] = enabled
    }

    fun snapshot(): Map<String, Boolean> = switches.toMap()
}

/**
 * Tool Registry and Execution Gate for `amberd`.
 *
 * Enforces:
 * - Defect #4: Rejects placeholder credentials (`<redacted>`, `***`, `••••`, `«已脱敏»`) in tool inputs.
 * - Defect #5: Subagents receive only authorized task-local writes; high-risk and host side effects remain excluded.
 * - Defect #8: Default-disabled capabilities cannot be bypassed via `recipe_run` or nested invocation.
 * - Defect #9: Declared tools strictly match registered, capability-enabled executors.
 */
class CloudToolRegistry(
    val capabilities: CapabilityConfig = CapabilityConfig(),
) {
    internal var confirmControl: (suspend (String, JsonObject, String) -> Boolean)? = null
    internal var blocks: CloudBlocks? = null
    internal var execution: TaskExecutionTools? = null

    internal fun permission(name: String) = when {
        name.startsWith("recipe__") -> "recipe_run"
        name.startsWith("script__") -> "process_run"
        else -> name
    }

    internal fun namedTools(agent: String, allowed: Set<String>): List<Tool> {
        val store = blocks ?: return emptyList()
        return buildList {
            for (kind in listOf("recipe", "script")) {
                if (permission("${kind}__") !in allowed) continue
                if (kind == "script" && (!capabilities.isEnabled("terminal") || execution?.processes?.bridgeSupported != true)) continue
                for (name in store.names(agent, kind)) {
                    val doc = store.read(agent, kind, name) ?: continue
                    val props = doc["inputs"] as? JsonObject ?: JsonObject(emptyMap())
                    add(Tool(name = "${kind}__$name", description = "调用当前 Agent 的 $kind $name",
                        parameters = { InputSchema.Obj(properties = JsonObject(props.mapValues { (_, spec) ->
                            if (spec is JsonObject) spec else buildJsonObject { put("type", spec) }
                        }), required = props.filterValues { it !is JsonObject || "default" !in it }.keys.toList()) },
                        execute = { error("需要已认证任务身份") }))
                }
            }
        }
    }

    private val tools = LinkedHashMap<String, CloudToolDefinition>()

    @Synchronized
    fun register(tool: CloudToolDefinition) {
        tools[tool.name] = tool
    }

    @Synchronized
    fun get(name: String): CloudToolDefinition? = tools[name]

    @Synchronized
    fun registeredToolNames(): Set<String> = tools.keys.toSet()

    @Synchronized
    fun workerDelegatedToolNames(): Set<String> = tools.values
        .filter { it.allowWorkerOwnerDelegated && capabilities.isEnabled(it.requiredCapability) }
        .map { it.name }
        .toSet()

    @Synchronized
    fun isHighRisk(toolName: String): Boolean = riskLevel(toolName) == ToolRiskLevel.L3

    @Synchronized
    fun riskLevel(toolName: String, args: JsonObject = JsonObject(emptyMap())): ToolRiskLevel =
        ToolRiskPolicy.classify(toolName, tools[permission(toolName)], args)

    @Synchronized
    fun approvalPreview(
        toolName: String,
        args: JsonObject = JsonObject(emptyMap()),
        targetDevice: String? = null,
        cloudExecution: Boolean = false,
    ): ToolApprovalPreview = ToolRiskPolicy.buildPreview(toolName, tools[toolName], args, targetDevice, cloudExecution)

    @Synchronized
    fun isWorkerApprovalTool(toolName: String, args: JsonObject = JsonObject(emptyMap())): Boolean {
        if (ToolRiskPolicy.isBlockCall(toolName, args)) return true
        val def = tools[toolName] ?: return false
        if (def.ownerOnly || def.name in EXCLUDED_WORKER_APPROVAL_TOOLS) return false
        return def.highRisk || def.effect == ToolEffect.SIDE_EFFECT
    }

    /**
     * Returns the tools visible to the given [scope].
     *
     * - Defect #5: `SUBAGENT`, `MODEL_COUNCIL`, and `JS_SANDBOX` are physically stripped of all
     *   high-risk and side-effect write tools unless [includeWorkerApprovalTools] is explicitly enabled
     *   for managed Worker approval gating (never including `terminal_exec` or `ownerOnly`).
     * - Defect #9: Only tools that are actually wired in [tools] AND whose [CloudToolDefinition.requiredCapability]
     *   is enabled in [capabilities] are advertised.
     */
    @Synchronized
    fun declaredTools(
        scope: ExecutionScope = ExecutionScope.MAIN_AGENT,
        principal: CloudPrincipal? = null,
        includeWorkerApprovalTools: Boolean = false,
    ): List<Tool> {
        return availableDefinitions(scope, principal, includeWorkerApprovalTools).map { def ->
            val gatedForWorker = scope == ExecutionScope.SUBAGENT && (def.highRisk || def.effect == ToolEffect.SIDE_EFFECT)
            val requiresApproval = def.highRisk || gatedForWorker
            Tool(
                name = def.name,
                description = def.description,
                parameters = { def.parameters },
                needsApproval = requiresApproval,
                allowsAutoApproval = !requiresApproval,
                mandatoryApproval = requiresApproval,
                execute = { args ->
                    val obj = runCatching { args.jsonObject }.getOrDefault(JsonObject(emptyMap()))
                    listOf(UIMessagePart.Text(executeGate(def.name, obj, scope, principal = principal).toString()))
                },
            )
        }
    }

    @Synchronized
    fun availableDefinitions(
        scope: ExecutionScope = ExecutionScope.MAIN_AGENT,
        principal: CloudPrincipal? = null,
        includeWorkerApprovalTools: Boolean = false,
    ): List<CloudToolDefinition> {
        return tools.values.filter { def ->
            if (!capabilities.isEnabled(def.requiredCapability)) return@filter false
            if (def.ownerOnly && !isOwnerAuthorized(def, scope, principal)) return@filter false
            when (scope) {
                ExecutionScope.SUBAGENT -> {
                    (!def.highRisk && def.effect != ToolEffect.SIDE_EFFECT) ||
                        (includeWorkerApprovalTools && def.name !in EXCLUDED_WORKER_APPROVAL_TOOLS)
                }
                ExecutionScope.MODEL_COUNCIL,
                ExecutionScope.JS_SANDBOX,
                -> !def.highRisk && def.effect != ToolEffect.SIDE_EFFECT
                ExecutionScope.MAIN_AGENT,
                ExecutionScope.RECIPE,
                -> true
            }
        }.sortedBy { it.name }
    }

    private fun isOwnerAuthorized(
        def: CloudToolDefinition,
        scope: ExecutionScope,
        principal: CloudPrincipal?,
    ): Boolean {
        if (scope == ExecutionScope.MAIN_AGENT && principal is CloudPrincipal.OwnerUser) {
            return def.name != "schedule_self_wakeup" || principal.channelId == "app"
        }
        // Phase 2 §4.2 (D7): allow cloud Workers to invoke explicitly delegated cross-device tools (e.g. device_call).
        if (def.allowWorkerOwnerDelegated && scope == ExecutionScope.SUBAGENT && principal is CloudPrincipal.Worker) {
            return true
        }
        return false
    }

    data class ApprovalGrant(
        val workItemId: String,
        val toolCallId: String,
        val toolName: String,
        val argsDigest: String,
        val consumeOnce: () -> Boolean,
    )

    /**
     * Innermost execution gate used by direct tool calls, subagents, and `recipe_run`.
     */
    suspend fun executeGate(
        toolName: String,
        args: JsonObject,
        scope: ExecutionScope = ExecutionScope.MAIN_AGENT,
        context: TaskCallContext? = null,
        principal: CloudPrincipal? = null,
        approvalGrant: ApprovalGrant? = null,
        visible: Set<String>? = null,
        conversationId: String? = null,
        autoApproveWrites: Boolean = false,
    ): JsonElement {
        currentCoroutineContext().ensureActive()
        val path = currentCoroutineContext()[BlockPath]?.names.orEmpty()
        val permission = permission(toolName)
        if ((context != null && permission !in context.allowedTools) || (visible != null && permission !in visible))
            return blockError("Agent 未获授该工具，禁止调用")
        if (context != null && principal is CloudPrincipal.Worker && principal.workItemId != context.workItemId)
            return blockError("invalid_worker")
        if (path.isNotEmpty() && toolName in setOf("task_finish", "process_wait", "process_stop", "interrupt_agent",
                "device_context_read", "health_summary_read", "health_detail_read", "device_tool_invoke"))
            return blockError("nested_tool_forbidden")

        // Defect #4: Reject placeholder credentials before computing approval digest or executing
        val placeholderKey = CredentialRedactor.findPlaceholderCredentialKey(args)
        if (placeholderKey != null) {
            throw PlaceholderCredentialException("工具参数 $placeholderKey 包含占位符凭据，已拒绝执行")
        }

        val agent = when {
            principal is CloudPrincipal.Worker && scope == ExecutionScope.SUBAGENT -> context?.agentId
            principal is CloudPrincipal.OwnerUser && scope == ExecutionScope.MAIN_AGENT -> MAIN_AGENT_ID
            else -> null
        }
        val nested: TaskToolCall = context?.nestedCall ?: { name, input ->
            executeGate(name, input, scope, context, principal, visible = visible,
                conversationId = conversationId, autoApproveWrites = autoApproveWrites)
        }
        if (toolName == "recipe_run" && ("tool" in args) == ("name" in args))
            return blockError("recipe_run 需要 tool/args 或 name/inputs", false)
        val legacy = toolName == "recipe_run" && "tool" in args
        val name = if (toolName == "recipe_run" && !legacy) "recipe__" + args.string("name") else toolName
        val composite = name == "recipe_run" || name.startsWith("recipe__") || name.startsWith("script__") ||
            name.startsWith("plugin__") || name == "process_run"
        if (composite) {
            if (name in path) return blockError("cycle_detected")
            if (path.size >= 4) return blockError("depth_exceeded")
        }
        if (toolName == "recipe_run" || permission != toolName) {
            val entry = get(permission) ?: return blockError("capability_disabled")
            if (!capabilities.isEnabled(entry.requiredCapability))
                return blockError("capability_disabled")
            return withContext(BlockPath(path + name)) {
                if (legacy) return@withContext nested(args.string("tool"), args["args"]?.jsonObject ?: JsonObject(emptyMap()))
                if (agent == null) return@withContext blockError("invalid_principal")
                if (!blockName.matches(name.substringAfter("__"))) return@withContext blockError("invalid_name", false)
                val kind = name.substringBefore("__")
                val doc = blocks?.read(agent, kind, name.substringAfter("__")) ?: return@withContext blockError("not_found", false)
                val inputs = if (toolName == "recipe_run") args["inputs"]?.jsonObject ?: JsonObject(emptyMap()) else args
                if (kind == "recipe") runRecipe(doc, inputs, nested)
                else if (context != null && capabilities.isEnabled("terminal"))
                    execution?.runScript(doc, inputs, context.copy(nestedCall = nested)) ?: blockError("bridge_unavailable")
                else blockError("bridge_unavailable")
            }
        }
        val def = get(toolName)
            ?: return buildJsonObject {
                put("ok", false); put("fatal", true)
                put("error", "未注册的工具: $toolName")
            }

        // Defect #8: Check capability switch at the innermost execution point
        if (!capabilities.isEnabled(def.requiredCapability)) {
            return buildJsonObject {
                put("ok", false); put("fatal", true)
                put("error", "能力未启用: ${def.requiredCapability}")
            }
        }

        val turn = currentCoroutineContext()[app.amber.cloud.orchestration.RouterTurnAuthContext]
        val control = toolName in ToolRiskPolicy.controlTools || toolName in ToolRiskPolicy.scheduleWriteTools
        if (turn?.trustedApprovalSurface == false && (def.ownerOnly || control)) {
            return blockError("untrusted_approval_surface", false)
        }
        if (def.ownerOnly && !isOwnerAuthorized(def, scope, principal)) {
            return buildJsonObject {
                put("ok", false); put("fatal", true)
                if (toolName == "device_tool_invoke" || toolName == "device_call" || toolName == "device_list") {
                    put("error", "device_tool_forbidden")
                    put("message", "工具 $toolName 仅限主人授权上下文执行 ($scope)")
                } else {
                    put("error", "工具 $toolName 仅限主人 OwnerUser 上下文执行 ($scope)")
                }
            }
        }

        if (toolName == "memory_write" || toolName == "memory_tool") {
            if (turn?.turnPrivacyState?.usedPrivateDeviceData == true) {
                return buildJsonObject {
                    put("ok", false); put("fatal", true)
                    put("error", "private_source_memory_write_forbidden")
                    put("message", "包含私人设备数据来源的轮次禁止自动写入长期记忆")
                }
            }
        }

        if (control) {
            if (scope != ExecutionScope.MAIN_AGENT || principal !is CloudPrincipal.OwnerUser || path.isNotEmpty() ||
                context != null || (turn != null && (!turn.directPrivateOwnerTurn || turn.isHubIsolated ||
                    turn.turnPrivacyState?.usedPrivateDeviceData == true))) return blockError("control_forbidden")
            val level = riskLevel(toolName, args)
            val routineSchedule = turn?.ownerAuthorized == true && turn.nativePrivateOwnerTurn &&
                ToolRiskPolicy.isRoutineScheduleWrite(toolName, args)
            if (level == ToolRiskLevel.L3 || level == ToolRiskLevel.L2 && !autoApproveWrites && !routineSchedule) {
                val allowed = if (turn != null) {
                    confirmControl?.invoke(toolName, args, turn.conversationId) == true
                } else {
                    approvalGrant != null && approvalGrant.toolName == toolName &&
                        approvalGrant.workItemId == conversationId &&
                        approvalGrant.argsDigest == OrchestrationHash.sha256Hex(args.toString()) &&
                        approvalGrant.consumeOnce()
                }
                if (!allowed) return blockError("approval_required", false)
            }
        }

        val scopedArgs = if (toolName in setOf("history_search", "history_fetch")) {
            val requested = args["conversation_id"]?.jsonPrimitive?.contentOrNull
            val session = context?.sessionId ?: conversationId ?: app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString()
            require(requested == null || requested == session) { "禁止跨会话读取" }
            JsonObject((args - "_work") + buildJsonObject {
                put("conversation_id", session)
                if (context != null) put("_work", context.workItemId)
            })
        } else args

        val remoteBlock = ToolRiskPolicy.isBlockCall(toolName, args)
        // Defect #5: Enforce scope boundary even if a subagent/sandbox fabricates a tool call.
        // The only exception is a one-time foreground-approved grant for authorized SUBAGENT write tools.
        if (
            scope in setOf(ExecutionScope.SUBAGENT, ExecutionScope.MODEL_COUNCIL, ExecutionScope.JS_SANDBOX) &&
            (remoteBlock || def.highRisk || def.effect == ToolEffect.SIDE_EFFECT)
        ) {
            val grantValid = scope == ExecutionScope.SUBAGENT &&
                def.name !in EXCLUDED_WORKER_APPROVAL_TOOLS &&
                (!def.ownerOnly || (remoteBlock && def.allowWorkerOwnerDelegated)) &&
                approvalGrant != null &&
                context != null &&
                approvalGrant.workItemId == context.workItemId &&
                approvalGrant.toolName == toolName &&
                approvalGrant.argsDigest == OrchestrationHash.sha256Hex(scopedArgs.toString()) &&
                approvalGrant.consumeOnce()
            if (!grantValid) {
                return buildJsonObject {
                    put("ok", false); put("fatal", true)
                    put("error", "当前执行域 ($scope) 禁止调用高风险或宿主写工具: $toolName")
                }
            }
        }

        if (path.isNotEmpty() && scope != ExecutionScope.SUBAGENT &&
            (riskLevel(toolName, args) == ToolRiskLevel.L3 || (def.effect == ToolEffect.SIDE_EFFECT && !autoApproveWrites)))
            return blockError("approval_required")
        if (toolName in managementTools) {
            if (agent == null) return blockError("invalid_principal")
            return requireNotNull(blocks).manage(agent, toolName, args,
                context != null && "process_run" in context.allowedTools && capabilities.isEnabled("terminal") &&
                    execution?.processes?.bridgeSupported == true)
        }
        suspend fun invoke(): JsonElement =
            if (context != null && def.taskHandler != null) def.taskHandler.invoke(scopedArgs, context.copy(nestedCall = nested))
            else def.handler(scopedArgs)
        return if (composite) withContext(BlockPath(path + name)) { invoke() } else invoke()
    }

    companion object {
        val BUILTIN_HIGH_RISK_NAMES = setOf(
            "terminal_exec",
            "workspace_artifact_delete",
            "mcp_call_tool",
            "interrupt_agent",
            "ssh_profile_create",
            "ssh_profile_update",
            "ssh_profile_delete",
        )
        val EXCLUDED_WORKER_APPROVAL_TOOLS = setOf(
            "terminal_exec",
            "mcp_call_tool",
            "interrupt_agent",
            "ssh_profile_create",
            "ssh_profile_update",
            "ssh_profile_delete",
        )
    }
}

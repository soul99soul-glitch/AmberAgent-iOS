package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.*
import app.amber.cloud.gateway.*
import app.amber.cloud.runtime.*
import java.nio.file.Files
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import kotlin.test.*

class CloudControlGateTest {
    @Test fun revokedNativeOwnerCannotUseManagementToolsAndMemorySwitchIsShared() = runBlocking {
        val dir = Files.createTempDirectory("revoked-router").toFile()
        var advertised = emptySet<String>()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, tools ->
            advertised = tools.map { it.name }.toSet()
            UIMessage.assistant("ok")
        }, masterSecretOverride = "control-test")
        try {
            val state = kernel.gatewayState
            val paired = state.pairDevice(state.issuePairingTicket(), "macos", "Mac") as CloudGatewayState.PairResult.Success
            val id = paired.deviceId
            val primary = PRIMARY_CONVERSATION_ID.toString()
            val msg = DialogueInput("m", id, "request", "message", "整理", "personal", conversationId = primary)
            val event = RouterTriggerEvent("e", "user_message", primary, "app", "owner", senderId = id,
                summaryText = msg.text, createdAtMs = 1, sourceMessageId = "native:m")
            val turn = RouterTurnInput(listOf(event), emptyList(), listOf("native:m"), msg.text, nativeOwnerInput = msg)
            val owner = CloudPrincipal.OwnerUser(id, "app")
            val registry = kernel.router.routerTools
            kernel.router.brain.decide(turn)
            assertTrue("app_config" in advertised && "agent_soul_update" in advertised)
            assertEquals(ToolEffect.SIDE_EFFECT, registry.get("agent_soul_update")?.effect)
            val read = buildJsonObject { put("action", "list") }
            val get = buildJsonObject { put("action", "get"); put("domain", "extensions") }
            val fields = registry.executeGate("app_config", get, principal = owner).jsonObject.getValue("writable").jsonArray
            assertTrue(JsonPrimitive("memory_tools") in fields)
            kernel.toolRegistry.capabilities.setEnabled("memory_tools", false)
            assertTrue(registry.declaredTools(principal = owner).none { it.name == "memory_tool" })
            assertEquals(JsonPrimitive(false), registry.executeGate("memory_tool", read, principal = owner).jsonObject["ok"])
            kernel.toolRegistry.capabilities.setEnabled("memory_tools", true)
            assertTrue(registry.declaredTools(principal = owner).any { it.name == "memory_tool" })
            state.revokeApprovalSurface(id)
            kernel.router.brain.decide(turn)
            val protected = registry.availableDefinitions(principal = owner).filter { it.ownerOnly }.map { it.name }
            assertTrue("agent_soul_update" in protected)
            for (family in listOf("monitor", "webhook", "wakeup")) {
                assertTrue(protected.any { it.startsWith("proactive_${family}_") }, family)
            }
            withContext(RouterTurnAuthContext(true, primary, trustedApprovalSurface = false)) {
                for (name in protected + ToolRiskPolicy.controlTools) {
                    assertFalse(name in advertised, name)
                    val result = registry.executeGate(name, read, principal = owner, autoApproveWrites = true)
                    assertEquals(JsonPrimitive("untrusted_approval_surface"), result.jsonObject["error"], name)
                }
            }
        } finally {
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.supertagStore.close()
            kernel.orchestrationStore.close()
            kernel.gatewayState.close()
            dir.deleteRecursively()
        }
        Unit
    }

    @Test fun controlWritesOnlyEscalateForSensitiveChanges() {
        fun check(name: String, domain: String, action: String, expected: ToolRiskLevel) {
            val args = buildJsonObject { put("domain", domain); put("action", action) }
            assertEquals(expected, ToolRiskPolicy.classify(name, args = args), "$name $args")
        }
        for (action in listOf("clear", "purge")) check("memory_tool", "", action, ToolRiskLevel.L3)
        for (action in listOf("edit", "delete", "remove", "export")) check("memory_tool", "", action, ToolRiskLevel.L2)
        for ((domain, action) in listOf("device" to "unpair", "device" to "revoke", "todo" to "clear_completed",
            "note" to "clear", "conversation" to "delete", "artifact" to "delete", "miniapp" to "delete",
            "device" to "logout", "device" to "unlink", "device" to "unbind", "note" to "purge"))
            check("data_manage", domain, action, ToolRiskLevel.L3)
        for ((domain, action) in listOf("storyline" to "resume", "storyline" to "unmute", "artifact" to "export",
            "recipe" to "update", "recipe" to "enable", "recipe" to "rollback", "bot" to "delete",
            "todo" to "delete", "note" to "delete", "schedule" to "delete", "bot" to "remove"))
            check("data_manage", domain, action, ToolRiskLevel.L2)
        for (domain in listOf("memory", "proactive", "notifications", "extensions", "rules_automation", "sync",
            "cloud", "providers")) check("app_config", domain, "set", ToolRiskLevel.L2)
        check("app_config", "settings", "delete", ToolRiskLevel.L3)
        check("app_config", "ssh_hosts", "set", ToolRiskLevel.L3)
        check("app_config", "ssh_hosts", "get", ToolRiskLevel.L1)
        fun config(domain: String, key: String, value: JsonPrimitive, expected: ToolRiskLevel) {
            for (batch in listOf(true, false)) {
                val args = buildJsonObject {
                    put("domain", domain); put("action", "set")
                    if (batch) putJsonObject("values") { put(key, value) }
                    else { put("key", key); put("value", value) }
                }
                assertEquals(expected, ToolRiskPolicy.classify("app_config", args = args), args.toString())
            }
        }
        for (key in listOf("api_key", "apiKey", "base_url", "baseUrl", "chat_completions_path", "authMode",
            "customHeaders", "customBodies", "credentials", "token", "secret", "password", "private_key", "passphrase"))
            config("settings", key, JsonPrimitive(""), ToolRiskLevel.L3)
        for (key in listOf("provider", "url", "endpoint")) config("cloud", key, JsonPrimitive("new"), ToolRiskLevel.L3)
        for (enabled in listOf(true, false)) {
            val risk = if (enabled) ToolRiskLevel.L3 else ToolRiskLevel.L2
            config("settings", "execJavaScriptEnabled", JsonPrimitive(enabled), risk)
            for (domain in listOf("permissions", "execution")) {
                config(domain, "autoApproveHighRisk", JsonPrimitive(enabled), risk)
                config(domain, "workerApprovals", JsonPrimitive(enabled), risk)
                config(domain, "smartRiskReview", JsonPrimitive(!enabled), risk)
                config(domain, "mode", JsonPrimitive(if (enabled) "fullAutonomy" else "cautious"), risk)
            }
        }
        for (name in listOf("terminal_exec", "workspace_artifact_delete", "mcp_call_tool", "interrupt_agent",
            "plugin_install", "ssh_profile_create", "ssh_profile_update", "ssh_profile_delete", "block_run"))
            assertEquals(ToolRiskLevel.L3, ToolRiskPolicy.classify(name), name)
    }

    @Test fun routineSchedulesRequireNativeOwnerForTheExemption() = runBlocking {
        val registry = CloudToolRegistry()
        val owner = CloudPrincipal.OwnerUser("owner", "app")
        for (name in listOf("schedule_create", "schedule_update", "data_manage")) {
            registry.register(CloudToolDefinition(name, name, false, ToolEffect.SIDE_EFFECT, ownerOnly = true) {
                buildJsonObject { put("ok", true) }
            })
            for (domain in listOf("schedule", "cron")) {
                for (action in listOf("create", "update", "enable", "disable", "run_now", "delete")) {
                    val args = buildJsonObject { put("domain", domain); put("action", action) }
                    assertEquals(ToolRiskLevel.L2, registry.riskLevel(name, args))
                    withContext(RouterTurnAuthContext(true, "primary")) {
                        assertEquals(JsonPrimitive(true), registry.executeGate(name, args, principal = owner).jsonObject["ok"])
                        assertEquals(JsonPrimitive(false), registry.executeGate(name, args).jsonObject["ok"])
                    }
                    withContext(RouterTurnAuthContext(true, "primary", nativePrivateOwnerTurn = false)) {
                        assertEquals(JsonPrimitive("approval_required"), registry.executeGate(name, args, principal = owner).jsonObject["error"])
                    }
                }
            }
        }
    }

    @Test fun nativeOnlyApprovalIsBoundToOnePendingCall() = runBlocking {
        val dir = Files.createTempDirectory("control-gate").toFile()
        val kernel = CloudAgentKernel(dataDir = dir, modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") })
        try {
            val tools = kernel.router.routerTools
            val owner = CloudPrincipal.OwnerUser("owner", "app")
            val names = tools.declaredTools(principal = owner).map { it.name }.toSet()
            assertTrue(names.containsAll(ToolRiskPolicy.controlTools))
            assertTrue(tools.declaredTools().none { it.name in ToolRiskPolicy.controlTools })
            val read = buildJsonObject { put("action", "list") }
            assertEquals(ToolRiskLevel.L1, tools.riskLevel("memory_tool", read))
            val archive = buildJsonObject { put("action", "archive"); put("id", 1) }
            assertEquals(ToolRiskLevel.L2, tools.riskLevel("memory_tool", archive))
            val cmd = buildJsonObject {
                put("action", "set"); put("domain", "extensions"); put("key", "terminal"); put("value", false)
            }
            assertEquals(ToolRiskLevel.L2, tools.riskLevel("app_config", cmd))
            val sensitive = buildJsonObject {
                put("action", "set"); put("domain", "providers"); put("key", "baseUrl"); put("value", "https://example.org")
            }
            val forged = JsonObject(sensitive + ("approved" to JsonPrimitive(true)))
            assertEquals("approval_required", tools.executeGate("app_config", forged, principal = owner,
                autoApproveWrites = true).jsonObject["error"]?.jsonPrimitive?.content)
            val auth = RouterTurnAuthContext(true, PRIMARY_CONVERSATION_ID.toString())
            val work = async(auth) { tools.executeGate("app_config", cmd, principal = owner, autoApproveWrites = false) }
            val gateway = kernel.gatewayState
            val session = withTimeout(5000) {
                while (gateway.listSessions().none { it.pendingApproval != null }) delay(10)
                gateway.listSessions().first { it.pendingApproval != null }
            }
            val id = assertNotNull(session.pendingApproval).toolCallId
            assertEquals(403, gateway.processDecision(session.key, id, true, "device", false).status)
            assertTrue(kernel.toolRegistry.capabilities.isEnabled("terminal"))
            assertEquals(409, gateway.processDecision(session.key, "wrong", true, "device", true).status)
            assertEquals(200, gateway.processDecision(session.key, id, true, "device", true).status)
            assertEquals(JsonPrimitive(true), withTimeout(5000) { work.await() }.jsonObject["ok"])
            assertFalse(kernel.toolRegistry.capabilities.isEnabled("terminal"))
            assertEquals(409, gateway.processDecision(session.key, id, true, "device", true).status)
            val blocked = withContext(RouterTurnAuthContext(true, "isolated", isHubIsolated = true)) {
                tools.executeGate("memory_tool", read, principal = owner)
            }
            assertEquals(JsonPrimitive(false), blocked.jsonObject["ok"])
        } finally {
            kernel.conversationTagger.closeAndJoin()
            kernel.supertagStore.close()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.gatewayState.close()
            dir.deleteRecursively()
        }
        Unit
    }
}

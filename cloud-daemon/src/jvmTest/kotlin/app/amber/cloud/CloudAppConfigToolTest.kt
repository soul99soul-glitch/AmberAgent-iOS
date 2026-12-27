package app.amber.cloud

import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.OrchestrationHash
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudToolRegistry
import app.amber.cloud.runtime.ExecutionScope
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.test.*

class CloudAppConfigToolTest {
    private val fakeSecret = "opaque-model-credential-only-in-test"
    private val env = mapOf(
        "AMBER_MASTER_KEY" to "temporary-app-config-master",
        "AMBER_MODEL_PROVIDER" to "openai",
        "AMBER_MODEL_ID" to "original",
        "AMBER_MODEL_API_KEY" to fakeSecret,
    )
    private val owner = CloudPrincipal.OwnerUser("owner", "app", true)
    private suspend fun CloudAgentKernel.call(input: String, approved: Boolean = false): JsonObject {
        val args = Json.parseToJsonElement(input).jsonObject
        val grant = if (!approved) null else CloudToolRegistry.ApprovalGrant(
            "primary", "test", "app_config", OrchestrationHash.sha256Hex(args.toString())
        ) { true }
        val result = toolRegistry.executeGate("app_config", args, principal = owner, autoApproveWrites = true,
            conversationId = "primary", approvalGrant = grant).jsonObject
        assertFalse(result.toString().contains(fakeSecret))
        return result
    }

    private suspend fun CloudAgentKernel.closeTestKernel() {
        router.awaitIdle(includeWorkers = true)
        conversationTagger.closeAndJoin()
        supertagStore.close()
        agentRegistry.close()
        orchestrationStore.close()
        gatewayState.close()
    }

    @Test fun configurationUsesActualStoresAndNeverEchoesKeys() = runBlocking {
        val dir = Files.createTempDirectory("amber-tool-config").toFile()
        try {
            val kernel = loadConfiguredDaemon(dir, env = env).kernel
            try {
                assertNotNull(kernel.toolRegistry.get("app_config"))
                assertFalse(kernel.toolRegistry.availableDefinitions(ExecutionScope.SUBAGENT, owner).any { it.name == "app_config" })
                val list = kernel.call("""{"action":"list_domains"}""")["domains"]!!.jsonArray
                assertTrue(JsonPrimitive("models") in list)
                assertFalse(JsonPrimitive("voice_tts") in list)
                val original = kernel.call("""{"action":"get","domain":"providers"}""")["value"]!!.jsonObject
                assertTrue(original["modelCredential"]!!.jsonObject["configured"]!!.jsonPrimitive.boolean)
                val manager = requireNotNull(kernel.configurationManager)
                val before = manager.snapshot()
                val next = kernel.call("""{"action":"set","domain":"models","values":{"modelId":"new-model"}}""")
                assertEquals("original", next["before"]!!.jsonObject["modelId"]!!.jsonPrimitive.content)
                assertEquals("new-model", next["after"]!!.jsonObject["modelId"]!!.jsonPrimitive.content)
                assertEquals("next_turn", next["effective"]!!.jsonPrimitive.content)
                assertEquals(before.revision + 1, manager.snapshot().revision)
                assertEquals("unchanged", kernel.call("""{"action":"set","domain":"models","key":"modelId","value":"new-model"}""")["status"]!!.jsonPrimitive.content)
                assertEquals(before.revision + 1, manager.snapshot().revision)
                val redirect = """{"action":"set","domain":"providers","values":{"baseUrl":"https://example.org/v1"}}"""
                assertEquals("approval_required", kernel.call(redirect)["error"]!!.jsonPrimitive.content)
                assertEquals("requires_user_action", kernel.call(redirect, true)["error"]!!.jsonPrimitive.content)
                for (input in listOf(
                    """{"action":"set","domain":"models","values":{}}""",
                    """{"action":"set","domain":"settings","key":"theme","value":"dark"}""",
                    """{"action":"set","domain":"models","key":"modelId","value":"$fakeSecret"}""",
                    """{"action":"set","domain":"providers","key":"apiKey","value":"$fakeSecret"}""",
                    """{"action":"set","domain":"search","values":{"mode":"aggregate","sources":["invalid"]}}""",
                    """{"action":"set","domain":"proactive","values":{"autoReactionsEnabled":"false"}}""",
                    """{"action":"get","domain":"voice_tts"}""",
                )) assertEquals(JsonPrimitive(false), kernel.call(input, true)["ok"])
                assertEquals(before.revision + 1, manager.snapshot().revision)
                assertEquals(JsonPrimitive(true), kernel.call("""{"action":"upsert","domain":"search","values":{"mode":"aggregate","sources":["bing","brave"]}}""")["ok"])
                assertEquals(JsonPrimitive(true), kernel.call("""{"action":"set","domain":"settings","key":"promptRendererVersion","value":"v1"}""")["ok"])
                assertEquals(JsonPrimitive(true), kernel.call("""{"action":"set","domain":"notifications","key":"pushHidePreview","value":true}""", true)["ok"])
                assertTrue(kernel.proactiveEngine.restraintGate.statusSnapshot().pushHidePreview)
                assertEquals(JsonPrimitive(true), kernel.call("""{"action":"set","domain":"extensions","key":"terminal","value":false}""", true)["ok"])
                assertFalse(kernel.toolRegistry.capabilities.isEnabled("terminal"))
            } finally { kernel.closeTestKernel() }

            val restored = loadConfiguredDaemon(dir, env = env).kernel
            try {
                assertEquals(JsonPrimitive("new-model"), restored.call("""{"action":"get","domain":"models","key":"modelId"}""")["value"])
                assertEquals(JsonPrimitive("aggregate"), restored.call("""{"action":"get","domain":"search","key":"mode"}""")["value"])
                val reset = restored.call("""{"action":"delete","domain":"search","key":"mode"}""", true)
                assertEquals(JsonPrimitive("fallback"), reset["after"]!!.jsonObject["mode"])
                assertTrue(restored.proactiveEngine.restraintGate.statusSnapshot().pushHidePreview)
                assertFalse(restored.toolRegistry.capabilities.isEnabled("terminal"))
                assertEquals("V1", restored.promptRendererVersion().name)
            } finally { restored.closeTestKernel() }
        } finally { dir.deleteRecursively() }
    }

    @Test fun maintenanceUsesSharedHeartbeatAndFixedExecutionLimitsStayReadOnly() = runBlocking {
        val dir = Files.createTempDirectory("amber-tool-maintenance").toFile()
        try {
            val kernel = loadConfiguredDaemon(dir, env = env).kernel
            try {
                val set = """{"action":"set","domain":"proactive","values":{"heartbeatIntervalMinutes":30,"heartbeatMaxTokensPerDay":60000}}"""
                val updated = kernel.call(set, true)
                assertEquals(JsonPrimitive(30), updated["after"]!!.jsonObject["heartbeatIntervalMinutes"])
                val memory = kernel.call("""{"action":"get","domain":"memory"}""")["value"]!!.jsonObject
                assertEquals(JsonPrimitive(30), memory["heartbeatIntervalMinutes"])
                assertEquals(JsonPrimitive(60000), memory["heartbeatMaxTokensPerDay"])
                repeat(10) { kernel.memoryStore.upsertMemory("阅读记录 $it") }
                assertEquals(JsonPrimitive(kernel.memoryStore.recallForPrompt("阅读记录").size), memory["recallCandidateLimit"])
                val execution = kernel.call("""{"action":"get","domain":"execution"}""")["value"]!!.jsonObject
                assertEquals(JsonPrimitive(kernel.orchestrationKernel.config.maxRecoveryAttempts), execution["maxRecoveryAttempts"])
                for (input in listOf(
                    """{"action":"set","domain":"execution","key":"maxRecoveryAttempts","value":10}""",
                    """{"action":"set","domain":"memory","key":"recallCandidateLimit","value":25}""",
                    """{"action":"set","domain":"sync","key":"clipboard","value":true}""",
                )) assertEquals(JsonPrimitive("unsupported"), kernel.call(input, true)["error"])
            } finally { kernel.closeTestKernel() }
            val restored = loadConfiguredDaemon(dir, env = env).kernel
            try {
                assertEquals(30, restored.proactiveEngine.restraintGate.statusSnapshot().heartbeatIntervalMinutes)
            } finally { restored.closeTestKernel() }
        } finally { dir.deleteRecursively() }
    }

    @Test fun decisionEndpointRequiresApprovalAndCannotRedirectCredentials() = runBlocking {
        val set = """{"action":"set","domain":"providers","key":"geminiDecisionsEndpoint","value":"https://example.org/v1"}"""
        val get = """{"action":"get","domain":"providers","key":"geminiDecisionsEndpoint"}"""
        for (hasCredential in listOf(false, true)) {
            val dir = Files.createTempDirectory("amber-tool-decisions").toFile()
            val config = if (hasCredential) env + ("AMBER_GEMINI_DECISIONS_API_KEY" to fakeSecret) else env
            try {
                val kernel = loadConfiguredDaemon(dir, env = config).kernel
                val expected = try {
                    val original = kernel.call(get)["value"]
                    assertEquals(JsonPrimitive("approval_required"), kernel.call(set)["error"])
                    assertEquals(JsonPrimitive("invalid_value"), kernel.call(set.replace("https://", "http://"), true)["error"])
                    val result = kernel.call(set, true)
                    if (hasCredential) {
                        assertEquals(JsonPrimitive("requires_user_action"), result["error"])
                        original
                    } else {
                        assertEquals(original, result["before"]!!.jsonObject["geminiDecisionsEndpoint"])
                        assertEquals(JsonPrimitive("https://example.org/v1"), result["after"]!!.jsonObject["geminiDecisionsEndpoint"])
                        JsonPrimitive("https://example.org/v1")
                    }
                } finally { kernel.closeTestKernel() }
                val restored = loadConfiguredDaemon(dir, env = config).kernel
                try {
                    assertEquals(expected, restored.call(get)["value"])
                    assertEquals(JsonPrimitive(false), restored.call("""{"action":"get","domain":"models","key":"geminiDecisionsActive"}""")["value"])
                } finally { restored.closeTestKernel() }
            } finally { dir.deleteRecursively() }
        }
    }

    @Test fun memoryAndPersonaUsePrimaryStoreAndRespectPollution() = runBlocking {
        val dir = Files.createTempDirectory("amber-tool-memory-config").toFile()
        val kernel = loadConfiguredDaemon(dir, env = env).kernel
        try {
            kernel.conversationStorage.saveConversation(Conversation(
                id = PRIMARY_CONVERSATION_ID, assistantId = DEFAULT_ASSISTANT_ID, title = "主时间线", messageNodes = emptyList()
            ))
            val disable = """{"action":"set","domain":"memory","key":"mode","value":"disabled"}"""
            assertEquals(JsonPrimitive(true), kernel.call(disable, true)["ok"])
            assertEquals(ConversationMemoryMode.DISABLED, kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode)
            kernel.conversationStorage.updateMemoryMode(PRIMARY_CONVERSATION_ID, ConversationMemoryMode.POLLUTED)
            assertEquals("requires_user_action", kernel.call(disable, true)["error"]!!.jsonPrimitive.content)
            assertEquals(ConversationMemoryMode.POLLUTED, kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode)
            val persona = kernel.call("""{"action":"upsert","domain":"persona_bots","values":{"displayName":"云端助手"}}""")
            assertEquals(JsonPrimitive("云端助手"), persona["after"]!!.jsonObject["displayName"])
            assertEquals("云端助手", kernel.soulStore.get().displayName)
        } finally { kernel.closeTestKernel(); dir.deleteRecursively() }
    }
}

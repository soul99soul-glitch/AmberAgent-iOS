package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.NativeTaskRequest
import app.amber.cloud.orchestration.*
import app.amber.cloud.runtime.*
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.*
import kotlin.test.*

class CloudManualTest {
    @Test fun onlyPackagedManualPathsAreAccepted() = runBlocking {
        val registry = CloudToolRegistry().apply { register(CloudManual.tool) }
        suspend fun read(path: String, name: String = "amber-manual") = registry.executeGate("use_skill",
            buildJsonObject { put("name", name); put("path", path) }).jsonObject
        assertContains(read("SKILL.md").getValue("content").jsonPrimitive.content, "read-resources")
        for (path in listOf("../SKILL.md", "/SKILL.md", "references/../SKILL.md", "references/%2e%2e.md",
            "references/a\\b.md", "references/missing.md", "references/01-voice-and-tts.md/..", "mcp.json")) {
            assertEquals(JsonPrimitive(false), read(path)["ok"], path)
        }
        assertEquals(JsonPrimitive(false), read("SKILL.md", "other")["ok"])
    }

    @Test fun everyPackagedChapterFitsWorkerToolOutput() = runBlocking {
        val registry = CloudToolRegistry().apply { register(CloudManual.tool) }
        suspend fun read(path: String): String {
            val result = registry.executeGate("use_skill", buildJsonObject {
                put("name", "amber-manual"); put("path", path)
            }).jsonObject
            assertEquals(JsonPrimitive(true), result["ok"], path)
            assertTrue(result.toString().length <= CloudManual.MAX_OUTPUT_CHARS, "$path: ${result.toString().length}")
            return result.getValue("content").jsonPrimitive.content
        }
        val chapters = read("SKILL.md").lineSequence().filter { it.startsWith("  - references/") }
            .map { it.removePrefix("  - ") }.toList()
        assertEquals(9, chapters.distinct().size)
        chapters.forEach { assertTrue(read(it).isNotBlank(), it) }
    }

    @Test fun routerAndTaskWorkerCanLookUpManual() = runBlocking {
        val dir = Files.createTempDirectory("manual-test").toFile()
        var routerRead = false
        var workerRead = false
        val kernel = CloudAgentKernel(dir, CloudModelClient { messages, tools ->
            val system = messages.first().toText()
            val worker = "受管 Worker" in system
            if (tools.none { it.name == "use_skill" }) return@CloudModelClient UIMessage.assistant("ok")
            check("amber-manual" in system && "references/01-voice" !in system)
            val result = messages.flatMap { it.getTools() }.lastOrNull { it.toolName == "use_skill" && it.output.isNotEmpty() }
            fun call(name: String, body: String) = UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool(name, name, body)))
            when {
                result == null -> call("use_skill", if (worker)
                    """{"name":"amber-manual","path":"references/01-voice-and-tts.md"}""" else """{"name":"amber-manual"}""")
                worker -> {
                    workerRead = "语音" in (result.output.single() as UIMessagePart.Text).text
                    call("task_finish", """{"outcome":"completed","summary":"已查手册","artifacts":[]}""")
                }
                else -> {
                    routerRead = "references/09-troubleshooting.md" in (result.output.single() as UIMessagePart.Text).text
                    UIMessage.assistant("已查手册")
                }
            }
        }, masterSecretOverride = "manual-fixture")
        try {
            val event = RouterTriggerEvent("trigger", "user_message", app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                "app", "owner", senderId = "fixture", summaryText = "查看手册", createdAtMs = 1, sourceMessageId = "sample")
            kernel.router.brain.decide(RouterTurnInput(listOf(event), emptyList(), listOf("sample"), event.summaryText))
            assertTrue(routerRead)
            kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "fixture")
            val task = AgentCentricApi(kernel).tasks.submit(kernel.gatewayState.loadDevicesStrict().single(),
                NativeTaskRequest("read-manual", "查询通话设置", title = "查看手册"))
            withTimeout(20_000) { kernel.router.awaitIdle(includeWorkers = true) }
            assertTrue(workerRead)
            assertEquals(WorkItemState.COMPLETED, kernel.orchestrationStore.getWorkItem(task.workItem.id)!!.state)
        } finally {
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test fun nearTenThousandCharManualReadIsNotTruncatedOrFoldedInWorkerOrRouter() = runBlocking {
        val sentinel = "MANUAL_TAIL_SENTINEL_10K"
        val filler = "手册正文详述多端参数与边界条件。".repeat(600)
        val rawBody = "$filler$sentinel"
        val payload = buildJsonObject {
            put("ok", true)
            put("path", "references/04-proactive-and-tasks.md")
            put("content", rawBody)
        }.toString()
        assertTrue(payload.length in 9_500..CloudManual.MAX_OUTPUT_CHARS, "payload length=${payload.length}")

        val dir = Files.createTempDirectory("manual-10k-test").toFile()
        val dummyClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") }
        val kernel = CloudAgentKernel(dir, dummyClient, masterSecretOverride = "manual-10k-fixture")
        try {
            val worker = ModelWorkerTurnRunner(
                kernel = kernel.router.kernel,
                modelClient = dummyClient,
                toolRegistry = CloudToolRegistry(),
                contextManager = null,
            )
            val manualCall = UIMessagePart.Tool(
                toolCallId = "call-manual",
                toolName = "use_skill",
                input = """{"name":"amber-manual","path":"references/04-proactive-and-tasks.md"}""",
                output = listOf(UIMessagePart.Text(payload)),
            )
            val siblingA = UIMessagePart.Tool("call-a", "workspace_read", "{}", listOf(UIMessagePart.Text("a".repeat(200))))
            val siblingB = UIMessagePart.Tool("call-b", "workspace_read", "{}", listOf(UIMessagePart.Text("b".repeat(200))))
            val nonManualLarge = UIMessagePart.Tool(
                toolCallId = "call-large-other",
                toolName = "workspace_read",
                input = """{"path":"big.txt"}""",
                output = listOf(UIMessagePart.Text("普通长输出。".repeat(1_500) + "OTHER_TAIL")),
            )

            // 1. In recent window with 3 parallel tool calls (24_000 / 3 = 8_000 < payload.length):
            //    manual output stays verbatim, never truncated.
            val batchedHistory = listOf(
                UIMessage.user("【Worker 任务简报】WorkItemId: w1"),
                UIMessage.assistant("").copy(parts = listOf(manualCall, siblingA, siblingB)),
            )
            val batchedProjected = worker.projectWorkerRequestMessages("s1", "w1", "sys", batchedHistory)
            val batchedManualOut = batchedProjected.flatMap { it.getTools() }
                .single { it.toolCallId == "call-manual" }
                .output.filterIsInstance<UIMessagePart.Text>().single().text
            assertEquals(payload, batchedManualOut)
            assertContains(batchedManualOut, sentinel)

            // 2. Aged beyond recent 2-turn tool window (inRecentWindow == false, OLD_FOLD_THRESHOLD_CHARS = 4_000):
            //    manual output stays verbatim while unrelated long tool output is still folded.
            val agedHistory = listOf(
                UIMessage.user("【Worker 任务简报】WorkItemId: w1"),
                UIMessage.assistant("").copy(parts = listOf(manualCall)),
                UIMessage.assistant("").copy(parts = listOf(nonManualLarge)),
                UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool("t1", "workspace_read", "{}", listOf(UIMessagePart.Text("ok1"))))),
                UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool("t2", "workspace_read", "{}", listOf(UIMessagePart.Text("ok2"))))),
            )
            val agedProjected = worker.projectWorkerRequestMessages("s1", "w1", "sys", agedHistory)
            val agedManualOut = agedProjected.flatMap { it.getTools() }
                .single { it.toolCallId == "call-manual" }
                .output.filterIsInstance<UIMessagePart.Text>().single().text
            assertEquals(payload, agedManualOut)
            assertContains(agedManualOut, sentinel)
            val agedOtherOut = agedProjected.flatMap { it.getTools() }
                .single { it.toolCallId == "call-large-other" }
                .output.filterIsInstance<UIMessagePart.Text>().single().text
            assertContains(agedOtherOut, "已折叠")

            // 3. Router brain passes near-10000-char use_skill result verbatim to the next model step.
            val routerRegistry = CloudToolRegistry().apply {
                register(CloudToolDefinition(
                    name = "use_skill",
                    description = "test manual",
                    highRisk = false,
                    effect = ToolEffect.PURE,
                ) { Json.parseToJsonElement(payload) })
            }
            var routerObservedTail = false
            val routerBrain = ModelRouterBrain(
                modelClient = CloudModelClient { messages, _ ->
                    val prev = messages.flatMap { it.getTools() }.lastOrNull { it.toolName == "use_skill" && it.output.isNotEmpty() }
                    if (prev == null) {
                        UIMessage.assistant("").copy(parts = listOf(
                            UIMessagePart.Tool("r1", "use_skill", """{"name":"amber-manual","path":"references/04-proactive-and-tasks.md"}"""),
                        ))
                    } else {
                        val out = (prev.output.single() as UIMessagePart.Text).text
                        routerObservedTail = out.contains(sentinel) && out.length == payload.length
                        UIMessage.assistant("已完整读取")
                    }
                },
                routerTools = { routerRegistry },
                contextManager = CloudContextManager(dir.resolve("checkpoints")),
                contextWindowTokens = 64_000,
            )
            val event = RouterTriggerEvent("e1", "user_message", "conv-1", "app", "owner",
                senderId = "u1", summaryText = "查长章节", createdAtMs = 1, sourceMessageId = "m1")
            routerBrain.decide(RouterTurnInput(listOf(event), emptyList(), listOf("m1"), event.summaryText))
            assertTrue(routerObservedTail, "Router should see full ~10000-char manual output without truncation")
        } finally {
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }
}

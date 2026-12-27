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
            assertTrue(result.toString().length <= 4000, "$path: ${result.toString().length}")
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
}

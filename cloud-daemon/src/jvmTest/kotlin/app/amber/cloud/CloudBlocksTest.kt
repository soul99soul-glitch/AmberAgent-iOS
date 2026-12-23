package app.amber.cloud

import app.amber.cloud.gateway.*
import app.amber.ai.ui.UIMessage
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.ExecutionTargetNode
import app.amber.cloud.runtime.*
import app.amber.cloud.tasks.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.test.*

class CloudBlocksTest {
    private fun obj(text: String) = Json.parseToJsonElement(text).jsonObject
    private val owner = CloudPrincipal.OwnerUser("owner", "app")
    private val worker = CloudPrincipal.Worker("worker", "work:1", "batch", ExecutionTargetNode.CloudSubagent(rolePrompt = ""))
    private val empty = JsonObject(emptyMap())

    private fun fixture(test: suspend (CloudToolRegistry) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("blocks").toFile()
        try {
            val registry = CloudToolRegistry()
            registry.blocks = CloudBlocks(root).also { it.register(registry) }
            registry.register(CloudToolDefinition("recipe_run", "", false, ToolEffect.PURE))
            registry.register(CloudToolDefinition("echo", "", false, ToolEffect.PURE) { it })
            test(registry)
        } finally { root.deleteRecursively() }
    }

    @Test fun bindingsConditionsAndPartialResults() = fixture { registry ->
        registry.register(CloudToolDefinition("devices", "", false, ToolEffect.PURE) {
            Json.parseToJsonElement("""[{"deviceId":"m"}]""")
        })
        registry.register(CloudToolDefinition("fail", "", false, ToolEffect.PURE) { blockError("offline", false) })
        val doc = obj("""{
            "schema":"amber.recipe.v2",
            "inputs":{"targets":"array","options":"object","visible":{"type":"boolean","default":true}},
            "steps":[
                {"id":"list","tool":"devices","when":"@{input.visible}"},
                {"id":"read","tool":"echo","when":{"eq":["@{step.list.output[0].deviceId}","m"]},
                 "arguments":{"id":"Mac-@{step.list.output[0].deviceId}","a":"@{input.targets[0]}","o":"@{input.options}"}},
                {"id":"skip","tool":"fail","when":{"nonEmpty":"@{input.missing}"}},
                {"id":"failed","tool":"fail","onError":"continue"},
                {"id":"last","tool":"echo","arguments":{"x":"@{step.read.output.o.items[0].id}"}}],
            "outputs":["@{step.read.output}","@{step.skip.output}","@{step.last.output.x}","@{step.list.output}"]
        }""".replace('@','$'))
        val written = registry.executeGate("recipe_write", buildJsonObject { put("name","inspect"); put("recipe",doc) },principal=owner)
        assertEquals(JsonPrimitive(true),written.jsonObject["ok"])
        assertEquals("recipe__inspect",registry.namedTools("main",setOf("recipe_run")).single().name)
        val args = obj("""{"targets":[7],"options":{"items":[{"id":42}]}}""")
        val result = registry.executeGate("recipe_run",buildJsonObject { put("name","inspect"); put("inputs",args) },principal=owner).jsonObject
        assertEquals("partial", result.string("status"))
        val outputs = result.getValue("outputs").jsonArray
        assertEquals("Mac-m",outputs[0].jsonObject.string("id"))
        assertEquals(JsonPrimitive(7),outputs[0].jsonObject["a"])
        assertEquals(JsonNull,outputs[1])
        assertEquals(JsonPrimitive(42),outputs[2])
        assertEquals("m",outputs[3].jsonArray.single().jsonObject.string("deviceId"))
        assertEquals("skip",result.getValue("skipped").jsonArray.single().jsonPrimitive.content)
        assertTrue("failed" in result.getValue("errors").jsonObject)
        assertFailsWith<IllegalArgumentException> {
            registry.executeGate("recipe__inspect",JsonObject(args + ("visible" to JsonPrimitive("yes"))),principal=owner)
        }
    }

    @Test fun sharedStackEnforcesDepthAndCycles() = fixture { registry ->
        suspend fun install(name: String, next: String) {
            registry.executeGate("recipe_write",obj("""{"name":"$name","recipe":{"schema":"amber.recipe.v2","steps":[{"tool":"$next","id":"a","onError":"continue"}]}}"""),principal=owner)
        }
        install("a","recipe__b"); install("b","recipe__c"); install("c","recipe__d"); install("d","echo")
        install("e","recipe__a"); install("cycle","recipe__cycle")
        assertEquals("ok",registry.executeGate("recipe__a",empty,principal=owner).jsonObject.string("status"))
        assertContains(registry.executeGate("recipe__e",empty,principal=owner).toString(),"depth_exceeded")
        assertContains(registry.executeGate("recipe__cycle",empty,principal=owner).toString(),"cycle_detected")
        assertFailsWith<IllegalArgumentException> {
            runRecipe(obj("""{"schema":"amber.recipe.v2","steps":[]}"""), empty) { _,_ -> empty }
        }
    }

    @Test fun legacyInheritsWorkerAndOwnerWithoutElevation() = fixture { registry ->
        registry.register(CloudToolDefinition("delegated","",false,ToolEffect.PURE,ownerOnly=true,allowWorkerOwnerDelegated=true) { JsonPrimitive("yes") })
        registry.register(CloudToolDefinition("owner","",false,ToolEffect.PURE,ownerOnly=true) { JsonPrimitive("yes") })
        val context = TaskCallContext("work:1","bot","session",setOf("recipe_run","delegated","owner"))
        suspend fun call(tool: String) = registry.executeGate("recipe_run",obj("""{"tool":"$tool","args":{}}"""),ExecutionScope.SUBAGENT,context,worker)
        assertEquals(JsonPrimitive("yes"),call("delegated"))
        assertEquals(JsonPrimitive(false),call("owner").jsonObject["ok"])
        assertEquals(JsonPrimitive(false),call("echo").jsonObject["ok"])
        assertEquals(JsonPrimitive("yes"),registry.executeGate("recipe_run",obj("""{"tool":"owner","args":{}}"""),principal=owner))
    }

    @Test fun hashAndAgentIsolation() = fixture { registry ->
        suspend fun write(source:String, hash:String?=null) = registry.executeGate("script_write",buildJsonObject {
            put("name","sample")
            put("script",obj("""{"schema":"amber.script.v1","runtime":"shell","source":"$source"}"""))
            if(hash!=null) put("expected_hash",hash)
        },principal=owner).jsonObject
        val first = write("echo 1").string("hash")
        assertEquals("hash_mismatch",write("echo 2").string("error"))
        val second = write("echo 2",first).string("hash")
        assertNotEquals(first,second)
        assertEquals("hash_mismatch",write("echo 3",first).string("error"))
        val read = obj("""{"name":"sample"}""")
        assertContains(registry.executeGate("script_read",read,principal=owner).toString(),"echo 2")
        val context = TaskCallContext("work:1","bot","session",setOf("script_read"))
        assertEquals("not_found",registry.executeGate("script_read",read,ExecutionScope.SUBAGENT,context,worker).jsonObject.string("error"))
        for (hash in listOf(first,second)) {
            val result = registry.executeGate("script_delete",JsonObject(read + ("expected_hash" to JsonPrimitive(hash))),principal=owner)
            assertEquals(JsonPrimitive(hash == second),result.jsonObject["ok"])
        }
        assertEquals("not_found",registry.executeGate("script_read",read,principal=owner).jsonObject.string("error"))
    }

    @Test fun blockRunRequiresConsentAndBoundedDepth() {
        val args = obj("""{"name":"recipe__inspect","inputs":{}}""")
        assertEquals(ToolRiskLevel.L3,ToolRiskPolicy.classify("device_call",args=obj("""{"tool":"block_run"}""")))
        assertTrue("block_run" in ToolRiskPolicy.P3_CLIENT_CALLABLE_TOOLS)
        assertFalse(DeviceToolMailbox.isToolConsentSatisfied("block_run",mapOf("deviceStatus" to true)))
        assertTrue(DeviceToolMailbox.isToolConsentSatisfied("block_run",mapOf("block_run" to true)))
        assertNull(DeviceToolMailbox.blockArguments(args,5))
        assertNull(DeviceToolMailbox.blockArguments(JsonObject(args + ("source" to JsonPrimitive("echo test")))))
        assertEquals(JsonPrimitive(4),DeviceToolMailbox.blockArguments(args,4)?.get("depth"))
    }

    @Test fun boundedLogsKeepBothEnds() {
        for (n in listOf(1,63,64,65,95,96,97,256001)) {
            val text = "a".repeat(n)
            val (out,truncated) = boundedLog(text.byteInputStream(),64)
            assertEquals(n>64,truncated)
            if (!truncated) assertEquals(text,out)
        }
        val text = "start" + "x".repeat(300000) + "fatal at end"
        val (out,truncated) = boundedLog(text.byteInputStream(),256000)
        assertTrue(truncated && out.startsWith("start") && out.endsWith("fatal at end"))
    }

    @Test fun cancellationRevokesSocketWhileHelperWaits() = runBlocking {
        val waiting = CompletableDeferred<Unit>()
        val active = CompletableDeferred<TaskToolBridge>()
        val job = launch {
            TaskToolBridge.open { _,_ -> waiting.complete(Unit); awaitCancellation() }.use {
                active.complete(it)
                awaitCancellation()
            }
        }
        val bridge = active.await()
        val process = ProcessBuilder(bridge.directory.resolve("amber-tool").toString(),"call","wait","{}")
            .apply { bridge.configure(environment()) }.start()
        withTimeout(5000) { waiting.await() }
        job.cancelAndJoin()
        assertFalse(Files.exists(bridge.directory))
        assertTrue(process.waitFor(3, java.util.concurrent.TimeUnit.SECONDS))
        assertNotEquals(0,process.exitValue())
    }

    @Test fun blockRelayUsesActualDepthAndRechecksConsent() = runBlocking {
        val dir = Files.createTempDirectory("block-relay").toFile()
        val kernel = CloudAgentKernel(dir,CloudModelClient { _,_ -> UIMessage.assistant("") },masterSecretOverride="fixture")
        try {
            val state = kernel.gatewayState
            state.pairDevice(state.issuePairingTicket(),"macos","Mac")
            val mac = state.loadDevicesStrict().single()
            val mailbox = state.deviceToolMailbox
            fun consent(enabled:Boolean) {
                mailbox.updateCapabilities(mac,DeviceCapabilitiesRequest(platform="macos",protocol="device-tool/1",
                    appVersion="3",tools=listOf("block_run"),consent=mapOf("block_run" to enabled))).getOrThrow()
            }
            consent(false)
            mailbox.pollCalls(mac,0)
            val auth = WorkerDeviceCallAuthContext(workItemId="wi",ownerAuthorized=true,conversationId="test",
                sourceDeviceId=null,sourceDeviceName=null,taskTitle="check")
            val executor = DeviceToolInvokeExecutor(state,kernel.memoryStore)
            val args = obj("""{"deviceId":"${mac.id}","tool":"block_run","arguments":{"name":"recipe__x","inputs":{}}}""")
            assertContains(withContext(auth) { executor.executeDeviceCall(args) }.toString(),"device_denied")
            consent(true)
            val invoke = async(auth + BlockPath(listOf("recipe__outer","script__next"))) { executor.executeDeviceCall(args) }
            val delivery = withTimeout(3000) { mailbox.pollCalls(mac,2).single() }
            assertEquals(JsonPrimitive(3),delivery.args["depth"])
            mailbox.submitResult(mac, delivery.callId, DeviceCallResultRequest("ok",obj("""{"ok":true}""")))
            assertEquals("completed",invoke.await().string("status"))
        } finally {
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test fun isolatedProcessKeepsBothStreamsAndNeverFallsBackForBridge() = runBlocking {
        val root = Files.createTempDirectory("logs").toFile()
        try {
            val runner = TaskProcessRunner(root.resolve("tools"))
            val dir = root.resolve("workspace").also { it.mkdirs() }
            if (runner.isolation != "unavailable") {
                val result = runner.run("logs", dir, listOf(runner.python, "-c",
                    "import sys; print('start'+'a'*300000+'end'); print('warn'+'b'*300000+'fatal',file=sys.stderr)"))
                assertEquals(0,result.exitCode,result.stderr.takeLast(200))
                assertTrue(result.truncated)
                assertTrue(result.stdout.startsWith("start") && result.stdout.trimEnd().endsWith("end"))
                assertTrue(result.stderr.startsWith("warn") && result.stderr.trimEnd().endsWith("fatal"))
            }
            val command = listOf("/bin/sh","-c","amber-tool call echo '{}' ")
            if (runner.bridgeSupported) {
                val result = runner.runBridged("logs",dir,command,5,byteArrayOf()) { name,_ -> JsonPrimitive(name) }
                assertEquals(0,result.exitCode,result.stderr)
                assertEquals(JsonPrimitive("echo"),Json.parseToJsonElement(result.stdout))
            } else {
                val error = assertFailsWith<TaskCapabilityUnavailable> {
                    runner.runBridged("logs",dir,command,5,byteArrayOf()) { _,_ -> fail("not available") }
                }
                assertEquals("bridge_unavailable",error.message)
            }
        } finally { root.deleteRecursively() }
    }

    @Test fun stopOnDeniedAndUnknownEvenWithContinue() = runBlocking {
        val doc = obj("""{"schema":"amber.recipe.v2","steps":[{"id":"a","tool":"a","onError":"continue"},{"id":"b","tool":"b"}]}""")
        for (status in listOf("denied","cancelled","outcome_unknown","ledger_failed")) {
            val result = runRecipe(doc,empty) { name,_ ->
                assertEquals("a",name)
                buildJsonObject { put("status",status) }
            }
            assertEquals(JsonPrimitive(true),result["fatal"])
        }
    }

    @Test fun realUnixHelperIsScopedToOneInvocation() = runBlocking {
        val bridge = TaskToolBridge.open { name,args -> if (name=="echo") args else blockError("denied") }
        val socket = bridge.directory.resolve("call.sock")
        fun helper(tool:String, wrong:Boolean=false): Pair<Int,String> {
            val process = ProcessBuilder(bridge.directory.resolve("amber-tool").toString(),"call",tool).apply {
                environment().clear()
                bridge.configure(environment())
                if (wrong) environment()["AMBER_CALL_TOKEN"] = "wrong"
                redirectErrorStream(true)
            }.start()
            process.outputStream.use { it.write("""{"a":123}""".toByteArray()) }
            val body = process.inputStream.bufferedReader().readText()
            return process.waitFor() to body
        }
        bridge.use {
            val (code,body) = helper("echo")
            assertEquals(0,code,body)
            assertEquals(JsonPrimitive(123),obj(body)["a"])
            assertNotEquals(0,helper("echo",wrong=true).first)
            assertNotEquals(0,helper("other").first)
        }
        assertFalse(Files.exists(socket))
    }
}

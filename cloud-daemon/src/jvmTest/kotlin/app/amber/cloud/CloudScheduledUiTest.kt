package app.amber.cloud

import app.amber.ai.core.MessageRole
import app.amber.ai.core.parametersJsonSchema
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.*
import app.amber.cloud.orchestration.*
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.server.testing.testApplication
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import kotlin.test.*

class CloudScheduledUiTest {
    private val layout = """[{"id":"root","type":"Stack","children":["layoutOnly"]},
        {"id":"layoutOnly","type":"Text","bind":"/data/greeting","style":"title"}]"""
    private val template = """{"nodes":$layout}"""
    private fun obj(raw: String) = Json.parseToJsonElement(raw).jsonObject
    private fun finish(value: String, first: Boolean, outcome: String = "completed", summary: String = "**摘要**") =
        UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Tool("finish", "task_finish",
            buildJsonObject {
                put("outcome", outcome)
                put("summary", summary)
                putJsonObject("render_native_ui") {
                    if (first) put("nodes", Json.parseToJsonElement(layout))
                    putJsonObject("data") { put("greeting", value) }
                    put("fallback", summary)
                }
            }.toString(),
        )))

    private suspend fun CloudAgentKernel.closeTest() {
        router.awaitIdle(includeWorkers = true)
        nativeDialogue.closeAndJoin()
        conversationTagger.closeAndJoin()
        agentRegistry.close()
        orchestrationStore.close()
        supertagStore.close()
        gatewayState.close()
    }

    private fun CloudGatewayState.pair() =
        pairDevice(issuePairingTicket(), "ios", "owner") as CloudGatewayState.PairResult.Success

    private suspend fun CloudAgentKernel.runAndWait(id: String, owner: PairedDevice): CloudWorkItemRecord {
        assertEquals(200, scheduleRunner.triggerManual(id, owner).first)
        withTimeout(10000) {
            while (gatewayState.getSchedule(id)!!.running) delay(10)
        }
        router.awaitIdle(includeWorkers = true)
        return orchestrationStore.getWorkItem(gatewayState.getSchedule(id)!!.lastWorkItemId!!)!!
    }

    @Test fun twoRunsFreezeLayoutWithoutLeakingValuesAndRestartReplaysOnlyArchivedResults() = runBlocking {
        val dir = Files.createTempDirectory("scheduled-ui-runs").toFile()
        val requests = CopyOnWriteArrayList<String>()
        val pushes = CopyOnWriteArrayList<PushMessagePayload>()
        val model = CloudModelClient { messages, tools ->
            val tool = tools.single { it.name == "task_finish" }
            requests += messages.joinToString() + tool.parametersJsonSchema() + tool.description
            finish(if (requests.size == 1) "first-private" else "next-private", requests.size == 1)
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "test-ui")
        val state = kernel.gatewayState
        val pair = state.pair()
        val owner = state.findDeviceById(pair.deviceId)!!
        val id = (state.createSchedule("晨报", "只读", "daily", deviceId = owner.id).second as ScheduleSummaryDto).id
        val sameName = (state.createSchedule("晨报", "只读", "daily", deviceId = owner.id).second as ScheduleSummaryDto).id
        state.pushSender = PushSender { pushes.add(it); Result.success(Unit) }
        state.registerPushToken(owner, "test-apns", "sandbox")
        try {
            val first = kernel.runAndWait(id, owner)
            val snapshot = assertNotNull(first.validatedUiSnapshot())
            assertEquals(JsonPrimitive("first-private"), snapshot.getValue("data").jsonObject["greeting"])
            val saved = state.getSchedule(id)!!
            assertEquals(1, saved.uiTemplateRevision)
            assertNull(state.getSchedule(sameName)!!.uiTemplate)
            assertFalse("first-private" in state.schedulesFile.readText())
            assertNull(kernel.orchestrationStore.dialogue.findEvent("result:${first.workItemId}"))
            val second = kernel.runAndWait(id, owner)
            val next = assertNotNull(second.validatedUiSnapshot())
            assertNotEquals(first.workItemId, second.workItemId)
            assertNotEquals(snapshot["surfaceId"], next["surfaceId"])
            assertEquals(snapshot["nodes"], next["nodes"])
            assertEquals(JsonPrimitive("next-private"), next.getValue("data").jsonObject["greeting"])
            assertEquals(saved.uiTemplate, state.getSchedule(id)!!.uiTemplate)
            assertEquals(1, state.getSchedule(id)!!.uiTemplateRevision)
            assertEquals(2, requests.size)
            assertContains(requests[0], "nodes")
            assertContains(requests[1], "greeting")
            for (marker in listOf("layoutOnly", "first-private", "\"nodes\"")) assertFalse(marker in requests[1])
            kernel.scheduleRunner.onWorkItemSettled(first, WorkerSettlementReport(first.workItemId, "completed", "重复"))
            assertEquals(2, pushes.size)
            for (marker in listOf("layoutOnly","private","uiSnapshot","摘要","greeting")) {
                assertFalse(marker in Json.encodeToString(pushes.toList()))
            }
            testApplication {
                application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
                val path = "/v2/work-items/${first.workItemId}"
                assertEquals(401, client.get(path).status.value)
                val detail = obj(client.get(path) { bearerAuth(pair.token) }.bodyAsText())
                assertEquals(snapshot, detail["uiSnapshot"])
                assertContains(detail.getValue("resultMarkdown").jsonPrimitive.content, "**摘要**")
                assertFalse("first-private" in detail.getValue("resultMarkdown").jsonPrimitive.content)
                assertFalse("uiSnapshot" in client.post("$path/cancel") { bearerAuth(pair.token) }.bodyAsText())
                assertFalse("uiSnapshot" in client.get("/v2/agents/${first.agentId}/activity") { bearerAuth(pair.token) }.bodyAsText())
            }
            state.editOwnedSchedule(owner.id, id, null, null, resetUiTemplate = true)
            state.editOwnedSchedule(owner.id, id, null, null, delete = true)
            kernel.closeTest()
            val restored = CloudAgentKernel(dir, model, masterSecretOverride = "test-ui")
            try {
                restored.gatewayState.pushSender = PushSender { pushes.add(it); Result.success(Unit) }
                restored.scheduleRunner.recoverAfterRestart()
                restored.nativeDialogue.recover()
                assertEquals(snapshot, AgentCentricApi(restored).workItem(first.workItemId)!!.uiSnapshot)
                assertEquals(next, AgentCentricApi(restored).workItem(second.workItemId)!!.uiSnapshot)
                assertNull(restored.orchestrationStore.dialogue.findEvent("result:${first.workItemId}"))
                assertEquals(2, requests.size)
                assertEquals(2, pushes.size)
            } finally { restored.closeTest() }
        } finally {
            if (!kernel.orchestrationStore.isClosed) kernel.closeTest()
            dir.deleteRecursively()
        }
    }

    @Test fun createAndEditThroughOwnerToolsKeepsCadenceAndSummariesPrivate() = testApplication {
        val dir = Files.createTempDirectory("scheduled-ui-api").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> error("no inference") }, masterSecretOverride = "test-ui")
        val state = kernel.gatewayState
        val pair = state.pair()
        val owner = state.findDeviceById(pair.deviceId)!!
        val other = state.pair()
        application { configureCloudGateway(state) }
        try {
            suspend fun create(fields: String) = client.post("/v1/amber/schedules") {
                bearerAuth(pair.token)
                setBody("""{"name":"晨报","prompt":"只读","rule":"daily",$fields}""")
            }
            for (bad in listOf(""""ui_template":{}""", """"ui_template_revision":2""", """"ui_template_disabled":"true"""",
                """"ui_template":$template,"ui_template_disabled":true""")) assertEquals(400, create(bad).status.value)
            val created = create(""""ui_template":$template""")
            assertEquals(200, created.status.value)
            assertFalse("nodes" in created.bodyAsText())
            val list = client.get("/v1/amber/schedules") { bearerAuth(pair.token) }.bodyAsText()
            assertFalse("nodes" in list)
            val entry = obj(list).getValue("schedules").jsonArray.single().jsonObject
            assertEquals(JsonPrimitive(true), entry["hasUiTemplate"])
            assertEquals(JsonPrimitive(1), entry["uiTemplateRevision"])
            assertEquals(JsonPrimitive(false), entry["uiTemplateDisabled"])
            val id = entry.getValue("id").jsonPrimitive.content
            val primary = PRIMARY_CONVERSATION_ID.toString()
            for (device in listOf(owner.id, other.deviceId)) {
                kernel.orchestrationStore.dialogue.accept(DialogueInput("input-$device", device, "r-$device",
                    "message", "修改样式", "personal", conversationId = primary), "hash-$device")
            }
            kernel.toolRegistry.confirmControl = { _, _, _ -> fail("Unexpected manual schedule approval") }
            suspend fun request(action: String, values: String = "{}", who: String = owner.id, domain: String = "schedule") =
                withContext(RouterTurnAuthContext(true, primary, nativeInputId = "input-$who")) {
                    kernel.toolRegistry.executeGate("data_manage", buildJsonObject {
                        put("domain", domain); put("action", action)
                        if (action != "create") put("id", id)
                        put("values", obj(values))
                    }, principal = CloudPrincipal.OwnerUser(who,"c3"), autoApproveWrites = kernel.autoApproveOrdinaryTools).jsonObject
                }
            assertEquals(JsonPrimitive("not_found"), request("get", who = other.deviceId)["error"])
            assertFalse("nodes" in request("list").toString())
            assertContains(request("read").toString(), "layoutOnly")
            assertEquals(JsonPrimitive("not_found"), request("delete", who = other.deviceId)["error"])
            assertEquals(JsonPrimitive(true), request("create",
                """{"name":"天气","rule":"weekly","prompt":"只读","ui_template_disabled":true}""")["ok"])
            assertTrue(state.listSchedules().single { it.id != id }.uiTemplateDisabled)
            state.claimScheduleForManualRun(id, owner)
            assertEquals(JsonPrimitive(false), request("update", """{"name":"在途改名"}""")["ok"])
            assertEquals(JsonPrimitive(false), request("delete")["ok"])
            assertEquals(JsonPrimitive("not_found"), request("update", """{"ui_template":$template}""", who = other.deviceId)["error"])
            assertEquals(JsonPrimitive(true), request("update", """{"ui_template":$template}""")["ok"])
            state.attachScheduleWorkItem(id, "work:old")
            state.settleScheduleForWorkItem("work:old", "completed", null)
            val previous = state.getSchedule(id)!!
            assertNotNull(previous.lastSlotEpochSec)
            for (bad in listOf("{}", """{"ui_template":{}}""", """{"unknown":true}""", """{"reset_ui_template":false}""",
                """{"ui_template_disabled":1}""", """{"ui_template":$template,"reset_ui_template":true}""",
                """{"reset_ui_template":true,"ui_template_disabled":false}""")) {
                assertEquals(JsonPrimitive("invalid_arguments"), request("update", bad)["error"], bad)
            }
            assertEquals(previous, state.getSchedule(id))
            assertEquals(JsonPrimitive(true), request("update", """{"ui_template_disabled":true}""")["ok"])
            assertEquals(previous.copy(uiTemplateDisabled = true, uiTemplateRevision = 3), state.getSchedule(id))
            val updated = template.replace("layoutOnly", "newStyle")
            assertEquals(JsonPrimitive(true), request("update", """{"ui_template":$updated}""")["ok"])
            val changed = state.getSchedule(id)!!
            assertEquals(previous.copy(uiTemplate = changed.uiTemplate, uiTemplateRevision = 4), changed)
            assertContains(request("get").toString(), "newStyle")
            assertEquals(JsonPrimitive(true), request("update", """{"name":"新晨报"}""")["ok"])
            assertEquals(changed.copy(name = "新晨报"), state.getSchedule(id))
            assertEquals(JsonPrimitive(true), request("update", """{"reset_ui_template":true}""", domain = "cron")["ok"])
            assertEquals(previous.copy(name = "新晨报", uiTemplate = null, hasUiTemplate = false, uiTemplateRevision = 5), state.getSchedule(id))
            assertEquals(JsonPrimitive(true), request("delete")["ok"])
            assertNull(state.getSchedule(id))
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }

    @Test fun onlySuccessfulNonSilentEligibleRunsCanAdoptOrRender() = runBlocking {
        val dir = Files.createTempDirectory("scheduled-ui-fallback").toFile()
        val requests = CopyOnWriteArrayList<String>()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, tools ->
            requests += tools.single { it.name == "task_finish" }.parametersJsonSchema().orEmpty()
            when (requests.size) {
                1 -> finish("unused", true, summary = "[WATCH_SILENT]")
                2 -> finish("unused", true, outcome = "failed")
                3 -> finish("晴".repeat(24000), true, summary = "**保留全文**")
                else -> finish("ok", true)
            }
        }, masterSecretOverride = "test-ui")
        val state = kernel.gatewayState
        val owner = state.findDeviceById(state.pair().deviceId)!!
        try {
            val id = (state.createSchedule("天气", "只读", "daily", deviceId = owner.id).second as ScheduleSummaryDto).id
            repeat(3) { index ->
                val item = kernel.runAndWait(id, owner)
                assertNull(item.uiSnapshot)
                assertNull(state.getSchedule(id)!!.uiTemplate)
                assertEquals(0, state.getSchedule(id)!!.uiTemplateRevision)
                if (index == 1) assertEquals(WorkItemState.FAILED, item.state)
                if (index == 2) assertContains(AgentCentricApi(kernel).workItem(item.workItemId)!!.resultMarkdown!!, "**保留全文**")
            }
            state.editOwnedSchedule(owner.id, id, null, null, uiTemplateDisabled = true)
            assertNull(kernel.runAndWait(id, owner).uiSnapshot)
            assertFalse("render_native_ui" in requests.last())
            val once = (state.createSchedule("天气", "只读", "once", deviceId = owner.id).second as ScheduleSummaryDto).id
            assertNotNull(kernel.runAndWait(once, owner).uiSnapshot)
            assertNull(state.getSchedule(once)!!.uiTemplate)
            assertEquals(5, requests.size)
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }

    @Test fun runningEditPreservesFrozenDeliveryAndSilentSettlementSurvivesReplay() = runBlocking {
        val dir = Files.createTempDirectory("scheduled-ui-edit").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> error("no inference") }, masterSecretOverride = "test-ui")
        kernel.orchestrationKernel.autoExecuteWorkersInBackground = false
        val store = kernel.orchestrationStore
        val state = kernel.gatewayState
        val owner = state.findDeviceById(state.pair().deviceId)!!
        val pushes = CopyOnWriteArrayList<PushMessagePayload>()
        state.pushSender = PushSender { pushes.add(it); Result.success(Unit) }
        state.registerPushToken(owner, "test-apns", "sandbox")
        try {
            val id = (state.createSchedule("晨报", "只读", "daily", deviceId = owner.id, uiTemplate = obj(template)).second as ScheduleSummaryDto).id
            suspend fun start(): CloudWorkItemRecord {
                kernel.scheduleRunner.triggerManual(id, owner)
                val current = store.getWorkItem(state.getSchedule(id)!!.lastWorkItemId!!)!!.copy(subscribedThreadKeys = listOf("native:topic"))
                store.upsertWorkItem(current)
                return current
            }
            val old = start()
            state.editOwnedSchedule(owner.id, id, null, null, uiTemplate = obj(template.replace("layoutOnly","newStyle")))
            val snapshot = ScheduledUi.seal(old, obj("""{"data":{"greeting":"早安"},"fallback":"早安"}"""))
            kernel.orchestrationKernel.reportWorkerSettlement(kernel.orchestrationKernel.workerPrincipalFor(old),
                WorkerSettlementReport(old.workItemId, "completed", "早安", uiSnapshot = snapshot))
            assertFalse(store.getWorkItem(old.workItemId)!!.scheduledUi!!.firstLayout)
            assertContains(store.dialogue.findEvent("result:${old.workItemId}")!!.uiSnapshot.toString(), "layoutOnly")
            assertContains(state.getSchedule(id)!!.uiTemplate.toString(), "newStyle")
            assertEquals(1, pushes.size)
            val silent = start()
            kernel.orchestrationKernel.reportWorkerSettlement(kernel.orchestrationKernel.workerPrincipalFor(silent),
                WorkerSettlementReport(silent.workItemId, "completed", "[watch_Silent] 暂无"))
            kernel.nativeDialogue.recover()
            assertEquals("completed", state.getSchedule(id)!!.lastStatus)
            assertNotNull(store.getWorkItem(silent.workItemId)!!.settlementReportPath)
            assertNull(store.dialogue.findEvent("result:${silent.workItemId}"))
            assertEquals(1, pushes.size)
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }

    @Test fun nativeSubscriptionReceivesOneSnapshotAndImportedLedgerCannotForgeOne() = runBlocking {
        val dir = Files.createTempDirectory("scheduled-ui-native").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> error("no inference") }, masterSecretOverride = "test-ui")
        kernel.orchestrationKernel.autoExecuteWorkersInBackground = false
        val store = kernel.orchestrationStore
        val state = kernel.gatewayState
        val owner = state.findDeviceById(state.pair().deviceId)!!
        try {
            val id = (state.createSchedule("晨报", "只读", "daily", deviceId = owner.id).second as ScheduleSummaryDto).id
            kernel.scheduleRunner.triggerManual(id, owner)
            val workId = state.getSchedule(id)!!.lastWorkItemId!!
            val item = store.getWorkItem(workId)!!.copy(subscribedThreadKeys = listOf("native:topic"))
            store.upsertWorkItem(item)
            val snapshot = ScheduledUi.seal(item, obj("""{"nodes":$layout,"data":{"greeting":"你好"},"fallback":"早安"}"""))
            val report = WorkerSettlementReport(workId, "completed", "早安", uiSnapshot = snapshot)
            val principal = kernel.orchestrationKernel.workerPrincipalFor(item)
            kernel.orchestrationKernel.reportWorkerSettlement(principal, report)
            kernel.orchestrationKernel.reportWorkerSettlement(principal, report.copy(summary = "replay", uiSnapshot = null))
            val event = store.dialogue.findEvent("result:$workId")!!
            assertEquals(snapshot, event.uiSnapshot)
            assertEquals("topic", event.topicId)
            assertEquals("早安", event.text)
            kernel.nativeDialogue.recover()
            assertEquals(event, store.dialogue.findEvent("result:$workId"))
            assertEquals(1, state.getSchedule(id)!!.uiTemplateRevision)
            store.dialogue.importLedgerEvents("import", listOf(event.copy(id = "forged")))
            assertNull(store.dialogue.findEvent("forged")!!.uiSnapshot)
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }
}

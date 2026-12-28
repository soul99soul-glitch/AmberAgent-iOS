package app.amber.cloud

import app.amber.cloud.gateway.*
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.DeviceToolInvokeExecutor
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withTimeout
import io.ktor.client.HttpClient
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.http.*
import io.ktor.server.testing.testApplication
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.test.*

class CrossDeviceTaskProgressTest {
    private class Fixture : AutoCloseable {
        val dir = Files.createTempDirectory("amber-task").toFile()
        var time = 1_790_000_000_000L
        private fun open() = CloudGatewayState(dir, clockEpochSeconds = { time / 1000.0 })
        var state = open()
        private fun pair(platform: String) = state.pairDevice(
            secret = state.issuePairingTicket(), platform = platform, deviceName = platform,
        ) as CloudGatewayState.PairResult.Success
        val phone = pair("ios")
        val mac = pair("macos")
        val other = pair("android")
        val executor get() = state.loadDevicesStrict().single { it.id == mac.deviceId }
        val origin get() = state.loadDevicesStrict().single { it.id == phone.deviceId }
        lateinit var http: HttpClient
        var collab = false

        fun enableCollab() {
            collab = true
            state.applyDeviceCapabilities(executor, DeviceCapabilitiesRequest(
                protocol = DeviceToolMailbox.PROTOCOL_VERSION, tools = listOf("mac_run_task"),
                consent = mapOf("mac_run_task" to true), features = COLLAB_FEATURES))
            state.deviceToolMailbox.registerSseConnection(mac.deviceId)
        }

        fun start(id: String, mode: String = "raw") = """"taskId":"$id","origin":{"deviceId":"${phone.deviceId}",
            "conversationId":"home"},"executor":"${mac.deviceId}","eventId":"execute:$id","deliveryMode":"$mode""""

        fun outbound(id: String, mode: String = "raw") = """{${start(id,mode)},"kind":"continue","host":"local",
            "sourceConversationId":"home","autoReturn":true,"roundtripId":"$id","targetDeviceId":"${mac.deviceId}",
            "summary":"original $id"}"""

        fun result(id: String) = """{"kind":"return_result","taskId":"$id","roundtripId":"$id",
            "targetDeviceId":"${phone.deviceId}","targetConversationId":"home","summary":"private $id",
            "eventId":"answer:$id","messageKind":"raw_result"}"""

        fun callBody(id: String, mode: String = "raw") = """{${start(id,mode)},"tool":"mac_run_task",
            "conversationId":"home","arguments":{"task":"original $id"}}"""

        fun restart() {
            state.close()
            state = open()
        }

        fun server(block: suspend Fixture.() -> Unit) = testApplication {
            application { configureCloudGateway(state) }
            http = client
            block()
        }

        suspend fun request(path: String, body: String? = null, token: String = phone.token, code: Int = 200): JsonObject {
            val response = http.request("/v2/$path") {
                bearerAuth(token)
                if (collab) header(REPORT_FEATURE_HEADER, COLLAB_FEATURES.joinToString(","))
                if (body != null) {
                    method = HttpMethod.Post
                    contentType(ContentType.Application.Json)
                    setBody(body)
                }
            }
            val raw = response.bodyAsText()
            assertEquals(code, response.status.value, "$path $raw")
            return Json.parseToJsonElement(raw).jsonObject
        }

        suspend fun call(): String {
            val mailbox = state.deviceToolMailbox
            mailbox.updateCapabilities(executor, DeviceCapabilitiesRequest(
                protocol = DeviceToolMailbox.PROTOCOL_VERSION, tools = listOf("mac_run_task"),
                consent = mapOf("mac_run_task" to true),
            )).getOrThrow()
            mailbox.registerSseConnection(mac.deviceId)
            val response = request("devices/${mac.deviceId}/calls",
                """{"tool":"mac_run_task","conversationId":"home","arguments":{"task":"整理资料"}}""")
            assertEquals("pending", response.text("status"))
            assertEquals("queued", response.text("phase"))
            assertEquals(response["callId"], response["taskId"])
            val id = response.text("callId")
            request("devices/self/calls/$id/result",
                """{"status":"accepted","result":{"accepted":true,"workItemId":"work:mac-1"}}""", mac.token)
            return id
        }

        suspend fun roundtrip() {
            val item = request("handoff", """{"kind":"continue","host":"local","sourceConversationId":"home",
                "autoReturn":true,"roundtripId":"rt1","targetDeviceId":"${mac.deviceId}","summary":"整理资料"}""", code = 201)
            assertEquals(HttpStatusCode.OK, http.delete("/v2/handoff/${item.text("id")}") { bearerAuth(mac.token) }.status)
        }

        suspend fun approval(key: String, id: String, token: String = mac.token, code: Int = 201, approvalId: String = "a1") =
            request("devices/self/approvals", """{"id":"$approvalId","$key":"$id","conversationId":"mac-local",
                "originConversationId":"wrong","workItemId":"work:mac-1","runId":"r1","toolCallId":"t1",
                "toolName":"terminal_exec","riskLevel":"L3"}""", token, code)

        fun events(device: PairedDevice, type: String) =
            (state.eventBus.replayAfter(device, 0L, setOf(type)) as EventReplayResult.Events).events.map { it.envelope }

        override fun close() {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun pendingStepsRevisionAndResultSurviveRestartAndReplay() = Fixture().use { f ->
        lateinit var id: String
        f.server {
            id = call()
            val path = "devices/calls/$id/progress"
            val running = """{"phase":"running","revision":5,"statusLine":"正在整理资料",
                "steps":[{"stepId":"s1","title":"确认文件","status":"done"},{"stepId":"s2","title":"整理资料","status":"running"}]}"""
            request(path, running, other.token, 404)
            request(path, running.replace("done", "invalid"), mac.token, 400)
            val snap = request(path, running, mac.token)
            assertEquals("pending", snap.text("status"))
            assertEquals(5, snap["revision"]!!.jsonPrimitive.int)
            assertEquals("work:mac-1", snap.text("workItemId"))
            assertEquals(2, snap["steps"]!!.jsonArray.size)
            for (rev in listOf(4, 5)) {
                val stale = request(path, """{"phase":"failed","revision":$rev}""", mac.token)
                assertEquals("running", stale.text("phase"))
                assertEquals(snap["steps"], stale["steps"])
            }
            assertEquals("正在整理资料", request("devices/calls/$id").text("statusLine"))
            assertTrue(request("cross-device/tasks/active", token = other.token)["items"]!!.jsonArray.isEmpty())
            assertTrue(events(executor, "device_call.progress").isEmpty())
            assertEquals("home", events(origin, "device_call.progress").single().conversationId)
            assertTrue(events(origin, "orchestration.step_updated").isEmpty())
            time += 29 * 60_000L
            val safe = request(path, """{"phase":"running","revision":6,"statusLine":"tool_search terminal_job_start",
                 "steps":[{"stepId":"s2","title":"rm -rf /tmp/private","status":"running"}]}""", mac.token)
            assertFalse("terminal_job_start" in safe.toString() || "private" in safe.toString())
        }
        f.restart()
        f.server {
            time += 5 * 60_000L
            assertEquals("pending", request("devices/calls/$id").text("status"))
            val resultPath = "devices/self/calls/$id/result"
            request(resultPath, """{"status":"ok","result":{"workItemId":"wrong"}}""", mac.token, 400)
            request(resultPath, """{"status":"ok","result":{"workItemId":"work:mac-1","summary":"整理完成"}}""", mac.token)
        }
        f.restart()
        f.server {
            time += 60 * 60_000L
            val done = request("devices/calls/$id")
            assertEquals("completed", done.text("phase"))
            assertEquals("completed", done.text("status"))
            assertEquals(34 * 60_000L, done["durationMs"]!!.jsonPrimitive.long)
            assertEquals("整理完成", done["result"]!!.jsonObject.text("summary"))
            request("devices/calls/$id", token = other.token, code = 404)
            val replay = state.resolveSseEvent(events(origin, "device_call.completed").single(), origin)!!
            assertEquals(done["result"], replay.payload.jsonObject["result"])
            assertEquals(id, request("cross-device/inbox")["callReceipts"]!!.jsonArray.single().jsonObject.text("callId"))
            time += 1000L
            assertTrue(request("cross-device/tasks/active")["items"]!!.jsonArray.isEmpty())
            request("devices/calls/$id", code = 404)
        }
    }

    @Test
    fun legacyScreenshotExpiresFromLookupAndInboxAtTenMinutes() = Fixture().use { f ->
        lateinit var id: String
        f.server {
            val android = state.loadDevicesStrict().single { it.id == other.deviceId }
            val tool = DeviceToolMailbox.LEGACY_SCREEN_SNAPSHOT_TOOL
            state.deviceToolMailbox.updateCapabilities(android, DeviceCapabilitiesRequest(
                protocol = DeviceToolMailbox.PROTOCOL_VERSION, tools = listOf(tool),
                consent = mapOf("virtualScreen" to true),
            )).getOrThrow()
            state.deviceToolMailbox.registerSseConnection(android.id)
            val call = request("devices/${android.id}/calls", """{"tool":"$tool","arguments":{},"waitSeconds":0}""")
            id = call.text("callId")
            request("devices/self/calls/$id/result", """{"status":"ok","result":{"width":720}}""", other.token)
        }
        f.restart()
        f.server {
            time += 10 * 60_000L - 1
            assertEquals("completed", request("devices/calls/$id").text("status"))
            assertEquals(id, request("cross-device/inbox")["callReceipts"]!!.jsonArray.single().jsonObject.text("callId"))
            time++
            request("devices/calls/$id", code = 404)
            assertTrue(request("cross-device/inbox")["callReceipts"]!!.jsonArray.isEmpty())
        }
    }

    @Test
    fun ackDoesNotEraseOwnershipOrDecisions() = Fixture().use { f ->
        f.server { roundtrip() }
        f.restart()
        f.server {
            val step = """{"phase":"running","revision":1,"steps":[{"stepId":"s2","title":"整理资料","status":"running"}]}"""
            request("handoffs/rt1/progress", step, phone.token, 404)
            request("handoffs/rt1/progress", step, mac.token)
            approval("roundtripId", "rt1", other.token, 404)
            approval("roundtripId", "rt1")
            val waiting = request("handoffs/rt1/status")
            assertEquals("home", waiting.text("conversationId"))
            assertEquals(waiting, request("cross-device/tasks/active")["items"]!!.jsonArray.single())
            assertEquals("waiting_approval", waiting.text("phase"))
            assertEquals("a1", waiting.text("approvalId"))
            val crossed = request("handoffs/rt1/progress",
                """{"phase":"waiting_approval","approvalId":"unrelated","revision":2}""", mac.token)
            assertEquals(waiting, crossed)
            assertEquals("waiting_approval", waiting["steps"]!!.jsonArray.single().jsonObject.text("status"))
            request("handoffs/rt1/status", token = other.token, code = 404)
            assertTrue(events(executor, "approval.created").isEmpty())
            assertTrue(request("approvals/pending", token = mac.token)["items"]!!.jsonArray.isEmpty())
            val created = events(origin, "approval.created").single().payload.jsonObject
            assertEquals("home", created.text("originConversationId"))
            assertEquals(phone.deviceId, created.text("originDeviceId"))
            assertEquals("r1", created.text("runId"))
            assertEquals("rt1", created.text("roundtripId"))
            assertEquals("a1", events(origin, "device_call.progress").last().payload.jsonObject.text("approvalId"))
            request("approvals/a1/resolve", """{"decision":"approve"}""", code = 403)
            val response = http.post("/v2/approvals/a1/resolve") {
                bearerAuth(phone.token)
                header("X-Amber-Surface", "app")
                contentType(ContentType.Application.Json)
                setBody("""{"decision":"approve","trustedForeground":true,"biometricVerified":true,
                    "actorDeviceId":"spoof","actorPlatform":"spoof"}""")
            }
            assertEquals(HttpStatusCode.OK, response.status)
        }
        f.restart()
        f.server {
            request("approvals/a1", token = other.token, code = 404)
            val poll = "mac/approvals/decisions/poll"
            val ids = """{"approvalIds":["a1","missing","a1"]}"""
            assertTrue(request(poll, ids, phone.token)["decisions"]!!.jsonArray.isEmpty())
            val decision = request(poll, ids, mac.token)["decisions"]!!.jsonArray.single().jsonObject
            assertEquals(request("approvals/a1", token = mac.token), decision)
            assertEquals("approved", decision.text("status"))
            assertEquals("false", decision.text("statusOnly"))
            assertEquals(phone.deviceId, decision.text("actorDeviceId"))
            assertEquals("ios", decision.text("actorPlatform"))
            assertEquals("true", decision.text("biometricVerified"))
            assertEquals("r1", decision.text("runId"))
            assertEquals("t1", decision.text("toolCallId"))
            val resumed = request("handoffs/rt1/progress", """{"phase":"running","approvalId":null,"revision":2}""", mac.token)
            assertEquals("running", resumed.text("phase"))
            assertEquals(JsonNull, resumed["approvalId"])
            request("handoff", """{"kind":"return_result","roundtripId":"rt1","host":"local",
                "targetDeviceId":"${phone.deviceId}","targetConversationId":"home","summary":"整理完成"}""", mac.token, 201)
        }
        f.restart()
        f.server {
            val snap = request("handoffs/rt1/status")
            assertEquals("completed", snap.text("phase"))
            assertEquals("整理完成", snap["result"]!!.jsonObject.text("summary"))
            val returned = events(origin, "handoff.created").single()
            val frame = state.resolveSseEvent(returned, origin)!!
            assertEquals("整理完成", frame.payload.jsonObject.text("summary"))
            val handoff = frame.payload.jsonObject.text("id")
            assertEquals(HttpStatusCode.OK, http.delete("/v2/handoff/$handoff") { bearerAuth(phone.token) }.status)
        }
        f.restart()
        f.server {
            assertNull(state.resolveSseEvent(events(origin, "handoff.created").single(), origin))
            assertEquals("completed", request("handoffs/rt1/status").text("phase"))
        }
    }

    @Test
    fun cancellationAndCompletionCloseOnlyLinkedApprovals() = Fixture().use { f ->
        f.server {
            val id = call()
            roundtrip()
            approval("callId", id)
            approval("roundtripId", "rt1", approvalId = "a2")
            assertEquals("waiting_approval", request("devices/calls/$id").text("phase"))
            assertTrue(state.deviceToolMailbox.cancelCall(id))
            assertEquals("cancelled", request("devices/calls/$id").text("phase"))
            assertEquals("cancelled", request("approvals/a1", token = mac.token).text("status"))
            assertEquals("a2", request("approvals/pending")["items"]!!.jsonArray.single().jsonObject.text("id"))
            request("handoffs/rt1/progress", """{"phase":"completed","revision":7}""", mac.token)
            assertTrue(request("approvals/pending")["items"]!!.jsonArray.isEmpty())
            assertEquals(2, events(origin, "approval.status_synced").size)
            assertTrue(events(executor, "approval.resolved").isEmpty())
        }
    }

    @Test
    fun waitingHeartbeatRenewsUntilUpperBoundAndExpiresApproval() = Fixture().use { f ->
        f.server {
            val id = call()
            approval("callId", id)
            repeat(10) { i ->
                time += 29 * 60_000L
                val updated = request("devices/calls/$id/progress",
                    """{"phase":"waiting_approval","approvalId":"a1","revision":${i+1}}""", mac.token)
                assertEquals("pending", updated.text("status"))
            }
            time += 10 * 60_000L
            assertEquals("failed", request("devices/calls/$id").text("phase"))
            assertEquals("expired", request("approvals/a1", token = mac.token).text("status"))
            assertEquals("expired", events(origin, "approval.status_synced").single().payload.jsonObject.text("status"))
        }
    }

    @Test
    fun unpairClosesPendingRoundtripAndLocalDecisionDoesNotResumeOwner() = Fixture().use { f ->
        f.server {
            roundtrip()
            approval("roundtripId", "rt1")
            request("approvals/a1/resolve", """{"decision":"approve"}""", mac.token)
            val local = request("approvals/a1", token = mac.token)
            assertEquals("true", local.text("statusOnly"))
            assertNull(local["actorDeviceId"])
            approval("roundtripId", "rt1", approvalId = "a2")
            assertTrue(state.unpairDevice(phone.deviceId))
            assertEquals("cancelled", request("approvals/a2", token = mac.token).text("status"))
        }
    }

    @Test
    fun workerBlockApprovalMarksOnlyItsOwnStep() = Fixture().use { f ->
        f.server {
            val mailbox = state.deviceToolMailbox
            mailbox.updateCapabilities(executor, DeviceCapabilitiesRequest(
                protocol = DeviceToolMailbox.PROTOCOL_VERSION, tools = listOf("block_run"),
                consent = mapOf("block_run" to true),
            )).getOrThrow()
            mailbox.registerSseConnection(mac.deviceId)
            val tool = DeviceToolInvokeExecutor(state, CloudMemoryStore(dir.resolve("memory")))
            coroutineScope {
                val worker = async(WorkerDeviceCallAuthContext("work:cloud-1", true, "home", phone.deviceId, "iPhone", "检查资料")) {
                    tool.executeDeviceCall(Json.parseToJsonElement("""{"deviceId":"${mac.deviceId}","tool":"block_run",
                        "stepId":"s3","stepTitle":"检查资料","arguments":{"name":"recipe__check","inputs":{}}}""").jsonObject)
                }
                val item = withTimeout(2_000) { mailbox.pollCalls(executor, 2).single() }
                assertEquals("home", item.originConversationId)
                assertEquals("work:cloud-1", item.workItemId)
                assertEquals(phone.deviceId, item.requesterDeviceId)
                val path = "devices/calls/${item.callId}"
                request("$path/progress", """{"phase":"running","revision":1,"steps":[]}""", mac.token)
                approval("callId", item.callId)
                val waiting = request(path)
                val step = waiting["steps"]!!.jsonArray.single().jsonObject
                assertEquals("s3", step.text("stepId"))
                assertEquals("waiting_approval", step.text("status"))
                val card = events(origin, "orchestration.step_updated").last().payload.jsonObject
                val tracked = card["payload"]!!.jsonObject["steps"]!!.jsonArray.single().jsonObject
                assertEquals("s3", tracked.text("stepId"))
                assertEquals("waiting_approval", tracked.text("status"))
                time += 60_000
                assertTrue(mailbox.isWorkerAwaitingMacTask("work:cloud-1"))
                request("approvals/a1/resolve", """{"decision":"deny"}""")
                assertEquals("rejected", request("approvals/a1", token = mac.token).text("status"))
                request("devices/self/calls/${item.callId}/result", """{"status":"error","result":{"message":"未获确认"}}""", mac.token)
                withTimeout(2_000) { worker.await() }
                assertEquals("failed", request(path).text("phase"))
            }
        }
    }

    @Test
    fun terminalProgressCannotReplaceValidatedResultOrReopenTask() = Fixture().use { f ->
        f.server {
            val id = call()
            approval("callId", id)
            val path = "devices/calls/$id"
            request("$path/progress", """{"phase":"completed","revision":8}""", mac.token)
            assertEquals("pending", request(path).text("status"))
            assertTrue(request("approvals/pending")["items"]!!.jsonArray.isEmpty())
            request("devices/self/calls/$id/result", """{"status":"ok","result":{"workItemId":"work:mac-1","summary":"完成"}}""", mac.token)
            val final = request(path)
            assertEquals("completed", final.text("status"))
            assertEquals("完成", final["result"]!!.jsonObject.text("summary"))
            request("$path/progress", """{"phase":"running","revision":99}""", mac.token)
            assertEquals(final, request(path))
        }
    }

    private companion object {
        fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.content
    }

    @Test fun requiredCapabilitiesAreRejectedBeforeAnyExecutionEvenOnLegacyRetry() = Fixture().use { f ->
        f.server {
            enableCollab()
            val calls = "devices/${mac.deviceId}/calls"
            for ((i,field) in listOf(""""requiredVersion":2""",""""requiredFeature":"collab_v2"""",
                    """"requiredFeatures":["summary","future"]""").withIndex()) {
                fun unsupported(body: String) = "{$field," + body.drop(1)
                val code = if (i == 0) "unsupported_delivery_version" else "unsupported_delivery_feature"
                val id = "rt$i"
                val call = "call$i"
                assertContains(request("handoff",unsupported(outbound(id)),code=409).toString(),code)
                assertContains(request(calls,unsupported(callBody(call)),code=409).toString(),code)
                assertContains(request("handoff",unsupported(result(id)),mac.token,409).toString(),code)
                assertContains(request("devices/self/calls/$call/result",unsupported("""{"status":"ok"}"""),mac.token,409)
                    .toString(),code)
                assertContains(request("cross-device/delivery/claim",unsupported("""{"taskId":"$id"}"""),code=409)
                    .toString(),code)
                assertNull(state.macMergeStore.reports.read(id))
                assertNull(state.macMergeStore.reports.read(call))
            }
            assertTrue(state.handoffStore.listLatestForTarget(executor).items.isEmpty())
            assertTrue(state.deviceToolMailbox.pollCalls(executor,0).isEmpty())
            request("devices/self/calls/future/result","""{"requiredVersion":2,"futureStatus":true}""",mac.token,409)
            request("handoff","""{"requiredFeature":"future","kind":{}}""",code=409)
            request("handoff",outbound("self").replace(mac.deviceId,phone.deviceId),code=400)
        }
        f.restart()
        f.server {
            collab = false
            request("handoff",outbound("rt0").replace(""""deliveryMode":"raw",""" ,""),code=409)
            request("devices/${mac.deviceId}/calls",callBody("call1"),code=409)
            enableCollab()
            val hint = """"requiredVersion":1,"requiredFeature":"collab_delivery_v1","extraHint":"ok","""
            request("handoff","{$hint"+outbound("ok").drop(1),code=201)
            request("handoff","{$hint"+result("ok").drop(1),mac.token,201)
            assertEquals("committed",state.macMergeStore.reports.read("ok")?.state)
            request("devices/${mac.deviceId}/calls","{$hint"+callBody("valid").drop(1))
            request("devices/self/calls/valid/result","""{$hint"status":"ok","result":{"summary":"ok"}}""",mac.token)
        }
    }

    @Test fun unacknowledgedQueuedHandoffAloneSurvivesRestart() = Fixture().use { f ->
        lateinit var original: JsonObject
        f.server {
            enableCollab()
            original = request("handoff",outbound("keep"),code=201)
            val ack = request("handoff",outbound("ack"),code=201)
            assertEquals(200,http.delete("/v2/handoff/${ack.text("id")}") { bearerAuth(mac.token) }.status.value)
            request("handoff",outbound("running"),code=201)
            request("handoffs/running/progress","""{"phase":"running","revision":1}""",mac.token)
        }
        f.restart()
        f.server {
            val packet = request("cross-device/inbox",token=mac.token).getValue("handoffs").jsonArray.single().jsonObject
            for (key in listOf("id","deliveryId","eventId","summary")) assertEquals(original[key],packet[key])
            assertEquals(original,request("handoff",outbound("keep"),code=201))
        }
        f.time += HandoffStore.TTL_SECONDS * 1000L + 1
        f.restart()
        assertTrue(f.state.handoffStore.listLatestForTarget(f.executor).items.isEmpty())
    }

    @Test fun lateBodySignalsReadinessOnceAndCorrectsTimeoutAfterPrune() = Fixture().use { f ->
        f.server {
            enableCollab()
            val reports = state.macMergeStore.reports
            for ((id,mode) in listOf("first" to "summary","second" to "silent","timeout" to "silent","late" to "silent")) {
                val created = request("handoff",outbound(id,mode),code=201)
                val delivery = created.text("deliveryId")
                if (id == "late" || id == "timeout") {
                    request("handoffs/$id/progress","""{"phase":"running","revision":10}""",mac.token)
                    time += IDLE_MS + 1
                    state.deviceToolMailbox.expireStaleCalls()
                    assertEquals("failed",reports.detail(phone.deviceId,id)?.text("phase"))
                    if (id == "late") {
                        time += TASK_RETENTION_MS + 1
                        state.macMergeStore.pruneTasks(time)
                        assertNull(state.macMergeStore.readTask(id,time))
                    }
                } else request("handoffs/$id/progress","""{"phase":"completed","revision":10}""",mac.token)
                assertEquals("waiting",reports.read(id)?.state)
                val before = reports.detail(phone.deviceId,id)!!.getValue("branches").jsonArray.single().jsonObject
                    .getValue("timeline").jsonArray.last().jsonObject.text("revision").toLong()
                val seq = state.eventBus.latestEventSeq()
                repeat(2) { request("handoff",result(id),mac.token,201) }
                val frames = state.eventBus.replayAfter(origin,seq,setOf(CrossDeviceEventBus.EVENT_DEVICE_CALL_PROGRESS))
                    as EventReplayResult.Events
                val ready = state.resolveSseEvent(frames.events.single().envelope,origin,wantsReports=true)!!.payload.jsonObject
                assertEquals(delivery,ready.text("deliveryId"))
                assertEquals("completed",ready.text("phase"))
                assertEquals(before + 1,ready.text("revision").toLong())
                assertEquals(before + 1,reports.read(id)?.resultRevision)
                assertEquals(if (mode == "silent") "committed" else "ready", ready.text("state"))
                assertFalse("private $id" in ready.toString())
                assertFalse(JsonPrimitive("pending") in reports.detail(phone.deviceId,id)!!.getValue("buckets").jsonArray)
                assertTrue(state.handoffStore.listLatestForTarget(origin).items.isEmpty())
                if (id == "late") {
                    val cmd = ReportCommand(id,1,delivery,0)
                    reports.transition(phone.deviceId,"project",cmd) { time }
                    reports.transition(phone.deviceId,"ack",cmd) { time }
                    assertEquals(1,reports.pruneCenter(time+101,100))
                }
            }
        }
    }

    @Test fun callWriteFailureLeavesMailboxRetryableAndExpiredReplayUsesEnvelope() = Fixture().use { f ->
        f.server {
            enableCollab()
            val path = "devices/${mac.deviceId}/calls"
            val call = request(path,callBody("run","summary"))
            val mailbox = state.deviceToolMailbox
            val reports = state.macMergeStore.reports
            val accepted = DeviceCallResultRequest("accepted",buildJsonObject { put("accepted",true); put("workItemId","w1") })
            val done = DeviceCallResultRequest("ok",buildJsonObject { put("workItemId","w1"); put("summary","private") })
            fun submit(req: DeviceCallResultRequest) = mailbox.submitResult(executor,"run",req)
            BundledSQLiteDriver().open(dir.resolve("orchestration.db").path).use { db ->
                fun rejectWrite(block: () -> Unit) {
                    db.execSQL("""CREATE TRIGGER reject_write BEFORE UPDATE ON report_delivery
                        BEGIN SELECT RAISE(ABORT,'injected failure'); END""")
                    try { assertFails { block() } } finally { db.execSQL("DROP TRIGGER reject_write") }
                }
                rejectWrite { submit(accepted) }
                assertNull(reports.resolve("work_item_id","w1"))
                assertFalse(assertIs<DeviceCallSubmitOutcome.Accepted>(submit(accepted)).replayed)
                assertTrue(assertIs<DeviceCallSubmitOutcome.Accepted>(submit(accepted)).replayed)
                rejectWrite { mailbox.cancelCall("run") }
                rejectWrite { submit(done) }
                assertEquals("waiting", reports.read("run")?.state)
                assertFalse(assertIs<DeviceCallSubmitOutcome.Accepted>(submit(done)).replayed)
                assertTrue(assertIs<DeviceCallSubmitOutcome.Accepted>(submit(done)).replayed)
                request(path,callBody("expires"))
                time += MAX_TASK_MS + 1
                rejectWrite { mailbox.expireStaleCalls() }
                assertEquals("waiting",reports.read("expires")?.state)
                mailbox.expireStaleCalls()
                assertEquals("committed",reports.read("expires")?.state)
            }
            assertEquals("ready", reports.read("run")?.state)
            time += TASK_RETENTION_MS + 1
            mailbox.expireStaleCalls()
            assertNull(state.macMergeStore.readTask("run",time))
            val replay = request(path,callBody("run","summary"))
            assertEquals("completed",replay.text("status"))
            for (key in listOf("deliveryId","taskId","owner","executor","deliveryMode")) assertEquals(call[key],replay[key])
            assertFalse("private" in replay.toString())
            val legacy = gatewayJson.decodeFromString<ReportStart>(callBody("legacy")).copy(aliases=ReportAliases(callId="legacy"))
            reports.transaction { reports.register(legacy,false,time) }
            request(path,callBody("legacy"),code=409)
        }
    }

    @Test fun rollbackPreservesSummaryLeasesFailReplayAndPreparedRecovery() = Fixture().use { f ->
        val ids = mutableMapOf<String,String>()
        fun body(id: String, epoch: Int, key: String) = """{"taskId":"$id","resultVersion":1,"deliveryId":"${ids[id]}",
            "claimEpoch":$epoch,"claimRequestId":"$key","answerRef":"answer-$id","extraHint":"ok"}"""
        val path = "cross-device/delivery"
        f.server {
            enableCollab()
            for (id in listOf("waiting","ready","prepared")) {
                ids[id] = request("handoff",outbound(id,"summary"),code=201).text("deliveryId")
                if (id != "waiting") request("handoff",result(id),mac.token,201)
            }
            request("$path/claim",body("prepared",0,"first"))
            request("$path/prepare",body("prepared",1,"first"))
        }
        f.time += ReportDeliveryStore.LEASE_MS + 1
        f.restart()
        f.state.collabDeliveryEnabled = false
        f.server {
            request("handoff",outbound("new","summary"),code=409)
            request("$path/claim",body("ready",0,"wrong"),mac.token,409)
            request("handoff",result("waiting"),mac.token,201)
            for (id in ids.keys) {
                var epoch = if (id == "prepared") 1 else 0
                if (id == "ready") {
                    request("$path/claim",body(id,0,"attempt"))
                    val failed = body(id,1,"attempt")
                    val first = request("$path/fail",failed)
                    assertEquals(first,request("$path/fail",failed))
                    assertEquals("ready",first.text("state"))
                    assertNull(first["claimRequestId"])
                    assertEquals(JsonPrimitive(true),first["summaryFailed"])
                    assertEquals(JsonPrimitive(true),request("$path?taskId=$id")["summaryFailed"])
                    request("$path/fail",body(id,1,"wrong"),code=409)
                    epoch++
                }
                val claim = body(id,epoch,"retry")
                val claimed = request("$path/claim",claim)
                assertEquals(claimed,request("$path/claim",claim))
                assertEquals(JsonPrimitive(false),claimed["summaryFailed"])
                if (id == "ready") request("$path/fail",body(id,1,"attempt"),code=409)
                val cmd = body(id,epoch+1,"retry")
                for (action in listOf("prepare","commit","project","ack")) request("$path/$action",cmd)
                assertEquals("acked",request("$path?taskId=$id").text("state"))
            }
        }
    }

    @Test fun cancelledHandoffDoesNotRestartOrRemainRunning() = Fixture().use { f ->
        f.server {
            enableCollab()
            request("handoff",outbound("cancel"),code=201)
            assertTrue(state.unpairDevice(mac.deviceId))
        }
        f.restart()
        val detail = assertNotNull(f.state.macMergeStore.reports.detail(f.phone.deviceId,"cancel"))
        assertEquals("cancelled",detail.text("phase"))
        assertEquals("waiting",detail.text("state"))
        assertEquals(listOf(JsonPrimitive("sent")),detail.getValue("buckets").jsonArray.toList())
        assertEquals(JsonNull,detail.getValue("branches").jsonArray.single().jsonObject["result"])
    }

    @Test fun taskRelaysAreDownloadableWithoutFileEventsPushOrInboxEvenBeforeResult() = Fixture().use { f ->
        f.server {
            enableCollab()
            val sent = java.util.concurrent.CopyOnWriteArrayList<PushMessagePayload>()
            state.pushSender = PushSender { sent.add(it); Result.success(Unit) }
            assertEquals(200,state.registerPushToken(origin,"relay-test-token","sandbox").first)
            request("devices/${mac.deviceId}/calls",callBody("pdf","silent"))
            request("handoff",outbound("return","silent"),code=201)
            val bytes = java.util.Base64.getEncoder().encodeToString(ByteArray(100 * 1024) { 42 })
            suspend fun upload(fields: String, kind: String = "file", mime: String = "application/pdf") =
                request("relay/items","""{"kind":"$kind","mimeType":"$mime","targetDeviceId":"${phone.deviceId}",
                    "dataBase64":"$bytes","ttlSeconds":1,$fields}""",mac.token,201)
            suspend fun ids(path: String, key: String) = request(path).getValue(key).jsonArray.map { it.jsonObject.text("id") }
            suspend fun verifyOrdinaryFiles(expected: List<String>) {
                assertEquals(expected,sent.filter { it.type == "relay" }.map { it.relayId })
                assertEquals(expected,events(origin,CrossDeviceEventBus.EVENT_RELAY_CREATED).map { it.payload.jsonObject.text("id") })
                assertEquals(expected,state.deviceEventBus.pollEvents(origin,waitSeconds=0).events
                    .filter { it.type == DeviceEventTypes.RELAY_CREATED }.map { it.entityId })
                assertEquals(expected.toSet(),ids("cross-device/inbox","relayItems").toSet())
                assertEquals(expected.toSet(),ids("relay/items?targetSelf=true","items").toSet())
                assertEquals(expected.toSet(),ids("relay/items","items").toSet())
            }
            val artifact = upload(""""scope":"collaboration","taskId":"pdf","silent":true""")
            val legacy = upload(""""text":"随跨端消息送达的附件"""")
            for (marker in listOf(""""scope":"collaboration"""", """"purpose":"collaboration"""",
                    """"taskId":"other-task"""", """"silent":true""", """"deliveryMode":"silent"""")) {
                val item = upload(marker)
                assertEquals("collaboration",item.text("scope"))
                assertEquals(100 * 1024,item.text("byteSize").toInt())
            }
            verifyOrdinaryFiles(emptyList())
            assertEquals("pdf",artifact.text("taskId"))
            for (item in listOf(artifact,legacy)) {
                assertEquals("collaboration",item.text("scope"))
                val path = "relay/items/${item.text("id")}"
                val full = request(path)
                assertEquals(bytes,full.text("dataBase64"))
                assertEquals("collaboration",full.text("scope"))
                request(path,token=other.token,code=404)
            }
            val pdf = artifact.text("id")
            val handoff = legacy.text("id")
            request("devices/self/calls/pdf/result",
                """{"status":"ok","result":{"attachments":[{"relayId":"$pdf","name":"report.pdf"}]}}""",mac.token)
            request("handoff",result("return").dropLast(1) + ""","messages":[{"role":"assistant","text":"file",
                "attachments":[{"relayId":"$handoff","mimeType":"application/pdf"}]}]}""",mac.token,201)
            time += 2000
            for ((task,id) in listOf("pdf" to pdf,"return" to handoff)) {
                val branch = request("cross-device/tasks/detail?taskId=$task").getValue("branches").jsonArray.single().jsonObject
                assertEquals(JsonPrimitive(id),branch.getValue("attachmentRefs").jsonArray.single())
                assertEquals(bytes,request("relay/items/$id").text("dataBase64"))
            }
            verifyOrdinaryFiles(emptyList())
            val file = upload(""""filename":"report.pdf"""")
            val recording = upload(""""filename":"recording.mp4"""","video","video/mp4")
            assertFalse("scope" in file || "taskId" in file || "scope" in recording)
            verifyOrdinaryFiles(listOf(file.text("id"),recording.text("id")))
        }
    }
}

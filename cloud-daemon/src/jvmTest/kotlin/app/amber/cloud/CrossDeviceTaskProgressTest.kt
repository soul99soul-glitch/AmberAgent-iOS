package app.amber.cloud

import app.amber.cloud.gateway.*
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
}

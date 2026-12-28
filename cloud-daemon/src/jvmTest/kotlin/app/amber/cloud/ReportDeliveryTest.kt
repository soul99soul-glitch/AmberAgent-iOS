package app.amber.cloud

import app.amber.cloud.gateway.*
import app.amber.cloud.orchestration.*

import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.http.*
import io.ktor.server.testing.testApplication
import kotlinx.serialization.json.*
import java.nio.file.Files
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.Executors
import kotlin.test.*

class ReportDeliveryTest {
    private fun start(mode: String) = ReportStart("t", "execute:t", ReportOrigin("origin","conv"), "mac", mode)

    @Test fun twoConnectionsFenceExpiredWritersAndKeepThePreparedAnswer() {
        val dir = Files.createTempDirectory("report-race").toFile()
        try {
            MacGatewayMergeStore(dir).use { first ->
                MacGatewayMergeStore(dir).use { second ->
                    val store = first.reports
                    val row = store.transaction {
                        val registered = store.register(start("summary"), true, 1)
                        store.seal(registered, "result:t", "ref", null, 2)
                        registered
                    }
                    fun command(id: String, epoch: Long) = ReportCommand("t",1,row.deliveryId,epoch,id)
                    val pool = Executors.newFixedThreadPool(2)
                    val barrier = CyclicBarrier(2)
                    val winner = try {
                        listOf(first,second).mapIndexed { index, instance ->
                            pool.submit<ReportRecord?> {
                                barrier.await()
                                try { instance.reports.transition("origin","claim",command("r$index",0)) { 3 } }
                                catch (_: ReportConflict) { null }
                            }
                        }.mapNotNull { it.get() }.single()
                    } finally { pool.shutdownNow() }
                    val request = checkNotNull(winner.claimRequestId)
                    assertEquals(1L,winner.claimEpoch)
                    assertEquals(winner,store.transition("origin","claim",command(request,0)) { 4 })
                    val old = command(request,1).copy(answerRef = "answer")
                    val now = checkNotNull(winner.leaseUntilMs)
                    store.transition("origin","prepare",old) { now-1 }
                    assertFailsWith<ReportConflict> { store.transition("origin","commit",old) { now } }
                    assertFailsWith<ReportConflict> { store.transition("mac","claim",command("r3",1)) { now } }
                    val next = store.transition("origin","claim",command("r3",1)) { now }
                    assertEquals(2L,next.claimEpoch)
                    assertEquals("answer",next.answerRef)
                    assertFailsWith<ReportConflict> { store.transition("origin","commit",old) { now+1 } }
                    val fresh = command("r3",2).copy(answerRef="answer")
                    store.transition("origin","prepare",fresh) { now+1 }
                    val committed = store.transition("origin","commit",fresh) { now+2 }
                    assertEquals(committed,store.transition("origin","commit",fresh) { now+3 })
                    assertFailsWith<ReportConflict> { store.transition("origin","claim",command("r4",2)) { now*4 } }
                    store.transition("origin","project",fresh) { now+4 }
                    assertEquals("acked",store.transition("origin","ack",fresh) { now+5 }.state)
                }
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun rawSurvivesPruneAndRestartAndCannotBeReplaced() {
        val dir = Files.createTempDirectory("report-replay").toFile()
        try {
            val task = StoredTask(TaskSnapshot("t",callId="t",conversationId="conv",originDeviceId="origin",
                targetDeviceId="mac",targetDeviceName="Mac",startedAtMs=1,status="completed",finishedAtMs=5),
                500,tool="mac_run_task",report=start("raw").copy(aliases=ReportAliases(callId="t")))
            val initial = MacGatewayMergeStore(dir).use { store ->
                repeat(10) { store.writeTask(task,buildJsonObject { put("value",it) }) }
                val row = assertNotNull(store.reports.read("t"))
                assertEquals("committed",row.state)
                assertEquals(0L,row.claimEpoch)
                assertEquals(row.resultRef,row.answerRef)
                store.pruneTasks(TASK_RETENTION_MS + 1000)
                assertNull(store.taskResult("t"))
                row
            }
            MacGatewayMergeStore(dir).use { store ->
                assertEquals(initial,store.reports.read("t"))
                assertEquals(0,store.reports.result(initial)!!.jsonObject.getValue("value").jsonPrimitive.int)
                assertEquals("t",store.reports.resolve("call_id","t"))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun capabilityOptOutAndOrdinaryChatRemainCompatible() = testApplication {
        val dir = Files.createTempDirectory("report-chat").toFile()
        val state = CloudGatewayState(dir)
        try {
            val phone = state.pairDevice(secret=state.issuePairingTicket(),platform="ios",deviceName="phone")
                as CloudGatewayState.PairResult.Success
            application { configureCloudGateway(state) }
            suspend fun features() = client.get("/v2/devices/capabilities") {
                bearerAuth(phone.token)
            }.headers[REPORT_FEATURE_HEADER]
            assertEquals(COLLAB_DELIVERY,features())
            state.collabDeliveryEnabled = false
            assertNull(features())
            fun item(id: String, scope: String?, kind: String?) = buildJsonObject {
                put("clientMessageId",id); put("conversationKey","primary"); put("role","assistant")
                put("text","same"); put("createdAtMs",1)
                if (scope != null) put("scope",scope)
                if (kind != null) put("messageKind",kind)
            }
            val batch = buildJsonObject { put("messages",JsonArray(listOf(item("a","external",null),
                item("b","collaboration","final"),item("c",null,"raw_result"),item("d",null,null),
                item("d",null,null),item("e","chat","final")))) }
            val response = client.post("/v2/sync/messages") {
                bearerAuth(phone.token)
                contentType(ContentType.Application.Json)
                setBody(batch.toString())
            }
            assertEquals(HttpStatusCode.OK,response.status)
            val receipt = gatewayJson.decodeFromString<ChatReceipt>(response.bodyAsText())
            assertEquals(3,receipt.results.count { it.status == "rejected" })
            assertEquals(2,receipt.accepted)
            assertEquals(1,receipt.deduplicated)
            assertEquals(listOf("d","e"),state.chatSyncStore.page(0,20).items.map { it.clientMessageId })
        } finally { state.close(); dir.deleteRecursively() }
    }

    @Test fun negotiatedRoundtripAndCallShareOnePersistentReportPerTask() = testApplication {
        val dir = Files.createTempDirectory("report-http").toFile()
        val state = CloudGatewayState(dir)
        try {
            fun pair(platform: String) = state.pairDevice(state.issuePairingTicket(), platform, platform)
                as CloudGatewayState.PairResult.Success
            val phone = pair("ios")
            val mac = pair("macos")
            val owner = phone.deviceId
            val target = mac.deviceId
            val executor = state.loadDevicesStrict().single { it.id == target }
            application { configureCloudGateway(state) }
            suspend fun request(
                path: String, body: String? = null, token: String = phone.token, code: Int = 200, v1: Boolean = true,
            ): JsonObject {
                val response = client.request("/v2/$path") {
                    bearerAuth(token)
                    if (v1) header(REPORT_FEATURE_HEADER, COLLAB_DELIVERY)
                    if (body != null) {
                        method = HttpMethod.Post
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                }
                val payload = response.bodyAsText()
                assertEquals(code, response.status.value, "$path $payload")
                return Json.parseToJsonElement(payload).jsonObject
            }
            fun JsonObject.text(key: String) = getValue(key).jsonPrimitive.content
            fun start(id: String) = """"taskId":"$id","eventId":"begin-$id","origin":{"deviceId":"$owner",
                "conversationId":"home"},"executor":"$target","scope":"collaboration","messageKind":"execute""""
            val outbound = """{${start("rt")},"kind":"continue","host":"local","sourceConversationId":"home",
                "autoReturn":true,"roundtripId":"rt","targetDeviceId":"$target","summary":"same"}"""
            request("handoff", outbound.replace(owner,target), code = 400)
            val sent = request("handoff", outbound, code = 201)
            val id = sent.text("deliveryId")
            val retried = request("handoff", outbound, code = 201)
            assertEquals(sent, retried)
            assertEquals(sent.text("id"), gatewayJson.decodeFromJsonElement<HandoffItem>(retried).id)
            val inbox = request("cross-device/inbox", token = mac.token)["handoffs"]!!.jsonArray.single().jsonObject
            assertEquals(id,inbox.text("deliveryId"))
            assertEquals(HttpStatusCode.OK, client.delete("/v2/handoff/${sent.text("id")}") { bearerAuth(mac.token) }.status)
            val afterAck = request("handoff", outbound, code = 201)
            assertEquals(sent.text("id"), gatewayJson.decodeFromJsonElement<HandoffItem>(afterAck).id)
            assertTrue(request("cross-device/inbox", token = mac.token)["handoffs"]!!.jsonArray.isEmpty())
            assertFalse("deliveryId" in request("handoffs/rt/status", v1=false))
            request("handoffs/rt/progress", """{"phase":"completed","revision":9}""", mac.token)
            val lookup = "cross-device/delivery?taskId=rt"
            assertEquals("waiting", request(lookup).text("state"))
            request(lookup, token=mac.token, code=404)
            val result = """{"kind":"return_result","taskId":"rt","roundtripId":"rt","targetDeviceId":"$owner",
                "targetConversationId":"home","summary":"same","eventId":"result-rt","messageKind":"raw_result"}"""
            request("handoff",result.replace("home","other"),mac.token,409)
            val replies = List(10) { request("handoff",result,mac.token,201).text("id") }
            assertEquals(1,replies.distinct().size)
            val committed = request(lookup)
            assertEquals("result-rt",committed.text("eventId"))
            assertEquals("committed",committed.text("state"))
            val status = request("handoffs/rt/status")
            assertEquals(id,status.text("deliveryId"))
            assertEquals(committed["revision"],status["revision"])
            assertEquals(committed,request("cross-device/delivery?deliveryId=$id"))
            val received = request("cross-device/inbox")["handoffs"]!!.jsonArray.single().jsonObject
            assertEquals(id,received.text("deliveryId"))
            assertEquals("result-rt",received.text("eventId"))
            assertEquals(committed["revision"],received["revision"])
            val origin = state.loadDevicesStrict().single { it.id == owner }
            val stream = state.eventBus.replayAfter(origin, 0L, setOf("handoff.created")) as EventReplayResult.Events
            val replay = state.resolveSseEvent(stream.events.single().envelope, origin, wantsReports = true)!!
            assertEquals(received["eventId"], replay.payload.jsonObject["eventId"])
            assertEquals(id,replay.payload.jsonObject.text("deliveryId"))
            val mailbox = state.deviceToolMailbox
            mailbox.updateCapabilities(executor,DeviceCapabilitiesRequest(protocol=DeviceToolMailbox.PROTOCOL_VERSION,
                tools=listOf("mac_run_task"),consent=mapOf("mac_run_task" to true))).getOrThrow()
            mailbox.registerSseConnection(target)
            val call = """{${start("run")},"tool":"mac_run_task","conversationId":"home","arguments":{"task":"same"}}"""
            val ticket = request("devices/$target/calls",call)
            assertNotEquals(id,ticket.text("deliveryId"))
            assertEquals(ticket.text("callId"),request("devices/$target/calls",call).text("callId"))
            request("devices/self/calls/run/result","""{"status":"accepted","result":{"accepted":true,"workItemId":"w1"}}""",mac.token)
            suspend fun byWork(): JsonObject {
                val row = request("cross-device/delivery?workItemId=w1")
                assertEquals("w1",row.getValue("aliases").jsonObject.text("workItemId"))
                for (key in listOf("taskId=run","deliveryId=${ticket.text("deliveryId")}")) {
                    assertEquals(row["deliveryId"],request("cross-device/delivery?$key")["deliveryId"])
                }
                return row
            }
            assertEquals("waiting",byWork().text("state"))
            request("devices/self/calls/run/result","""{"status":"ok","eventId":"answer-run",
                "result":{"workItemId":"w1","summary":"same"}}""",mac.token)
            assertEquals("answer-run",byWork().text("eventId"))
            val reports = state.macMergeStore.reports
            reports.transaction { reports.alias("work_item_id","w1","other") }
            request("cross-device/delivery?workItemId=w1",code=404)
            state.collabDeliveryEnabled = false
            request("handoff",outbound.replace("rt","rt2"),code=409)
            val cmd = """{"taskId":"rt","resultVersion":1,"deliveryId":"$id","claimEpoch":0}"""
            request("cross-device/delivery/project",cmd,mac.token,409)
            assertEquals("projected",request("cross-device/delivery/project",cmd).text("state"))
            assertEquals("acked",request("cross-device/delivery/ack",cmd).text("state"))
            val legacy = request("handoff", """{"kind":"continue","sourceConversationId":"home",
                "targetDeviceId":"$target","summary":"same","autoReturn":true,"roundtripId":"legacy"}""",
                code = 201, v1 = false)
            assertFalse("deliveryId" in legacy)
            state.collabDeliveryEnabled = true
            assertFalse("deliveryId" in request("handoffs/legacy/status"))
            assertEquals(id,request(lookup).text("deliveryId"))
            assertEquals("acked",request(lookup).text("state"))
        } finally { state.close(); dir.deleteRecursively() }
    }

    @Test fun nativeSettlementUsesKnownWorkItemWithoutDuplicatingTheAnswer() {
        val dir = Files.createTempDirectory("report-dialogue").toFile()
        try {
            MacGatewayMergeStore(dir).use { gateway ->
                CloudOrchestrationStore(dir).use { store ->
                    val reports = gateway.reports
                    val registered = reports.transaction {
                        reports.register(ReportStart("t","execute:t",ReportOrigin("origin","conv","input"),"cloud",
                            aliases=ReportAliases(requestId="request",workItemId="work")),true,1)
                    }
                    val input = DialogueInput("input","origin","request","message","text","topic",conversationId="conv")
                    store.dialogue.accept(input,"fp")
                    val event = DialogueEvent("result:work", DialogueEventKinds.TASK_RESULT,"assistant","done","topic",
                        workItemId="work",conversationId="conv",causedByInputId=input.id,causedByRequestId=input.requestId)
                    assertTrue(store.dialogue.append(event))
                    assertFalse(store.dialogue.append(event))
                    assertNull(reports.resolve("request_id","request"))
                    assertEquals("request", reports.read("t")?.start?.aliases?.requestId)
                    assertNull(reports.read("work"))
                    assertEquals(registered.deliveryId,reports.read("t")?.deliveryId)
                    assertEquals("dialogue:result:work",reports.read("t")?.resultRef)
                }
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun deviceWorkAliasesCannotClaimNativePrivateResultsOrSeeTheirDetails() {
        val dir = Files.createTempDirectory("native-isolation").toFile()
        try {
            MacGatewayMergeStore(dir).use { gateway ->
                val reports = gateway.reports
                CloudOrchestrationStore(dir).use { store ->
                    val input = DialogueInput("input","origin","request","message","secret request","topic",
                        conversationId="conv",privateAudienceOnly=true,collabDelivery=true)
                    store.dialogue.accept(input,"fp")
                    for ((task,work) in listOf("device" to "w1","w2" to "w2")) {
                        val device = reports.transaction {
                            reports.register(start("raw").copy(taskId=task,eventId="execute:$task",
                                aliases=ReportAliases(workItemId=work)),true,1)
                        }
                        // mac_run_task defaults to result:<taskId> when the device omits its event ID.
                        if (task == work) reports.transaction {
                            assertTrue(reports.seal(device,"result:$task","task:$task",JsonPrimitive("public"),2))
                        }
                        val event = DialogueEvent("result:$work",DialogueEventKinds.TASK_RESULT,"assistant","secret answer","topic",
                            workItemId=work,conversationId="conv",causedByInputId=input.id,causedByRequestId=input.requestId,
                            privateAudienceOnly=true,audienceOwnerId="origin",outcome="completed")
                        assertTrue(store.dialogue.append(event))
                        assertEquals(if (task == work) "committed" else "waiting",reports.read(task)?.state)
                        assertFalse("secret" in reports.detail("mac",task).toString())
                        val native = assertNotNull(reports.nativeResult(event.id))
                        assertNotEquals(device.deliveryId,native.deliveryId)
                        assertEquals("cloud",native.start.executor)
                        assertEquals(input.id,native.start.origin.anchorMessageId)
                        assertNull(reports.detail("mac",native.start.taskId))
                        assertContains(reports.detail("origin",native.start.taskId).toString(),"secret answer")
                        val item = gatewayJson.encodeToJsonElement(event).jsonObject
                        assertEquals(JsonPrimitive(native.deliveryId),reports.decorateDialogue(item,"origin")["deliveryId"])
                        assertNull(reports.decorateDialogue(item,"mac")["deliveryId"])
                        if (task != work) reports.transaction {
                            assertTrue(reports.seal(device,"device:$work","task:$task",JsonPrimitive("public"),2))
                        }
                        assertEquals("task:$task",reports.read(task)?.resultRef)
                        // Even a pre-fix row pointing at this private event cannot expose it to the executor.
                        reports.transaction {
                            reports.write("UPDATE report_delivery SET result_ref=? WHERE delivery_id=?","dialogue:${event.id}",device.deliveryId)
                        }
                        assertFalse("secret" in reports.detail("mac",task).toString())
                    }
                }
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun nativeBranchesRetainRequestAndAttachmentsAndMigrateOutcomeWithoutReplay() {
        val dir = Files.createTempDirectory("native-branches").toFile()
        try {
            MacGatewayMergeStore(dir).use { gateway ->
                val reports = gateway.reports
                var clock = 10L
                val relay = RelayStore(clockMs={ clock },maxItems=1)
                relay.isReferenced = reports::protectsRelay
                val owner = PairedDevice("origin","Phone","ios","unused",pairedAt=0.0,lastSeenAt=0.0)
                val request = RelayItemCreateRequest(kind="file",mimeType="text/plain",text="original",ttlSeconds=1)
                val id = (relay.create(owner,request) as RelayCreateOutcome.Created).metadata.id
                val phases = listOf("completed","failed","cancelled")
                CloudOrchestrationStore(dir).use { store ->
                    val input = DialogueInput("input","origin","request","message","prompt","topic",conversationId="conv",
                        collabDelivery=true,attachments=listOf(DialogueAttachmentMeta(id,"text/plain","input.txt")))
                    store.dialogue.accept(input,"fp")
                    for (work in phases.reversed()) {
                        assertTrue(store.dialogue.append(DialogueEvent("result:$work",DialogueEventKinds.TASK_RESULT,
                            "assistant","answer","topic",workItemId=work,conversationId="conv",causedByInputId=input.id,
                            causedByRequestId=input.requestId,outcome=work,
                            attachments=listOf(DialogueAttachmentMeta("out-$work","image/png")))))
                    }
                    assertNull(reports.resolve("request_id","request"))
                    for (work in phases) {
                        val row = assertNotNull(reports.read(work))
                        assertEquals("request",row.envelope().getValue("aliases").jsonObject.getValue("requestId").jsonPrimitive.content)
                        val detail = assertNotNull(reports.detail("origin",work))
                        assertEquals(JsonPrimitive(false),detail["aliasConflict"])
                        assertEquals(JsonPrimitive(work),detail["phase"])
                        val branch = detail.getValue("branches").jsonArray.single().jsonObject
                        assertContains(branch.getValue("request").toString(),"input.txt")
                        assertEquals(setOf(id,"out-$work"),branch.getValue("attachmentRefs").jsonArray.map { it.jsonPrimitive.content }.toSet())
                    }
                    clock += 2000
                    assertNotNull(relay.get(id,owner))
                    assertIs<RelayCreateOutcome.Invalid>(relay.create(owner,request))
                    reports.transaction {
                        reports.write("UPDATE report_delivery SET phase=NULL WHERE task_id='failed'")
                        reports.alias("request_id","request","failed")
                        reports.alias("request_id","request","completed")
                    }
                }
                CloudOrchestrationStore(dir).use { store ->
                    assertEquals(3,store.dialogue.page(0,100).items.count { it.kind == DialogueEventKinds.TASK_RESULT })
                    val page = reports.page("origin","tasks",null,10)
                    assertEquals(phases.toSet(),page.getValue("items").jsonArray.map { it.jsonObject.getValue("phase").jsonPrimitive.content }.toSet())
                    assertNull(reports.resolve("request_id","request"))
                    assertEquals(JsonPrimitive(false),reports.detail("origin","failed")?.get("aliasConflict"))
                    for (work in phases) {
                        val cmd = ReportCommand(work,1,reports.read(work)!!.deliveryId,0)
                        reports.transition("origin","project",cmd) { clock }
                        reports.transition("origin","ack",cmd) { clock }
                    }
                    assertEquals(2,reports.pruneCenter(clock + 101,100))
                    assertEquals(JsonNull,reports.detail("origin","failed")?.get("prunedAtMs"))
                }
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun attachmentPreparationAndRemovalNeverWaitOnEachOthersWriter() {
        val dir = Files.createTempDirectory("relay-order").toFile()
        val threads = Executors.newFixedThreadPool(2)
        try {
            MacGatewayMergeStore(dir).use { gateway ->
                CloudOrchestrationStore(dir).use { store ->
                    val reports = gateway.reports
                    val relay = RelayStore()
                    val owner = PairedDevice("origin","Phone","ios","unused",pairedAt=0.0,lastSeenAt=0.0)
                    val request = RelayItemCreateRequest(kind="file",mimeType="text/plain",text="original")
                    val id = (relay.create(owner,request) as RelayCreateOutcome.Created).metadata.id
                    val other = (relay.create(owner,request) as RelayCreateOutcome.Created).metadata.id
                    val row = reports.transaction {
                        reports.register(start("raw"),true,1).also {
                            reports.recordAttachments(it.deliveryId,buildJsonObject { put("relayId",id) })
                        }
                    }
                    relay.isReferenced = reports::protectsRelay
                    val preparing = CountDownLatch(1)
                    val removing = CountDownLatch(1)
                    val relayRead = CountDownLatch(1)
                    relay.onRemoved = {
                        removing.countDown()
                        assertTrue(relayRead.await(3,TimeUnit.SECONDS))
                        reports.markMissingAttachments(it)
                    }
                    val admission = threads.submit {
                        val input = DialogueInput("input","origin","request","message","text","topic")
                        store.dialogue.accept(input,"fp",prepare = { pending ->
                            preparing.countDown()
                            assertTrue(removing.await(3,TimeUnit.SECONDS))
                            assertNotNull(relay.get(other,owner))
                            relayRead.countDown()
                            pending.copy(attachments=listOf(DialogueAttachmentMeta(other,"text/plain")))
                        })
                        assertTrue(store.dialogue.accept(input,"fp",prepare={ error("duplicate attachment") }).second)
                    }
                    val deletion = threads.submit {
                        assertTrue(preparing.await(3,TimeUnit.SECONDS))
                        reports.transaction { assertTrue(reports.seal(row,"result:t","task:t",JsonPrimitive("done"),2)) }
                        assertTrue(relay.delete(id,owner))
                    }
                    admission.get(8,TimeUnit.SECONDS)
                    deletion.get(8,TimeUnit.SECONDS)
                    assertEquals(JsonPrimitive(true),reports.detail("origin","t")?.get("missingAttachment"))
                }
            }
        } finally { threads.shutdownNow(); dir.deleteRecursively() }
    }
}

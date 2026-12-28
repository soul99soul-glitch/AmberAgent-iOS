package app.amber.cloud

import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.cloud.gateway.*
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.http.*
import io.ktor.server.testing.testApplication
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.test.*

class CollabCenterTest {
    private val features = COLLAB_FEATURES.joinToString(",")
    private fun JsonObject.str(name: String) = getValue(name).jsonPrimitive.content
    private fun JsonObject.rows() = getValue("items").jsonArray
    private fun JsonObject.branch() = getValue("branches").jsonArray.single().jsonObject
    private fun CloudGatewayState.pair(platform: String) =
        pairDevice(issuePairingTicket(), platform, platform) as CloudGatewayState.PairResult.Success

    @Test fun authenticatedFeaturesSurviveRestartAndCanBeWithdrawn() = testApplication {
        val dir = Files.createTempDirectory("center-features").toFile()
        val state = CloudGatewayState(dir)
        try {
            val phone = state.pair("ios")
            val mac = state.pair("macos")
            application { configureCloudGateway(state) }
            val probe = client.get("/v2/devices/capabilities") {
                bearerAuth(phone.token)
                header(REPORT_FEATURE_HEADER, features)
            }
            assertEquals(features, probe.headers[REPORT_FEATURE_HEADER])
            val devices = Json.parseToJsonElement(probe.bodyAsText()).jsonArray.map { it.jsonObject }
            assertEquals(3, devices.single { it.str("deviceId") == phone.deviceId }.getValue("features").jsonArray.size)
            assertTrue(devices.single { it.str("deviceId") == mac.deviceId }.getValue("features").jsonArray.isEmpty())
            suspend fun register(flags: String) {
                val response = client.put("/v2/devices/self/capabilities") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"${DeviceToolMailbox.PROTOCOL_VERSION}"$flags}""")
                }
                assertEquals(200, response.status.value, response.bodyAsText())
            }
            register(""","features":["collab_delivery_v1","summary","summary"]""")
            CloudGatewayState(dir).use { reopened ->
                assertEquals(listOf(COLLAB_DELIVERY, "summary"), reopened.findDeviceById(mac.deviceId)?.features)
            }
            val result = client.get("/v2/cross-device/participants") { bearerAuth(phone.token) }.bodyAsText()
            assertFalse("tokenHash" in result)
            assertEquals(2, Json.parseToJsonElement(result).jsonObject.rows().size)
            register("")
            assertTrue(state.findDeviceById(mac.deviceId)!!.features.isEmpty())
            assertEquals(COLLAB_FEATURES, state.findDeviceById(phone.deviceId)?.features)
        } finally { state.close(); dir.deleteRecursively() }
    }

    @Test fun fiveBucketsPrivateViewsAndIncrementalSyncNeverProjectSilentBody() = testApplication {
        val dir = Files.createTempDirectory("center-http").toFile()
        val state = CloudGatewayState(dir)
        try {
            val phone = state.pair("ios")
            val mac = state.pair("macos")
            val other = state.pair("android")
            application { configureCloudGateway(state) }
            val prefix = "cross-device"
            suspend fun request(path: String, token: String = phone.token, body: String? = null, code: Int = 200): JsonObject {
                val response = client.request("/v2/$path") {
                    bearerAuth(token)
                    header(REPORT_FEATURE_HEADER, features)
                    if (body != null) {
                        method = HttpMethod.Post
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                }
                val text = response.bodyAsText()
                assertEquals(code, response.status.value, "$path $text")
                return Json.parseToJsonElement(text).jsonObject
            }
            val start = """{"taskId":"a","eventId":"start","origin":{"deviceId":"${phone.deviceId}",
                "conversationId":"home","originLedgerId":"ledger","anchorMessageId":"anchor"},
                "deliveryMode":"silent","executor":"${mac.deviceId}","kind":"continue","host":"local",
                "sourceConversationId":"home","autoReturn":true,"roundtripId":"a","targetDeviceId":"${mac.deviceId}",
                "summary":"request"}"""
            request("handoff", body = start, code = 409)
            request("$prefix/participants", mac.token)
            request("handoff", body = start.dropLast(1) + ""","createdAtMs":1}""", code = 409)
            request("handoff", body = start.dropLast(1) + ""","deliveryId":"unknown"}""", code = 409)
            assertNull(state.macMergeStore.reports.read("a"))
            val id = request("handoff", body = start, code = 201).str("deliveryId")
            request("handoff", body = start.replace("silent", "raw"), code = 409)
            val buckets = request("$prefix/center").getValue("buckets").jsonObject
            assertEquals(centerBuckets.toSet(), buckets.keys)
            assertEquals(listOf(JsonPrimitive("a")), buckets.getValue("sent").jsonArray.toList())
            assertEquals(buckets["sent"], buckets["running"])
            assertEquals("false", request("$prefix/center").rows().single().jsonObject.str("unread"))
            assertEquals("true", request("$prefix/center", mac.token).rows().single().jsonObject.str("unread"))
            assertEquals(1, request("$prefix/center", mac.token).getValue("buckets").jsonObject.getValue("inbox").jsonArray.size)
            val detail = "$prefix/tasks/detail?taskId=a"
            request(detail, other.token, code = 404)
            val view = "$prefix/tasks/view"
            val patch = """{"taskId":"a","unread":false,"archived":true}"""
            request(view, other.token, patch, 404)
            val before = state.macMergeStore.reports.read("a")
            val saved = request("$prefix/sync").str("nextCursor")
            request("$prefix/sync/cursor", body = """{"cursor":$saved}""")
            assertTrue(request("$prefix/sync").rows().isEmpty())
            assertEquals(1, request("$prefix/sync?streamKey=second").rows().size)
            val archived = request(view, mac.token, patch)
            assertEquals("archive", archived.getValue("buckets").jsonArray.single().jsonPrimitive.content)
            assertEquals("false", archived.str("unread"))
            assertNotEquals(JsonNull, archived["lastViewedAtMs"])
            assertTrue(request("$prefix/sync").rows().isEmpty())
            assertEquals(JsonNull, request(detail)["archivedAtMs"])
            assertEquals(before, state.macMergeStore.reports.read("a"))
            request(view, mac.token, """{"taskId":"a","unread":true,"archived":false}""")
            request("handoffs/a/progress", mac.token, """{"phase":"waiting_approval","revision":1,"workItemId":"work"}""")
            assertEquals(1, request("$prefix/center").getValue("buckets").jsonObject.getValue("pending").jsonArray.size)
            request("handoffs/a/progress", mac.token, """{"phase":"running","revision":2}""")
            val reply = """{"kind":"return_result","taskId":"a","roundtripId":"a","targetDeviceId":"${phone.deviceId}",
                "targetConversationId":"home","summary":"private result","eventId":"result","messageKind":"raw_result"}"""
            repeat(10) { request("handoff", mac.token, reply, 201) }
            assertTrue(request("$prefix/inbox").getValue("handoffs").jsonArray.isEmpty())
            assertFalse("private result" in request("handoffs/a/status").toString())
            val receipt = request("$prefix/delivery?taskId=a")
            assertEquals("receipt", receipt.str("messageKind"))
            assertNull(receipt["result"])
            assertEquals(id, receipt.str("deliveryId"))
            assertEquals("true", request("$prefix/sync").rows().single().jsonObject.str("unread"))
            state.macMergeStore.pruneTasks(System.currentTimeMillis() + TASK_RETENTION_MS + 1)
            val entry = request(detail)
            val listed = request("$prefix/center").rows().single().jsonObject
            assertEquals("request", listed.str("requestPreview"))
            assertEquals("private result", listed.str("resultPreview"))
            assertEquals("ledger", entry.getValue("origin").jsonObject.str("originLedgerId"))
            val branch = entry.branch()
            assertEquals("request", branch.getValue("request").jsonObject.str("summary"))
            assertEquals("private result", branch.getValue("result").jsonObject.str("summary"))
            assertEquals("work", branch.str("workItemId"))
            assertEquals(4, branch.getValue("timeline").jsonArray.size)
            assertTrue(state.chatSyncStore.page(0,20).items.isEmpty())
        } finally { state.close(); dir.deleteRecursively() }
    }

    private fun start(id: String, mode: String = "raw") =
        ReportStart(id, "execute:$id", ReportOrigin("phone", "home"), "mac", mode)

    private fun ReportDeliveryStore.sealed(id: String, mode: String = "raw", phase: String = "completed") = transaction {
        val row = register(start(id, mode), true, 1)
        recordProgress(row, TaskSnapshot(id, callId = id, conversationId = "home", originDeviceId = "phone",
            targetDeviceId = "mac", targetDeviceName = "mac", startedAtMs = 1, phase = phase), JsonPrimitive("prompt"))
        seal(row, "result:$id", "task:$id", buildJsonObject {
            put("text", "result")
            put("relayId", "shared")
        }, 2)
        ReportCommand(id, 1, row.deliveryId, 0)
    }

    @Test fun summaryFailureCanOnlyRetryWithFreshOwnerClaimForSameVersion() {
        val dir = Files.createTempDirectory("center-claim").toFile()
        try {
            MacGatewayMergeStore(dir).use { db ->
                val store = db.reports
                val cmd = store.sealed("s", "summary").copy(claimRequestId = "one")
                assertFailsWith<ReportConflict> { store.transaction { store.register(start("s"), true, 4) } }
                assertFailsWith<ReportConflict> { store.transition("mac", "claim", cmd) { 4 } }
                store.transition("phone", "claim", cmd) { 4 }
                val fail = cmd.copy(claimEpoch = 1)
                store.transition("phone", "fail", fail) { 5 }
                assertEquals("true", store.detail("phone","s")!!.str("summaryFailed"))
                assertNull(store.read("s")!!.answerRef)
                val retry = fail.copy(claimRequestId = "two")
                assertFailsWith<ReportConflict> { store.transition("phone", "claim", retry.copy(resultVersion = 2)) { 6 } }
                assertFailsWith<ReportConflict> { store.transition("phone", "claim", retry.copy(deliveryMode = "raw")) { 6 } }
                store.transition("phone", "claim", retry) { 6 }
                val fresh = retry.copy(claimEpoch = 2, answerRef = "summary-ref")
                store.transition("phone", "prepare", fresh) { 7 }
                assertFailsWith<ReportConflict> { store.transition("phone", "commit", fail) { 8 } }
                repeat(10) { assertEquals("summary-ref", store.transition("phone", "commit", fresh) { 8 }.answerRef) }
                assertFailsWith<ReportConflict> { store.transition("phone", "commit", fresh.copy(answerRef = "other")) { 9 } }
                assertEquals(cmd.deliveryId, store.read("s")!!.deliveryId)
                assertEquals("result", store.detail("phone","s")!!.branch().getValue("result").jsonObject.str("text"))
            }
        } finally { dir.deleteRecursively() }
    }

    private fun ReportDeliveryStore.ack(cmd: ReportCommand) {
        transition("phone", "project", cmd) { 3 }
        transition("phone", "ack", cmd) { 4 }
    }

    @Test fun silentCompletionDefaultsToUnreadOnlyForTheOwner() {
        val dir = Files.createTempDirectory("center-silent").toFile()
        try {
            MacGatewayMergeStore(dir).use { db ->
                val store = db.reports
                store.sealed("quiet", "silent")
                fun unread(actor: String) = store.page(actor, null, 0, 10).rows().single().jsonObject.str("unread")
                assertEquals("true", unread("phone"))
                assertEquals("false", unread("mac"))
                store.updateView("mac", "quiet", true, null, 3)
                assertEquals("true", unread("mac"))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun onlyExpiredAckedBodiesAreRemovedAndTombstonesCannotExecuteAgain() {
        val dir = Files.createTempDirectory("center-retention").toFile()
        try {
            MacGatewayMergeStore(dir).use { db ->
                val store = db.reports
                val raw = store.sealed("a")
                store.ack(raw)
                val listed = store.page("phone", null, 0, 10).rows().single().jsonObject
                assertEquals("false", listed.str("unread"))
                assertEquals("prompt", listed.str("requestPreview"))
                assertEquals("result", listed.str("resultPreview"))
                assertEquals("true", store.updateView("phone", "a", true, null, 5)!!.str("unread"))
                store.sealed("unacked")
                store.ack(store.sealed("pending", phase = "failed"))
                assertEquals(0, store.pruneCenter(104, 100))
                assertEquals(1, store.pruneCenter(105, 100))
                val tombstone = store.read("a")!!
                assertNull(store.result(tombstone))
                assertEquals(JsonNull, store.detail("phone","a")!!["requestPreview"])
                assertEquals(JsonNull, store.detail("phone","a")!!["resultPreview"])
                assertEquals(JsonNull, store.detail("phone","a")!!.branch()["request"])
                for (id in listOf("pending", "unacked")) {
                    assertNotNull(store.result(store.read(id)!!))
                    assertEquals("shared", store.detail("phone",id)!!.branch().getValue("attachmentRefs").jsonArray.single().jsonPrimitive.content)
                }
                val late = store.historyMs + 1000
                store.transaction {
                    assertEquals(raw.deliveryId, store.register(start("a"), true, late).deliveryId)
                    assertFalse(store.seal(tombstone, "again", "new", JsonPrimitive("revive"), late))
                }
                assertFailsWith<ReportConflict> { store.transaction {
                    store.register(start("old").copy(createdAtMs = 1), true, late)
                } }
                assertNull(store.read("old"))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun interruptedUpgradeAndLogicalRollbackPreservePrivateStateAndCursor() {
        val dir = Files.createTempDirectory("center-migration").toFile()
        try {
            BundledSQLiteDriver().open(dir.resolve("orchestration.db").path).use { db ->
                db.execSQL("""CREATE TABLE collab_sync_cursor(realm TEXT NOT NULL, participant_id TEXT NOT NULL,
                    stream_key TEXT NOT NULL, cursor_value INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
                    PRIMARY KEY(realm,participant_id,stream_key))""")
                db.execSQL("INSERT INTO collab_sync_cursor VALUES('cloud','phone','old',17,1)")
            }
            var firstCursor = 0L
            val id = CloudGatewayState(dir).use { state ->
                val reports = state.macMergeStore.reports
                val cmd = reports.sealed("t")
                reports.updateView("phone","t",false,true,9)
                val cursor = reports.page("phone","tasks",null,10).str("nextCursor").toLong()
                firstCursor = reports.advanceCursor("phone","tasks",cursor,10)
                cmd.deliveryId
            }
            var saved = 0L
            for (enabled in listOf(false,true)) CloudGatewayState(dir).use { state ->
                state.collabDeliveryEnabled = enabled
                val reports = state.macMergeStore.reports
                assertEquals(id, reports.read("t")?.deliveryId)
                assertEquals("9", reports.detail("phone","t")!!.str("archivedAtMs"))
                assertEquals("17", reports.page("phone","old",null,10).str("cursor"))
                val page = reports.page("phone","tasks",null,10)
                if (!enabled) {
                    // A restart loses volatile relay bytes. This change is delivered exactly once,
                    // on top of the retained cursor, without touching the original receipt.
                    assertEquals(firstCursor, page.str("cursor").toLong())
                    assertEquals("true", page.rows().single().jsonObject.str("missingAttachment"))
                    assertEquals("shared", reports.detail("phone","t")!!.branch()
                        .getValue("attachmentRefs").jsonArray.single().jsonPrimitive.content)
                    saved = reports.advanceCursor("phone","tasks",page.str("nextCursor").toLong(),11)
                } else {
                    assertEquals(saved, page.str("cursor").toLong())
                    assertTrue(page.rows().isEmpty())
                }
                assertEquals(1, reports.page("mac","tasks",null,10).rows().size)
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun relayTtlAndCapacityRespectEveryLiveDetailReference() {
        val dir = Files.createTempDirectory("center-relays").toFile()
        try {
            MacGatewayMergeStore(dir).use { db ->
                val reports = db.reports
                var clock = 10L
                val relay = RelayStore(clockMs = { clock }, maxItems = 1)
                relay.isReferenced = reports::protectsRelay
                val mac = PairedDevice("mac","Mac","macos","unused",pairedAt = 0.0,lastSeenAt = 0.0)
                val request = RelayItemCreateRequest(kind = "file", mimeType = "text/plain",
                    targetDeviceId = "phone", text = "attachment", ttlSeconds = 1)
                val id = (relay.create(mac, request) as RelayCreateOutcome.Created).metadata.id
                fun deliver(task: String) = reports.transaction {
                    val row = reports.register(start(task), true, 1)
                    reports.seal(row, "return:$task", "task:$task", buildJsonObject { put("relayId", id) }, 2)
                    ReportCommand(task,1,row.deliveryId,0)
                }
                reports.ack(deliver("one"))
                val pending = deliver("two")
                clock += 2000
                reports.pruneCenter(clock, 100)
                assertEquals("attachment", relay.get(id, mac)?.text)
                assertIs<RelayCreateOutcome.Invalid>(relay.create(mac, request))
                reports.ack(pending)
                reports.pruneCenter(clock, 100)
                assertNull(relay.get(id, mac))
                assertIs<RelayCreateOutcome.Created>(relay.create(mac, request))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun negotiatedSummaryCallRetainsOnlyTaskTextAndHidesRawReceipt() = testApplication {
        val dir = Files.createTempDirectory("center-call").toFile()
        val state = CloudGatewayState(dir)
        try {
            val phone = state.pair("ios")
            val mac = state.pair("macos")
            application { configureCloudGateway(state) }
            val mailbox = state.deviceToolMailbox
            val executor = state.findDeviceById(mac.deviceId)!!
            state.applyDeviceCapabilities(executor, DeviceCapabilitiesRequest(protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                tools = listOf("mac_run_task"), consent = mapOf("mac_run_task" to true), features = COLLAB_FEATURES))
            mailbox.registerSseConnection(mac.deviceId)
            val start = """{"taskId":"run","eventId":"begin","origin":{"deviceId":"${phone.deviceId}",
                "conversationId":"home"},"deliveryMode":"summary","executor":"${mac.deviceId}","tool":"mac_run_task",
                "conversationId":"home","arguments":{"task":"question","unrelated":"exclude me"}}"""
            suspend fun request(path: String, token: String = phone.token, body: String? = null): JsonObject {
                val response = client.request("/v2/$path") {
                    bearerAuth(token)
                    header(REPORT_FEATURE_HEADER, features)
                    if (body != null) {
                        method = HttpMethod.Post
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                }
                val text = response.bodyAsText()
                assertEquals(200, response.status.value, text)
                return Json.parseToJsonElement(text).jsonObject
            }
            val call = request("devices/${mac.deviceId}/calls", body = start)
            request("devices/self/calls/run/result", mac.token,
                """{"status":"ok","eventId":"answer","result":{"summary":"raw text"}}""")
            assertFalse("raw text" in request("devices/calls/run").toString())
            assertTrue(request("cross-device/inbox").getValue("callReceipts").jsonArray.isEmpty())
            val detail = request("cross-device/tasks/detail?taskId=run")
            assertFalse("exclude me" in detail.toString())
            assertEquals("question", detail.branch().str("request"))
            assertEquals("run", detail.branch().str("callId"))
            assertTrue("raw text" in detail.branch().toString())
            val cmd = """"taskId":"run","deliveryId":"${call.str("deliveryId")}","resultVersion":1,"claimRequestId":"attempt""""
            request("cross-device/delivery/claim", body = """{$cmd,"claimEpoch":0}""")
            val ready = request("cross-device/delivery/fail", body = """{$cmd,"claimEpoch":1}""")
            assertEquals("ready", ready.str("state"))
            assertEquals("summary", ready.str("deliveryMode"))
        } finally { state.close(); dir.deleteRecursively() }
    }

    @Test fun issuedPageBoundarySurvivesConcurrentChangeAndRestartOnlyForItsStream() {
        val dir = Files.createTempDirectory("center-boundary").toFile()
        try {
            val seq = MacGatewayMergeStore(dir).use { db ->
                val store = db.reports
                store.sealed("changed")
                val page = store.page("phone","tasks",null,1)
                store.updateView("phone","changed",false,true,10)
                page.str("nextCursor").toLong()
            }
            MacGatewayMergeStore(dir).use { db ->
                val store = db.reports
                assertFailsWith<ReportConflict> { store.advanceCursor("mac","tasks",seq,12) }
                assertFailsWith<ReportConflict> { store.advanceCursor("phone","other",seq,12) }
                assertFailsWith<ReportConflict> { store.advanceCursor("phone","tasks",seq+1000,12) }
                assertEquals(seq, store.advanceCursor("phone","tasks",seq,12))
                val next = store.page("phone","tasks",null,1)
                assertEquals("changed",next.rows().single().jsonObject.str("taskId"))
                val latest = next.str("nextCursor").toLong()
                assertTrue(latest > seq)
                assertEquals(latest,store.advanceCursor("phone","tasks",latest,13))
                assertEquals(latest,store.advanceCursor("phone","tasks",seq,14))
                assertFalse(store.snapshot { store.query("SELECT 1 FROM collab_sync_issued") { it.step() } })
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun restartDoesNotInvalidateAckedAttachmentBodiesOrTheirExpiry() {
        val dir = Files.createTempDirectory("center-acked").toFile()
        try {
            val cursor = CloudGatewayState(dir).use { state ->
                val store = state.macMergeStore.reports
                store.ack(store.sealed("acked"))
                store.sealed("live")
                val value = store.page("phone","tasks",null,10).str("nextCursor").toLong()
                store.advanceCursor("phone","tasks",value,5)
            }
            CloudGatewayState(dir).use { state ->
                val store = state.macMergeStore.reports
                val updates = store.page("phone","tasks",null,10)
                assertEquals(cursor,updates.str("cursor").toLong())
                assertEquals("live",updates.rows().single().jsonObject.str("taskId"))
                assertEquals(JsonPrimitive(false),store.detail("mac","acked")?.get("missingAttachment"))
                assertEquals(JsonPrimitive(true),store.detail("mac","live")?.get("missingAttachment"))
                assertEquals(1,store.pruneCenter(105,100))
                assertEquals("acked",store.read("acked")?.state)
                assertNull(store.result(store.read("acked")!!))
                assertNotNull(store.result(store.read("live")!!))
            }
        } finally { dir.deleteRecursively() }
    }
}

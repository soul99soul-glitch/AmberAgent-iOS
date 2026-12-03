package app.amber.cloud

import app.amber.cloud.gateway.ApprovalResolveRequest
import app.amber.cloud.gateway.ApprovalResolveResponse
import app.amber.cloud.gateway.ClientDeviceCallResponse
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CrossDeviceInboxResponse
import app.amber.cloud.gateway.DeviceCallPollItem
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceCapabilitiesSnapshot
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffDeleteResponse
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffMessageAttachment
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.RelayItemCreateRequest
import app.amber.cloud.gateway.RelayItemDeleteResponse
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayItemMetadata
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.configureCloudGateway
import io.ktor.client.HttpClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Protocol-level E2E regression tests covering all 5 acceptance scenarios and contract boundaries
 * defined in `docs/cross-device-unified-contract-2026-12-03.md` (§2, §3, §5, and 2026-12-03 22:30 changelog).
 *
 * Uses an in-process Ktor cloud gateway with real HTTP requests simulating iPhone, Mac, Android, and Harmony devices.
 */
class CrossDeviceProtocolE2ERegressionTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private data class SimDevice(
        val deviceId: String,
        val token: String,
        val platform: String,
        val name: String,
    )

    private fun tempDir(prefix: String): File = Files.createTempDirectory(prefix).toFile()

    private suspend fun pairViaHttp(
        client: HttpClient,
        state: CloudGatewayState,
        platform: String,
        name: String,
    ): SimDevice {
        val secret = state.issuePairingTicket()
        val resp = client.post("/v1/pair") {
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    buildJsonObject {
                        put("secret", secret)
                        put("platform", platform)
                        put("deviceName", name)
                    },
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, resp.status, "HTTP pairing failed for $platform/$name: ${resp.bodyAsText()}")
        val obj = json.parseToJsonElement(resp.bodyAsText()).jsonObject
        val deviceId = assertNotNull(obj["deviceId"]?.jsonPrimitive?.content)
        val token = assertNotNull(obj["token"]?.jsonPrimitive?.content)
        return SimDevice(deviceId = deviceId, token = token, platform = platform, name = name)
    }

    private suspend fun announceCapabilities(
        client: HttpClient,
        device: SimDevice,
        tools: List<String>,
        consent: Map<String, Boolean>,
        bringOnline: Boolean = true,
    ): DeviceCapabilitiesSnapshot {
        val resp = client.put("/v2/devices/self/capabilities") {
            bearerAuth(device.token)
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    DeviceCapabilitiesRequest(
                        protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                        appVersion = "2.9.0",
                        platform = device.platform,
                        tools = tools,
                        consent = consent,
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, resp.status, "PUT capabilities failed for ${device.name}: ${resp.bodyAsText()}")
        val snapshot = json.decodeFromString<DeviceCapabilitiesSnapshot>(resp.bodyAsText())
        if (bringOnline) {
            val pollResp = client.get("/v2/devices/self/calls?wait=0") { bearerAuth(device.token) }
            assertEquals(HttpStatusCode.OK, pollResp.status)
        }
        return snapshot
    }

    private suspend fun pollInbox(
        client: HttpClient,
        device: SimDevice,
        since: Long = 0L,
    ): CrossDeviceInboxResponse {
        val resp = client.get("/v2/cross-device/inbox?since=$since") { bearerAuth(device.token) }
        assertEquals(HttpStatusCode.OK, resp.status, "GET inbox failed for ${device.name}: ${resp.bodyAsText()}")
        return json.decodeFromString(resp.bodyAsText())
    }

    private suspend fun uploadRelay(
        client: HttpClient,
        sender: SimDevice,
        kind: String,
        mimeType: String,
        targetDeviceId: String? = null,
        filename: String? = null,
        text: String? = null,
        bytes: ByteArray? = null,
    ): RelayItemMetadata {
        val resp = client.post("/v2/relay/items") {
            bearerAuth(sender.token)
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    RelayItemCreateRequest(
                        kind = kind,
                        targetDeviceId = targetDeviceId,
                        mimeType = mimeType,
                        filename = filename,
                        text = text,
                        dataBase64 = bytes?.let { Base64.getEncoder().encodeToString(it) },
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, resp.status, "POST relay failed: ${resp.bodyAsText()}")
        return json.decodeFromString(resp.bodyAsText())
    }

    private suspend fun pollCallsUntilNonEmpty(
        client: HttpClient,
        device: SimDevice,
    ): List<DeviceCallPollItem> {
        repeat(40) {
            val resp = client.get("/v2/devices/self/calls?wait=0") { bearerAuth(device.token) }
            assertEquals(HttpStatusCode.OK, resp.status)
            val items = json.decodeFromString<List<DeviceCallPollItem>>(resp.bodyAsText())
            if (items.isNotEmpty()) return items
            delay(20)
        }
        error("Timed out waiting for device call on ${device.name}")
    }

    // -------------------------------------------------------------------------
    // §5 Scenario 1: 手机上开始的任务到 Mac 上接着做
    // -------------------------------------------------------------------------
    @Test
    fun `scenario 1 - phone hands off conversation with context and attachment to Mac via inbox`() = testApplication {
        val dir = tempDir("xdev-e2e-s1-handoff")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val android = pairViaHttp(client, state, "android", "Xiaomi Phone")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            // iPhone uploads a conversation attachment targeted to Mac
            val noteBytes = "%PDF-1.7\n%Amber-Handoff-Context\n".toByteArray(Charsets.UTF_8)
            val uploadedAttachment = uploadRelay(
                client = client,
                sender = iphone,
                kind = "file",
                mimeType = "application/pdf",
                targetDeviceId = mac.deviceId,
                filename = "roadmap.pdf",
                bytes = noteBytes,
            )

            // iPhone posts full §2.3 handoff payload to Mac (with summary > 800 chars to verify 800-char contract cap)
            val messages = (1..6).map { idx ->
                HandoffRecentMessage(
                    role = if (idx % 2 == 1) "user" else "assistant",
                    text = "第 $idx 轮讨论跨设备接力上下文",
                    attachments = if (idx == 6) {
                        listOf(
                            HandoffMessageAttachment(
                                relayId = uploadedAttachment.id,
                                mimeType = "application/pdf",
                                name = "roadmap.pdf",
                            ),
                        )
                    } else emptyList(),
                )
            }
            val createResp = client.post("/v2/handoff") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            targetDeviceId = mac.deviceId,
                            sourceDeviceName = iphone.name,
                            sourceConversationId = "conv-ios-101",
                            title = "跨设备一期验收",
                            summary = "手机端已经整理完一期接力需求，" + "细".repeat(820),
                            messages = messages,
                            pendingTask = "在 Mac 上对照 roadmap.pdf 继续补充回归用例",
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, createResp.status)
            val created = json.decodeFromString<HandoffItem>(createResp.bodyAsText())
            assertEquals(iphone.deviceId, created.sourceDeviceId)
            assertEquals(iphone.name, created.sourceDeviceName)
            assertEquals("conv-ios-101", created.sourceConversationId)
            assertEquals(mac.deviceId, created.targetDeviceId)
            assertEquals(800, created.summary.length)
            assertEquals(6, created.messages.size)
            assertEquals("在 Mac 上对照 roadmap.pdf 继续补充回归用例", created.pendingTask)
            assertEquals(created.createdAtMs + 900_000L, created.expiresAtMs)

            // Mac polls unified cross-device inbox and receives the handoff + full context
            val macInbox = pollInbox(client, mac, since = 0L)
            assertEquals(1, macInbox.handoffs.size)
            val macHandoff = macInbox.handoffs.single()
            assertEquals(created.id, macHandoff.id)
            assertEquals("conv-ios-101", macHandoff.sourceConversationId)
            assertEquals(6, macHandoff.messages.size)
            val receivedAtt = macHandoff.messages.last().attachments.single()
            assertEquals(uploadedAttachment.id, receivedAtt.relayId)
            assertEquals("roadmap.pdf", receivedAtt.name)

            // Mac downloads the referenced attachment intact
            val attResp = client.get("/v2/relay/items/${receivedAtt.relayId}") { bearerAuth(mac.token) }
            assertEquals(HttpStatusCode.OK, attResp.status)
            val attFull = json.decodeFromString<RelayItemFull>(attResp.bodyAsText())
            assertContentEquals(noteBytes, Base64.getDecoder().decode(assertNotNull(attFull.dataBase64)))

            // Android and Harmony cannot see or delete Mac-targeted handoff or its private relay attachment
            assertTrue(pollInbox(client, android, since = 0L).handoffs.isEmpty())
            assertTrue(pollInbox(client, harmony, since = 0L).handoffs.isEmpty())
            assertEquals(HttpStatusCode.NotFound, client.delete("/v2/handoff/${created.id}") { bearerAuth(android.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${receivedAtt.relayId}") { bearerAuth(harmony.token) }.status)

            // Mac clicks "继续" and deletes consumed handoff
            val delResp = client.delete("/v2/handoff/${created.id}") { bearerAuth(mac.token) }
            assertEquals(HttpStatusCode.OK, delResp.status)
            assertTrue(json.decodeFromString<HandoffDeleteResponse>(delResp.bodyAsText()).deleted)
            assertTrue(pollInbox(client, mac, since = 0L).handoffs.isEmpty())

            // Broadcast handoff (empty targetDeviceId) reaches Mac, Android, Harmony — but not source iPhone
            val broadcastResp = client.post("/v2/handoff") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            sourceDeviceName = iphone.name,
                            sourceConversationId = "conv-ios-broadcast",
                            title = "任意设备可接",
                            summary = "广播接力测试",
                            messages = listOf(HandoffRecentMessage(role = "user", text = "继续上次话题")),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, broadcastResp.status)
            val broadcastId = json.decodeFromString<HandoffItem>(broadcastResp.bodyAsText()).id
            assertEquals(listOf(broadcastId), pollInbox(client, mac, since = 0L).handoffs.map { it.id })
            assertEquals(listOf(broadcastId), pollInbox(client, android, since = 0L).handoffs.map { it.id })
            assertEquals(listOf(broadcastId), pollInbox(client, harmony, since = 0L).handoffs.map { it.id })
            assertTrue(pollInbox(client, iphone, since = 0L).handoffs.isEmpty())

            // Contract validation: role != user|assistant rejected; >30 messages truncated to newest 30
            val badRoleResp = client.post("/v2/handoff") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody("""{"sourceConversationId":"c-bad","summary":"bad role","messages":[{"role":"system","text":"forbidden"}]}""")
            }
            assertEquals(HttpStatusCode.BadRequest, badRoleResp.status)
            val over30Resp = client.post("/v2/handoff") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            sourceConversationId = "c-31",
                            summary = "超过 30 条自动截断",
                            messages = (1..31).map { HandoffRecentMessage(role = "user", text = "msg-$it") },
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, over30Resp.status)
            val truncatedHandoff = json.decodeFromString<HandoffItem>(over30Resp.bodyAsText())
            assertEquals(30, truncatedHandoff.messages.size)
            assertEquals("msg-2", truncatedHandoff.messages.first().text)
            assertEquals("msg-31", truncatedHandoff.messages.last().text)

            // Verify 15-minute TTL expiry prunes unconsumed handoff
            nowSec.addAndGet(900)
            val afterTtl = json.decodeFromString<HandoffListResponse>(
                client.get("/v2/handoff/latest") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertTrue(afterTtl.items.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // §5 Scenario 2: 让 Mac 做一件事，结果回到当前对话
    // -------------------------------------------------------------------------
    @Test
    fun `scenario 2 - phone delegates screenshot task to Mac over 64KiB relay and receives receipt in inbox`() = testApplication {
        val dir = tempDir("xdev-e2e-s2-mac-call")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task", "mac_open_url", "screen.snapshot"),
                consent = mapOf("mac_run_task" to true, "mac_open_url" to true, "screen.snapshot" to true),
            )

            // iPhone lists devices & capabilities (backs device_list)
            val capsResp = client.get("/v2/devices/capabilities") { bearerAuth(iphone.token) }
            assertEquals(HttpStatusCode.OK, capsResp.status)
            val capsList = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(capsResp.bodyAsText())
            val macSnap = capsList.single { it.deviceId == mac.deviceId }
            assertTrue(macSnap.live)
            assertTrue("mac_run_task" in macSnap.tools)

            // >64 KiB desktop PNG screenshot payload
            val desktopPng = ByteArray(80_000) { idx -> ((idx * 31 + 7) and 0xFF).toByte() }
            desktopPng[0] = 0x89.toByte()
            desktopPng[1] = 0x50
            desktopPng[2] = 0x4E
            desktopPng[3] = 0x47

            val completedCall = coroutineScope {
                val macPollJob = async { client.get("/v2/devices/self/calls?wait=5") { bearerAuth(mac.token) } }
                delay(40)
                val iphoneCallJob = async {
                    client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            """{
                                "tool": "mac_run_task",
                                "arguments": { "task": "把桌面截个图" },
                                "waitSeconds": 5,
                                "conversationId": "conv-ios-202"
                            }""",
                        )
                    }
                }

                val polledItems = withTimeout(3_000) {
                    json.decodeFromString<List<DeviceCallPollItem>>(macPollJob.await().bodyAsText())
                }
                assertEquals(1, polledItems.size)
                val item = polledItems.single()
                assertEquals("mac_run_task", item.tool)
                assertEquals("把桌面截个图", item.args["task"]?.jsonPrimitive?.content)
                assertEquals(iphone.deviceId, item.args["targetDeviceId"]?.jsonPrimitive?.content)

                // Direct inline result > 64 KiB must be rejected; large binary must go through /v2/relay/items
                val oversizedSubmit = client.post("/v2/devices/self/calls/${item.callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{"dataBase64":"${Base64.getEncoder().encodeToString(desktopPng)}"}}""")
                }
                assertEquals(HttpStatusCode.BadRequest, oversizedSubmit.status)

                // Mac uploads > 64 KiB PNG to /v2/relay/items targeting iPhone, then submits only relayId in call result
                val screenshotRelay = uploadRelay(
                    client = client,
                    sender = mac,
                    kind = "image",
                    mimeType = "image/png",
                    targetDeviceId = iphone.deviceId,
                    filename = "mac-desktop.png",
                    bytes = desktopPng,
                )
                val submitResp = client.post("/v2/devices/self/calls/${item.callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody(
                        """{
                            "status": "ok",
                            "result": {
                                "summary": "已截取 Mac 桌面截图",
                                "attachments": [{ "relayId": "${screenshotRelay.id}", "mimeType": "image/png", "name": "mac-desktop.png" }]
                            },
                            "durationMs": 420
                        }""",
                    )
                }
                assertEquals(HttpStatusCode.OK, submitResp.status)

                val callHttp = withTimeout(3_000) { iphoneCallJob.await() }
                assertEquals(HttpStatusCode.OK, callHttp.status)
                json.decodeFromString<ClientDeviceCallResponse>(callHttp.bodyAsText())
            }

            assertEquals("completed", completedCall.status)
            assertNull(completedCall.error)
            val resultObj = assertNotNull(completedCall.result).jsonObject
            assertEquals("已截取 Mac 桌面截图", resultObj["summary"]?.jsonPrimitive?.content)
            val relayId = resultObj["attachments"]!!.jsonArray.single().jsonObject["relayId"]!!.jsonPrimitive.content

            // Initiator-only GET /v2/devices/calls/{callId}
            val polledByInitiator = json.decodeFromString<ClientDeviceCallResponse>(
                client.get("/v2/devices/calls/${completedCall.callId}") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertEquals("completed", polledByInitiator.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/devices/calls/${completedCall.callId}") { bearerAuth(mac.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/devices/calls/${completedCall.callId}") { bearerAuth(harmony.token) }.status)

            // iPhone downloads original screenshot bytes from relay; third device blocked
            val dlResp = client.get("/v2/relay/items/$relayId") { bearerAuth(iphone.token) }
            assertEquals(HttpStatusCode.OK, dlResp.status)
            val dlFull = json.decodeFromString<RelayItemFull>(dlResp.bodyAsText())
            assertContentEquals(desktopPng, Base64.getDecoder().decode(assertNotNull(dlFull.dataBase64)))
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$relayId") { bearerAuth(harmony.token) }.status)

            // iPhone inbox receives both callReceipt and targeted relay item; Harmony sees neither
            val iphoneInbox = pollInbox(client, iphone, since = 0L)
            assertEquals(listOf(completedCall.callId), iphoneInbox.callReceipts.map { it.callId })
            assertEquals("completed", iphoneInbox.callReceipts.single().status)
            assertEquals(listOf(relayId), iphoneInbox.relayItems.map { it.id })

            val harmonyInbox = pollInbox(client, harmony, since = 0L)
            assertTrue(harmonyInbox.callReceipts.isEmpty())
            assertTrue(harmonyInbox.relayItems.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // §5 Scenario 3: 看另一台设备的屏幕（Android、鸿蒙、Mac 及 uploadToRelay）
    // -------------------------------------------------------------------------
    @Test
    fun `scenario 3 - screen-peek captures Android, Harmony, and Mac via screen snapshot with uploadToRelay and legacy fallback`() = testApplication {
        val dir = tempDir("xdev-e2e-s3-screen-peek")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            // 3A. iPhone peeks Xiaomi Android virtual screen via screen.snapshot + uploadToRelay=true
            announceCapabilities(
                client = client,
                device = android,
                tools = listOf("screen.snapshot", "android_virtual_screen_screenshot", "android_virtual_screen_run"),
                consent = mapOf("screen.snapshot" to true, "virtualScreen" to true),
            )
            val androidShot = ByteArray(72_000) { (it % 239).toByte() }
            val androidPeek = coroutineScope {
                val peekJob = async {
                    client.post("/v2/devices/screen-peek") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"deviceId":"${android.deviceId}","maxEdgePx":1440,"uploadToRelay":true}""")
                    }
                }
                val item = pollCallsUntilNonEmpty(client, android).single()
                assertEquals("screen.snapshot", item.tool)
                assertEquals("true", item.args["uploadToRelay"]?.jsonPrimitive?.content)
                assertEquals("1440", item.args["maxEdgePx"]?.jsonPrimitive?.content)
                assertEquals(iphone.deviceId, item.args["targetDeviceId"]?.jsonPrimitive?.content)

                val uploaded = uploadRelay(
                    client = client,
                    sender = android,
                    kind = "image",
                    mimeType = "image/png",
                    targetDeviceId = iphone.deviceId,
                    bytes = androidShot,
                )
                val submit = client.post("/v2/devices/self/calls/${item.callId}/result") {
                    bearerAuth(android.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{"relayId":"${uploaded.id}","mimeType":"image/png"}}""")
                }
                assertEquals(HttpStatusCode.OK, submit.status)
                json.parseToJsonElement(withTimeout(3_000) { peekJob.await().bodyAsText() }).jsonObject
            }
            assertEquals("ok", androidPeek["status"]?.jsonPrimitive?.content)
            assertEquals(android.deviceId, androidPeek["deviceId"]?.jsonPrimitive?.content)
            assertEquals("image/png", androidPeek["mimeType"]?.jsonPrimitive?.content)
            assertNull(androidPeek["dataBase64"])
            val androidRelayId = assertNotNull(androidPeek["relayId"]?.jsonPrimitive?.content)
            val androidDl = json.decodeFromString<RelayItemFull>(
                client.get("/v2/relay/items/$androidRelayId") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertContentEquals(androidShot, Base64.getDecoder().decode(assertNotNull(androidDl.dataBase64)))
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$androidRelayId") { bearerAuth(harmony.token) }.status)

            // 3B. Non-Android device (Harmony) can also be screen-peeked via screen.snapshot + uploadToRelay=true
            announceCapabilities(
                client = client,
                device = harmony,
                tools = listOf("screen.snapshot"),
                consent = mapOf("screen.snapshot" to true),
            )
            val harmonyShot = ByteArray(4_096) { (it % 197).toByte() }
            val harmonyPeek = coroutineScope {
                val peekJob = async {
                    client.post("/v2/devices/screen-peek") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"deviceId":"${harmony.deviceId}","uploadToRelay":true}""")
                    }
                }
                val item = pollCallsUntilNonEmpty(client, harmony).single()
                assertEquals("screen.snapshot", item.tool)
                assertEquals(mac.deviceId, item.args["targetDeviceId"]?.jsonPrimitive?.content)

                val uploaded = uploadRelay(
                    client = client,
                    sender = harmony,
                    kind = "image",
                    mimeType = "image/jpeg",
                    targetDeviceId = mac.deviceId,
                    bytes = harmonyShot,
                )
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/${item.callId}/result") {
                        bearerAuth(harmony.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"relayId":"${uploaded.id}","mimeType":"image/jpeg"}}""")
                    }.status,
                )
                json.parseToJsonElement(withTimeout(3_000) { peekJob.await().bodyAsText() }).jsonObject
            }
            assertEquals("ok", harmonyPeek["status"]?.jsonPrimitive?.content)
            assertEquals(harmony.deviceId, harmonyPeek["deviceId"]?.jsonPrimitive?.content)
            val harmonyRelayId = assertNotNull(harmonyPeek["relayId"]?.jsonPrimitive?.content)
            assertEquals(HttpStatusCode.OK, client.get("/v2/relay/items/$harmonyRelayId") { bearerAuth(mac.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$harmonyRelayId") { bearerAuth(iphone.token) }.status)

            // 3C. Legacy Android virtual screen (omitting screen.snapshot and uploadToRelay) still returns targeted relayId
            announceCapabilities(
                client = client,
                device = android,
                tools = listOf("android_virtual_screen_screenshot"),
                consent = mapOf("virtualScreen" to true),
            )
            val legacyBytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 0x01, 0x02)
            val legacyPeek = coroutineScope {
                val peekJob = async {
                    client.post("/v2/devices/screen-peek") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"deviceId":"${android.deviceId}"}""")
                    }
                }
                val item = pollCallsUntilNonEmpty(client, android).single()
                assertEquals("android_virtual_screen_screenshot", item.tool)
                assertEquals("false", item.args["uploadToRelay"]?.jsonPrimitive?.content)
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/${item.callId}/result") {
                        bearerAuth(android.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"mimeType":"image/jpeg","dataBase64":"${Base64.getEncoder().encodeToString(legacyBytes)}"}}""")
                    }.status,
                )
                json.parseToJsonElement(withTimeout(3_000) { peekJob.await().bodyAsText() }).jsonObject
            }
            assertEquals("ok", legacyPeek["status"]?.jsonPrimitive?.content)
            assertNull(legacyPeek["dataBase64"])
            val legacyRelayId = assertNotNull(legacyPeek["relayId"]?.jsonPrimitive?.content)
            val legacyFull = json.decodeFromString<RelayItemFull>(
                client.get("/v2/relay/items/$legacyRelayId") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertContentEquals(legacyBytes, Base64.getDecoder().decode(assertNotNull(legacyFull.dataBase64)))
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$legacyRelayId") { bearerAuth(mac.token) }.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // §5 Scenario 4: 跨设备把文件交给 Agent（Mac 发 PDF 给 iPhone，保留原始文件）
    // -------------------------------------------------------------------------
    @Test
    fun `scenario 4 - Mac relays PDF to iPhone, iPhone discovers via inbox and downloads exact original bytes`() = testApplication {
        val dir = tempDir("xdev-e2e-s4-file-relay")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            // Construct binary PDF bytes including non-UTF-8 bytes so we verify lossless binary transfer
            val pdfHeader = "%PDF-1.7\n%\u00E2\u00E3\u00CF\u00D3\n1 0 obj << /Type /Catalog >> endobj\n".toByteArray(Charsets.ISO_8859_1)
            val binaryStream = ByteArray(12_000) { idx -> ((idx * 17 + 0x80) and 0xFF).toByte() }
            val pdfBytes = pdfHeader + binaryStream

            // Mac sends PDF targeting iPhone via /v2/relay/items
            val created = uploadRelay(
                client = client,
                sender = mac,
                kind = "file",
                mimeType = "application/pdf",
                targetDeviceId = iphone.deviceId,
                filename = "Q4-architecture-spec.pdf",
                bytes = pdfBytes,
            )
            assertEquals("file", created.kind)
            assertEquals("application/pdf", created.mimeType)
            assertEquals("Q4-architecture-spec.pdf", created.filename)
            assertEquals(pdfBytes.size.toLong(), created.byteSize)
            assertEquals(mac.deviceId, created.sourceDeviceId)
            assertEquals(iphone.deviceId, created.targetDeviceId)
            assertEquals(created.createdAtMs + 900_000L, created.expiresAtMs)

            // iPhone foreground inbox poll receives the file card metadata
            val iphoneInbox = pollInbox(client, iphone, since = 0L)
            assertEquals(1, iphoneInbox.relayItems.size)
            val inboxFile = iphoneInbox.relayItems.single()
            assertEquals(created.id, inboxFile.id)
            assertEquals("application/pdf", inboxFile.mimeType)
            assertEquals("Q4-architecture-spec.pdf", inboxFile.filename)
            assertEquals(pdfBytes.size.toLong(), inboxFile.byteSize)

            // Other paired devices (Android, Harmony) cannot list or download iPhone-targeted file
            assertTrue(pollInbox(client, android, since = 0L).relayItems.isEmpty())
            assertTrue(pollInbox(client, harmony, since = 0L).relayItems.isEmpty())
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${created.id}") { bearerAuth(android.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${created.id}") { bearerAuth(harmony.token) }.status)

            // iPhone fetches full original file to hand to Agent (original bytes, not plain text extraction)
            val downloadResp = client.get("/v2/relay/items/${created.id}") { bearerAuth(iphone.token) }
            assertEquals(HttpStatusCode.OK, downloadResp.status)
            val fullFile = json.decodeFromString<RelayItemFull>(downloadResp.bodyAsText())
            assertEquals("application/pdf", fullFile.mimeType)
            assertEquals("Q4-architecture-spec.pdf", fullFile.filename)
            assertNull(fullFile.text)
            assertContentEquals(pdfBytes, Base64.getDecoder().decode(assertNotNull(fullFile.dataBase64)))

            // iPhone deletes consumed relay item
            val deleteResp = client.delete("/v2/relay/items/${created.id}") { bearerAuth(iphone.token) }
            assertEquals(HttpStatusCode.OK, deleteResp.status)
            assertTrue(json.decodeFromString<RelayItemDeleteResponse>(deleteResp.bodyAsText()).deleted)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${created.id}") { bearerAuth(iphone.token) }.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // §5 Scenario 5: 人不在 Mac 旁边时远程批准（含 L2 远程批准续跑与本机审批拦截）
    // -------------------------------------------------------------------------
    @Test
    fun `scenario 5 - remote approval in phone inbox unblocks Mac task and returns result while local-only approval is blocked`() = testApplication {
        val dir = tempDir("xdev-e2e-s5-approval")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task"),
                consent = mapOf("mac_run_task" to true),
            )

            // Wire decision listener so resolving the pending approval resumes Mac's blocked execution
            val macApprovalGranted = CompletableDeferred<Boolean>()
            state.registerDecisionListener { sessionKey, toolCallId, allow ->
                state.getSession(sessionKey)?.let {
                    state.upsertSession(it.copy(state = "completed", pendingApproval = null))
                }
                if (toolCallId == "tc-mac-deploy") {
                    macApprovalGranted.complete(allow)
                }
                true
            }

            // 5A. iPhone delegates a task to Mac; Mac pauses waiting for remote approval (L2)
            val callStartResp = client.post("/v2/devices/${mac.deviceId}/calls") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"mac_run_task","arguments":{"task":"更新 staging 配置并汇报"},"waitSeconds":0,"conversationId":"conv-ios-505"}""")
            }
            assertEquals(HttpStatusCode.OK, callStartResp.status)
            val pendingCall = json.decodeFromString<ClientDeviceCallResponse>(callStartResp.bodyAsText())
            assertEquals("pending", pendingCall.status)

            val macPickedCall = pollCallsUntilNonEmpty(client, mac).single()
            assertEquals(pendingCall.callId, macPickedCall.callId)

            // Cloud records Mac's pending L2 remote approval, an L3 cloud biometric approval, and an L3 local-only Mac approval
            state.upsertSession(
                SessionDto(
                    key = "amber:work:wi-mac-deploy",
                    subject = "更新 staging 配置",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = nowSec.get().toDouble(),
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-mac-deploy",
                        tool = "workspace_file_write",
                        detail = "写入 staging/config.yaml",
                        highRisk = false,
                        riskLevel = "L2",
                        targetDevice = mac.name,
                        requiresLocalApproval = false,
                    ),
                ),
            )
            state.upsertSession(
                SessionDto(
                    key = "amber:work:wi-cloud-highrisk",
                    subject = "安装云端插件",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = (nowSec.get() + 1).toDouble(),
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-cloud-l3",
                        tool = "plugin_install",
                        detail = "安装第三方日历插件",
                        highRisk = true,
                        riskLevel = "L3",
                        targetDevice = "cloud-daemon",
                        requiresLocalApproval = false,
                    ),
                ),
            )
            state.upsertSession(
                SessionDto(
                    key = "amber:work:wi-mac-local-only",
                    subject = "执行本机不可逆清理",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = (nowSec.get() + 2).toDouble(),
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-mac-local-l3",
                        tool = "local_shell",
                        detail = "rm -rf ~/Library/Caches/demo",
                        highRisk = true,
                        riskLevel = "L3",
                        targetDevice = mac.name,
                        requiresLocalApproval = true,
                    ),
                ),
            )

            // Phone foreground inbox poll picks up all 3 pending approvals
            val phoneInbox = pollInbox(client, iphone, since = 0L)
            assertEquals(3, phoneInbox.approvals.size)
            val deployApproval = phoneInbox.approvals.single { it.toolCallId == "tc-mac-deploy" }
            val highRiskApproval = phoneInbox.approvals.single { it.toolCallId == "tc-cloud-l3" }
            val localOnlyApproval = phoneInbox.approvals.single { it.toolCallId == "tc-mac-local-l3" }
            assertFalse(deployApproval.requiresLocalApproval)
            assertFalse(highRiskApproval.requiresLocalApproval)
            assertTrue(localOnlyApproval.requiresLocalApproval)

            // High-risk L3 approval without foreground + biometric proof is blocked (403)
            val missingBioResp = client.post("/v2/approvals/${highRiskApproval.id}/resolve") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.Forbidden, missingBioResp.status)

            // High-risk L3 approval WITH foreground + biometric proof succeeds
            val okBioResp = client.post("/v2/approvals/${highRiskApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Trusted-Foreground", "true")
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, okBioResp.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(okBioResp.bodyAsText()).status)

            // D6 frozen rule: Mac local L3 approval requires all 3 conditions (paired native App + foreground + biometric).
            // Missing biometric or foreground returns 403; providing all 3 returns 200.
            val localMissingBio = client.post("/v2/approvals/${localOnlyApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Trusted-Foreground", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.Forbidden, localMissingBio.status)
            assertEquals(
                "true",
                json.parseToJsonElement(localMissingBio.bodyAsText()).jsonObject["requiresLocalApproval"]?.jsonPrimitive?.content,
            )

            val localMissingFg = client.post("/v2/approvals/${localOnlyApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.Forbidden, localMissingFg.status)

            val localRemoteApproved = client.post("/v2/approvals/${localOnlyApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Trusted-Foreground", "true")
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, localRemoteApproved.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(localRemoteApproved.bodyAsText()).status)

            // iPhone approves Mac's L2 operation; Mac resumes and submits result back to conversation
            val approveMacResp = client.post("/v2/approvals/${deployApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Trusted-Foreground", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", actorDeviceId = iphone.deviceId, actorPlatform = "ios")))
            }
            assertEquals(HttpStatusCode.OK, approveMacResp.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(approveMacResp.bodyAsText()).status)
            assertTrue(withTimeout(2_000) { macApprovalGranted.await() })

            // Duplicate resolve from another phone (Harmony) is idempotent
            val replayResp = client.post("/v2/approvals/${deployApproval.id}/resolve") {
                bearerAuth(harmony.token)
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, replayResp.status)
            assertEquals("already_resolved", json.decodeFromString<ApprovalResolveResponse>(replayResp.bodyAsText()).status)

            // Mac finishes execution and submits result
            val submitResp = client.post("/v2/devices/self/calls/${macPickedCall.callId}/result") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"status":"ok","result":{"summary":"staging 配置已更新并校验通过"},"durationMs":310}""")
            }
            assertEquals(HttpStatusCode.OK, submitResp.status)

            // Phone inbox now has all approvals resolved, plus the completed Mac call receipt
            val afterInbox = pollInbox(client, iphone, since = 0L)
            assertTrue(afterInbox.approvals.isEmpty())
            assertEquals(listOf(pendingCall.callId), afterInbox.callReceipts.map { it.callId })
            assertEquals("completed", afterInbox.callReceipts.single().status)
            assertEquals(
                "staging 配置已更新并校验通过",
                afterInbox.callReceipts.single().result?.jsonObject?.get("summary")?.jsonPrimitive?.content,
            )
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Boundary 1: 未授权 consent 被拒
    // -------------------------------------------------------------------------
    @Test
    fun `boundary - unconsented tools are rejected for screen snapshot, mac_run_task, and mac_open_url`() = testApplication {
        val dir = tempDir("xdev-e2e-b1-consent-denied")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            // Mac declares all three sensitive tools but omits their consent flags
            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("screen.snapshot", "mac_run_task", "mac_open_url", "device_status"),
                consent = mapOf("deviceStatus" to true),
            )
            // Android declares screen.snapshot and virtual screen tools with empty consent
            announceCapabilities(
                client = client,
                device = android,
                tools = listOf("screen.snapshot", "android_virtual_screen_screenshot", "android_virtual_screen_run"),
                consent = emptyMap(),
            )
            // Harmony declares screen.snapshot with explicit false consent
            announceCapabilities(
                client = client,
                device = harmony,
                tools = listOf("screen.snapshot"),
                consent = mapOf("screen.snapshot" to false),
            )

            // Every unconsented tool on Mac is rejected with device_denied and never queued
            for (tool in listOf("screen.snapshot", "mac_run_task", "mac_open_url")) {
                val resp = client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"$tool","arguments":{},"waitSeconds":0}""")
                }
                assertEquals(HttpStatusCode.OK, resp.status)
                val body = json.decodeFromString<ClientDeviceCallResponse>(resp.bodyAsText())
                assertEquals("failed", body.status, "Expected failed for $tool")
                assertEquals("device_denied", body.error?.code, "Expected device_denied for $tool")
                assertNull(body.result)
            }
            val macQueue = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertTrue(macQueue.isEmpty(), "Unconsented calls must never be enqueued")

            // Unconsented Android tools are also rejected with device_denied
            for (tool in listOf("screen.snapshot", "android_virtual_screen_screenshot", "android_virtual_screen_run")) {
                val body = json.decodeFromString<ClientDeviceCallResponse>(
                    client.post("/v2/devices/${android.deviceId}/calls") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"$tool","arguments":{},"waitSeconds":0}""")
                    }.bodyAsText(),
                )
                assertEquals("failed", body.status, tool)
                assertEquals("device_denied", body.error?.code, tool)
            }

            // Harmony screen.snapshot explicitly false is denied via /calls and blocked via /screen-peek
            val harmonyCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${harmony.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"screen.snapshot","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("device_denied", harmonyCall.error?.code)

            val peekUnconsented = json.parseToJsonElement(
                client.post("/v2/devices/screen-peek") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"deviceId":"${harmony.deviceId}","uploadToRelay":true}""")
                }.bodyAsText(),
            ).jsonObject
            assertEquals("device_denied", peekUnconsented["status"]?.jsonPrimitive?.content)
            assertEquals("device_denied", peekUnconsented["code"]?.jsonPrimitive?.content)
            val harmonyQueue = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(harmony.token) }.bodyAsText(),
            )
            assertTrue(harmonyQueue.isEmpty())

            // Conflicting consent {"screen.snapshot": true, "screenSnapshot": false} must fail closed
            announceCapabilities(
                client = client,
                device = harmony,
                tools = listOf("screen.snapshot"),
                consent = mapOf("screen.snapshot" to true, "screenSnapshot" to false),
            )
            val conflictCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${harmony.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"screen.snapshot","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("device_denied", conflictCall.error?.code)
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Boundary 2: 撤回授权取消未完成调用
    // -------------------------------------------------------------------------
    @Test
    fun `boundary - revoking consent cancels queued and delivered in-flight calls and rejects late results`() = testApplication {
        val dir = tempDir("xdev-e2e-b2-revoke-consent")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task", "mac_open_url", "screen.snapshot"),
                consent = mapOf("mac_run_task" to true, "mac_open_url" to true, "screen.snapshot" to true),
            )

            // Call 1 (mac_run_task) transitions to DELIVERED when Mac polls it
            val deliveredCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_run_task","arguments":{"task":"长耗时任务"},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("pending", deliveredCall.status)
            val polled = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertEquals(listOf(deliveredCall.callId), polled.map { it.callId })

            // Call 2 (mac_open_url) remains QUEUED (not yet polled by Mac)
            val queuedCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("pending", queuedCall.status)

            // User toggles off mac_run_task and mac_open_url in Mac's "本机" tab (keeping screen.snapshot enabled)
            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task", "mac_open_url", "screen.snapshot"),
                consent = mapOf("mac_run_task" to false, "mac_open_url" to false, "screen.snapshot" to true),
                bringOnline = false,
            )

            // Both DELIVERED and QUEUED calls are immediately cancelled
            val call1Status = json.decodeFromString<ClientDeviceCallResponse>(
                client.get("/v2/devices/calls/${deliveredCall.callId}") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertEquals("failed", call1Status.status)
            assertEquals("call_cancelled", call1Status.error?.code)

            val call2Status = json.decodeFromString<ClientDeviceCallResponse>(
                client.get("/v2/devices/calls/${queuedCall.callId}") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertEquals("failed", call2Status.status)
            assertEquals("call_cancelled", call2Status.error?.code)

            // Queued call is NOT delivered when Mac polls again
            val afterRevokePoll = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertTrue(afterRevokePoll.isEmpty())

            // Late result submission for the delivered call receives 409 call_cancelled
            val lateSubmit = client.post("/v2/devices/self/calls/${deliveredCall.callId}/result") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"status":"ok","result":{"done":true}}""")
            }
            assertEquals(HttpStatusCode.Conflict, lateSubmit.status)
            assertTrue(lateSubmit.bodyAsText().contains("call_cancelled"))

            // Initiator inbox surfaces both cancelled receipts
            val inbox = pollInbox(client, iphone, since = 0L)
            val receiptsById = inbox.callReceipts.associateBy { it.callId }
            assertEquals("call_cancelled", receiptsById[deliveredCall.callId]?.error?.code)
            assertEquals("call_cancelled", receiptsById[queuedCall.callId]?.error?.code)

            // Still-authorized capability (screen.snapshot) remains callable
            val screenCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"screen.snapshot","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("pending", screenCall.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Boundary 3: 目标离线返回 device_offline
    // -------------------------------------------------------------------------
    @Test
    fun `boundary - offline target returns device_offline before poll and after live grace window expires`() = testApplication {
        val dir = tempDir("xdev-e2e-b3-offline")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            // 1. Paired but no capabilities & never polled -> device_offline
            val beforeCapsRaw = client.post("/v2/devices/${mac.deviceId}/calls") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0}""")
            }
            assertEquals(HttpStatusCode.OK, beforeCapsRaw.status)
            val beforeCapsJson = json.parseToJsonElement(beforeCapsRaw.bodyAsText()).jsonObject
            assertEquals("failed", beforeCapsJson["status"]?.jsonPrimitive?.content)
            assertEquals(JsonNull, beforeCapsJson["result"])
            assertEquals("device_offline", beforeCapsJson["error"]?.jsonObject?.get("code")?.jsonPrimitive?.content)

            // 2. Capabilities + consent announced, but device has NOT polled yet -> still device_offline
            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_open_url", "screen.snapshot"),
                consent = mapOf("mac_open_url" to true, "screen.snapshot" to true),
                bringOnline = false,
            )
            val beforePoll = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("failed", beforePoll.status)
            assertEquals("device_offline", beforePoll.error?.code)

            // 3. Mac polls -> enters 30s live grace window -> call succeeds
            assertEquals(HttpStatusCode.OK, client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.status)
            val onlineCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("pending", onlineCall.status)
            val drained = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertEquals(1, drained.size)
            assertEquals(
                HttpStatusCode.OK,
                client.post("/v2/devices/self/calls/${drained.single().callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{"opened":true}}""")
                }.status,
            )

            // 4. Advance clock past 30s live grace window (31s) -> Mac becomes offline again
            nowSec.addAndGet(31)
            val caps = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(
                client.get("/v2/devices/capabilities") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertFalse(caps.single { it.deviceId == mac.deviceId }.live)

            val afterGrace = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("failed", afterGrace.status)
            assertEquals("device_offline", afterGrace.error?.code)

            val offlinePeek = json.parseToJsonElement(
                client.post("/v2/devices/screen-peek") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"deviceId":"${mac.deviceId}","uploadToRelay":true}""")
                }.bodyAsText(),
            ).jsonObject
            assertEquals("offline", offlinePeek["status"]?.jsonPrimitive?.content)

            // Verify offline call was never queued onto Mac
            val reconnectPoll = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertTrue(reconnectPoll.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Boundary 4: 发起方每分钟 6 次限流
    // -------------------------------------------------------------------------
    @Test
    fun `boundary - initiator is rate limited at 6 calls per minute across targets and recovers after window`() = testApplication {
        val dir = tempDir("xdev-e2e-b4-rate-limit")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            announceCapabilities(client, mac, listOf("mac_open_url"), mapOf("mac_open_url" to true))
            announceCapabilities(client, android, listOf("device_status"), mapOf("deviceStatus" to true))
            announceCapabilities(client, harmony, listOf("device_status"), mapOf("deviceStatus" to true))

            suspend fun invokeAndComplete(initiator: SimDevice, target: SimDevice, tool: String): ClientDeviceCallResponse {
                val res = json.decodeFromString<ClientDeviceCallResponse>(
                    client.post("/v2/devices/${target.deviceId}/calls") {
                        bearerAuth(initiator.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"$tool","arguments":{},"waitSeconds":0}""")
                    }.bodyAsText(),
                )
                if (res.status == "pending") {
                    val items = json.decodeFromString<List<DeviceCallPollItem>>(
                        client.get("/v2/devices/self/calls?wait=0") { bearerAuth(target.token) }.bodyAsText(),
                    )
                    assertEquals(1, items.size)
                    assertEquals(
                        HttpStatusCode.OK,
                        client.post("/v2/devices/self/calls/${items.single().callId}/result") {
                            bearerAuth(target.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"status":"ok","result":{"ok":true}}""")
                        }.status,
                    )
                }
                return res
            }

            // iPhone spreads 6 calls evenly across 3 different targets (2 each) — none of the targets hit per-target 6/min
            val targets = listOf(
                mac to "mac_open_url",
                mac to "mac_open_url",
                android to "device_status",
                android to "device_status",
                harmony to "device_status",
                harmony to "device_status",
            )
            for ((idx, pair) in targets.withIndex()) {
                val out = invokeAndComplete(iphone, pair.first, pair.second)
                assertEquals("pending", out.status, "Call #${idx + 1} should be accepted")
            }

            // 7th call from iPhone to Harmony (which only got 2 calls!) is rejected by initiator 6/min limit
            val seventh = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${harmony.deviceId}/calls") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"device_status","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("failed", seventh.status)
            assertEquals("rate_limited", seventh.error?.code)

            // A different initiator (Android) calling Harmony is NOT blocked by iPhone's rate window
            val otherInitiator = invokeAndComplete(android, harmony, "device_status")
            assertEquals("pending", otherInitiator.status)

            // After 60 seconds, iPhone's sliding window clears and calls succeed again
            nowSec.addAndGet(60)
            // Keep Harmony live after clock jump
            assertEquals(HttpStatusCode.OK, client.get("/v2/devices/self/calls?wait=0") { bearerAuth(harmony.token) }.status)
            val afterWindow = invokeAndComplete(iphone, harmony, "device_status")
            assertEquals("pending", afterWindow.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Boundary 5: inbox 同毫秒重放与客户端去重
    // -------------------------------------------------------------------------
    @Test
    fun `boundary - inbox replays same-millisecond events at cursor boundary for idempotent deduplication`() = testApplication {
        val dir = tempDir("xdev-e2e-b5-inbox-replay")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            announceCapabilities(client, mac, listOf("device_status"), mapOf("deviceStatus" to true))

            suspend fun createHandoff(summary: String): String {
                val resp = client.post("/v2/handoff") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"targetDeviceId":"${iphone.deviceId}","sourceConversationId":"mac-c","summary":"$summary","messages":[{"role":"user","text":"hi"}]}""")
                }
                assertEquals(HttpStatusCode.Created, resp.status)
                return json.decodeFromString<HandoffItem>(resp.bodyAsText()).id
            }

            suspend fun completeCall(tag: String): String {
                val started = json.decodeFromString<ClientDeviceCallResponse>(
                    client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"device_status","arguments":{"tag":"$tag"},"waitSeconds":0}""")
                    }.bodyAsText(),
                )
                assertEquals("pending", started.status)
                val polled = json.decodeFromString<List<DeviceCallPollItem>>(
                    client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
                )
                assertEquals(HttpStatusCode.OK, client.post("/v2/devices/self/calls/${polled.single().callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{"tag":"$tag"}}""")
                }.status)
                return started.callId
            }

            // Events written at T0 before first snapshot
            val handoff1 = createHandoff("T0-先到接力")
            val relay1 = uploadRelay(client, mac, "clipboard", "text/plain", targetDeviceId = iphone.deviceId, text = "T0-先到剪贴板").id
            val call1 = completeCall("t0-first")

            // Poll #1 captures cursor1 == T0 * 1000
            val inbox1 = pollInbox(client, iphone, since = 0L)
            val cursor1 = inbox1.now
            assertEquals(nowSec.get() * 1_000L, cursor1)
            assertEquals(listOf(handoff1), inbox1.handoffs.map { it.id })
            assertEquals(listOf(relay1), inbox1.relayItems.map { it.id })
            assertEquals(listOf(call1), inbox1.callReceipts.map { it.callId })

            // Simulate client-side seen-ID sets for deduplication
            val seenHandoffs = inbox1.handoffs.mapTo(LinkedHashSet()) { it.id }
            val seenRelays = inbox1.relayItems.mapTo(LinkedHashSet()) { it.id }
            val seenCalls = inbox1.callReceipts.mapTo(LinkedHashSet()) { it.callId }

            // Events written AFTER Poll #1 snapshot but within the EXACT SAME millisecond (clock unchanged at T0)
            val handoff2 = createHandoff("T0-同毫秒晚到接力")
            val relay2 = uploadRelay(client, mac, "clipboard", "text/plain", targetDeviceId = iphone.deviceId, text = "T0-同毫秒晚到剪贴板").id
            val call2 = completeCall("t0-second")

            // Advance 10s (foreground poll interval) and poll with since = cursor1
            nowSec.addAndGet(10)
            val inbox2 = pollInbox(client, iphone, since = cursor1)
            assertEquals(nowSec.get() * 1_000L, inbox2.now)

            // Server replays the boundary millisecond so neither earlier nor late same-ms events are lost
            assertEquals(setOf(handoff1, handoff2), inbox2.handoffs.map { it.id }.toSet())
            assertEquals(setOf(relay1, relay2), inbox2.relayItems.map { it.id }.toSet())
            assertEquals(setOf(call1, call2), inbox2.callReceipts.map { it.callId }.toSet())

            // Client deduplicates by stable event IDs -> exactly the 3 late same-ms events are newly applied
            val newHandoffs = inbox2.handoffs.filter { seenHandoffs.add(it.id) }
            val newRelays = inbox2.relayItems.filter { seenRelays.add(it.id) }
            val newCalls = inbox2.callReceipts.filter { seenCalls.add(it.callId) }
            assertEquals(listOf(handoff2), newHandoffs.map { it.id })
            assertEquals(listOf(relay2), newRelays.map { it.id })
            assertEquals(listOf(call2), newCalls.map { it.callId })

            // Subsequent poll using cursor2 (T0 + 10s) no longer replays any T0 events
            nowSec.addAndGet(10)
            val inbox3 = pollInbox(client, iphone, since = inbox2.now)
            assertTrue(inbox3.handoffs.isEmpty())
            assertTrue(inbox3.relayItems.isEmpty())
            assertTrue(inbox3.callReceipts.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }
}

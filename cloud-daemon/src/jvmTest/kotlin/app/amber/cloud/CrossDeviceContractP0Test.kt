package app.amber.cloud

import app.amber.cloud.gateway.ClientDeviceCallResponse
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CrossDeviceInboxResponse
import app.amber.cloud.gateway.DeviceCallPollItem
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffCreateOutcome
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffMessageAttachment
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.HandoffStore
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.RelayItemMetadata
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.configureCloudGateway
import io.ktor.client.HttpClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CrossDeviceContractP0Test {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private fun tempDir(prefix: String): File = Files.createTempDirectory(prefix).toFile()

    private fun pair(state: CloudGatewayState, platform: String, name: String): CloudGatewayState.PairResult.Success =
        state.pairDevice(state.issuePairingTicket(), platform, name) as CloudGatewayState.PairResult.Success

    private suspend fun uploadRelay(client: HttpClient, token: String, targetId: String, mimeType: String): RelayItemMetadata {
        val response = client.post("/v2/relay/items") {
            bearerAuth(token)
            contentType(ContentType.Application.Json)
            val kind = if (mimeType.startsWith("image/")) "image" else "file"
            setBody("""{"kind":"$kind","mimeType":"$mimeType","targetDeviceId":"$targetId","dataBase64":"AQID"}""")
        }
        assertEquals(HttpStatusCode.Created, response.status)
        return json.decodeFromString(response.bodyAsText())
    }

    @Test
    fun `client device calls enforce auth, capabilities, offline, limits, initiator isolation, and async pending-to-completed flow`() = testApplication {
        val dir = tempDir("xdev-p0-calls")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val mac = pair(state, "macos", "Studio Mac")
        val harmony = pair(state, "harmony", "Huawei Pura")
        application { configureCloudGateway(state) }

        try {
            // 1. Auth required for both POST and GET
            assertEquals(
                HttpStatusCode.Unauthorized,
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://example.com"}}""")
                }.status,
            )
            assertEquals(HttpStatusCode.Unauthorized, client.get("/v2/devices/calls/nonexistent").status)

            // 2. Oversized request body (> 64 KiB) returns 413; invalid waitSeconds returns 400
            val hugeBody = """{"tool":"mac_open_url","arguments":{"pad":"${"a".repeat(66_000)}"}}"""
            assertEquals(
                HttpStatusCode.PayloadTooLarge,
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(hugeBody)
                }.status,
            )
            assertEquals(
                HttpStatusCode.BadRequest,
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{},"waitSeconds":26}""")
                }.status,
            )

            // 3. Target offline before capabilities/poll -> status=failed, error.code=device_offline
            val offlineResp = client.post("/v2/devices/${mac.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"mac_open_url","arguments":{"url":"https://example.com"}}""")
            }
            assertEquals(HttpStatusCode.OK, offlineResp.status)
            val offlineJson = json.parseToJsonElement(offlineResp.bodyAsText()).jsonObject
            assertEquals("failed", offlineJson["status"]?.jsonPrimitive?.content)
            assertEquals(JsonNull, offlineJson["result"])
            assertEquals("device_offline", offlineJson["error"]?.jsonObject?.get("code")?.jsonPrimitive?.content)

            // 4. Mac declares mac_open_url & screen.snapshot; stays offline -> still device_offline
            val capResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceCapabilitiesRequest(
                            protocol = "device-tool/1",
                            appVersion = "2.9.0",
                            platform = "macos",
                            tools = listOf("mac_open_url", "mac_run_task", "screen.snapshot", "terminal_exec"),
                            consent = mapOf("deviceStatus" to true),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, capResp.status)
            // terminal_exec is still filtered out; mac_open_url and screen.snapshot are accepted
            val announcedTools = json.parseToJsonElement(capResp.bodyAsText()).jsonObject["tools"].toString()
            assertTrue(announcedTools.contains("mac_open_url"))
            assertTrue(announcedTools.contains("screen.snapshot"))
            assertFalse(announcedTools.contains("terminal_exec"))

            val declaredButOffline = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{"url":"https://example.com"}}""")
                }.bodyAsText(),
            )
            assertEquals("failed", declaredButOffline.status)
            assertEquals("device_offline", declaredButOffline.error?.code)

            // 5. Mac comes online (pollCalls touch); undeclared tool -> device_unsupported
            assertEquals(HttpStatusCode.OK, client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.status)
            for (tool in listOf("screen.snapshot", "mac_open_url", "mac_run_task")) {
                val denied = json.decodeFromString<ClientDeviceCallResponse>(
                    client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"$tool","arguments":{}}""")
                    }.bodyAsText(),
                )
                assertEquals("device_denied", denied.error?.code, tool)
            }
            val enabled = client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","tools":["mac_open_url","screen.snapshot"],"consent":{"mac_open_url":true,"screenSnapshot":true}}""")
            }
            assertEquals(HttpStatusCode.OK, enabled.status)
            val unsupported = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_run_task","arguments":{"task":"ls"}}""")
                }.bodyAsText(),
            )
            assertEquals("failed", unsupported.status)
            assertEquals("device_unsupported", unsupported.error?.code)

            // 6. Async fire-and-poll (waitSeconds=0): pending -> target polls & submits -> initiator reads completed, others get 404
            val pendingResp = client.post("/v2/devices/${mac.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"mac_open_url","arguments":{"url":"https://amber.example"},"waitSeconds":0,"conversationId":"conv-1"}""")
            }
            assertEquals(HttpStatusCode.OK, pendingResp.status)
            val pendingBody = json.decodeFromString<ClientDeviceCallResponse>(pendingResp.bodyAsText())
            assertEquals("pending", pendingBody.status)
            assertTrue(pendingBody.callId.isNotBlank())
            assertNull(pendingBody.result)
            assertNull(pendingBody.error)

            // Initiator sees pending; third device & target device get 404
            val selfPending = json.decodeFromString<ClientDeviceCallResponse>(
                client.get("/v2/devices/calls/${pendingBody.callId}") { bearerAuth(ios.token) }.bodyAsText(),
            )
            assertEquals("pending", selfPending.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/devices/calls/${pendingBody.callId}") { bearerAuth(harmony.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/devices/calls/${pendingBody.callId}") { bearerAuth(mac.token) }.status)

            // Target receives via GET /v2/devices/self/calls and posts result
            val polled = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertEquals(1, polled.size)
            assertEquals(pendingBody.callId, polled.single().callId)
            assertEquals("mac_open_url", polled.single().tool)
            assertEquals("https://amber.example", polled.single().args["url"]?.jsonPrimitive?.content)

            val submitResp = client.post("/v2/devices/self/calls/${pendingBody.callId}/result") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"status":"ok","result":{"opened":true},"durationMs":35}""")
            }
            assertEquals(HttpStatusCode.OK, submitResp.status)

            val completed = json.decodeFromString<ClientDeviceCallResponse>(
                client.get("/v2/devices/calls/${pendingBody.callId}") { bearerAuth(ios.token) }.bodyAsText(),
            )
            assertEquals("completed", completed.status)
            assertEquals("true", completed.result?.jsonObject?.get("opened")?.jsonPrimitive?.content)
            assertNull(completed.error)

            // 7. Synchronous wait (waitSeconds=5): completes in single POST response
            val wrongOwner = uploadRelay(client, harmony.token, ios.deviceId, "image/png")
            val wrongRecipient = uploadRelay(client, mac.token, harmony.deviceId, "image/png")
            val privateScreenshot = uploadRelay(client, mac.token, ios.deviceId, "image/png")
            val syncResult = coroutineScope {
                val macPoll = async { client.get("/v2/devices/self/calls?wait=5") { bearerAuth(mac.token) } }
                delay(40)
                val callJob = async {
                    client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"screen.snapshot","arguments":{"maxEdgePx":1024,"targetDeviceId":"${harmony.deviceId}"},"waitSeconds":5}""")
                    }
                }
                val items = withTimeout(2_000) { json.decodeFromString<List<DeviceCallPollItem>>(macPoll.await().bodyAsText()) }
                assertEquals("screen.snapshot", items.single().tool)
                assertEquals(ios.deviceId, items.single().args["targetDeviceId"]?.jsonPrimitive?.content)
                for (relayId in listOf("missing-relay", wrongOwner.id, wrongRecipient.id, privateScreenshot.id)) {
                    val submitted = client.post("/v2/devices/self/calls/${items.single().callId}/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"relayId":"$relayId","mimeType":"image/png"}}""")
                    }
                    assertEquals(if (relayId == privateScreenshot.id) HttpStatusCode.OK else HttpStatusCode.BadRequest, submitted.status)
                }
                json.decodeFromString<ClientDeviceCallResponse>(withTimeout(2_000) { callJob.await().bodyAsText() })
            }
            assertEquals("completed", syncResult.status)
            assertEquals(privateScreenshot.id, syncResult.result?.jsonObject?.get("relayId")?.jsonPrimitive?.content)

            // 8. Rate limit (> 6 calls/min on target) returns status=failed, error.code=rate_limited
            repeat(4) {
                val r = json.decodeFromString<ClientDeviceCallResponse>(
                    client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"mac_open_url","arguments":{},"waitSeconds":0}""")
                    }.bodyAsText(),
                )
                assertEquals("pending", r.status)
                val drain = json.decodeFromString<List<DeviceCallPollItem>>(
                    client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
                )
                client.post("/v2/devices/self/calls/${drain.single().callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{}}""")
                }
            }
            val rateLimited = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"mac_open_url","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("failed", rateLimited.status)
            assertEquals("rate_limited", rateLimited.error?.code)

            client.put("/v2/devices/self/capabilities") {
                bearerAuth(harmony.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","tools":["device_clipboard_read"],"consent":{"clipboard":true}}""")
            }
            client.get("/v2/devices/self/calls?wait=0") { bearerAuth(harmony.token) }
            val fanOut = client.post("/v2/devices/${harmony.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"device_clipboard_read","arguments":{}}""")
            }
            assertEquals("rate_limited", json.decodeFromString<ClientDeviceCallResponse>(fanOut.bodyAsText()).error?.code)

            nowSec.addAndGet(601)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/devices/calls/${syncResult.callId}") { bearerAuth(ios.token) }.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `screen-peek supports any platform declaring screen snapshot and uploadToRelay returning relayId`() = testApplication {
        val dir = tempDir("xdev-p0-screen-peek")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val mac = pair(state, "macos", "Studio Mac")
        val harmony = pair(state, "harmony", "Huawei Pura")
        application { configureCloudGateway(state) }

        try {
            // 1. Auth required
            assertEquals(
                HttpStatusCode.Unauthorized,
                client.post("/v2/devices/screen-peek") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"uploadToRelay":true}""")
                }.status,
            )

            // 2. Invalid uploadToRelay rejected
            assertEquals(
                HttpStatusCode.BadRequest,
                client.post("/v2/devices/screen-peek") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"uploadToRelay":"yes"}""")
                }.status,
            )

            // 3. Offline when Mac hasn't polled yet
            client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","platform":"macos","tools":["screen.snapshot"],"consent":{"screen.snapshot":true}}""")
            }
            val offlinePeek = json.parseToJsonElement(
                client.post("/v2/devices/screen-peek") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"deviceId":"${mac.deviceId}","uploadToRelay":true}""")
                }.bodyAsText(),
            ).jsonObject
            assertEquals("offline", offlinePeek["status"]?.jsonPrimitive?.content)

            // 4. Mac comes online with screen.snapshot (NOT Android!) and handles uploadToRelay=true
            assertEquals(HttpStatusCode.OK, client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.status)

            val peekJson = coroutineScope {
                val peekJob = async {
                    client.post("/v2/devices/screen-peek") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"deviceId":"${mac.deviceId}","maxEdgePx":1600,"uploadToRelay":true}""")
                    }
                }
                var callItem: DeviceCallPollItem? = null
                repeat(20) {
                    val items = json.decodeFromString<List<DeviceCallPollItem>>(
                        client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
                    )
                    if (items.isNotEmpty()) {
                        callItem = items.single()
                        return@repeat
                    }
                    delay(25)
                }
                val item = assertNotNull(callItem)
                assertEquals("screen.snapshot", item.tool)
                assertEquals("true", item.args["uploadToRelay"]?.jsonPrimitive?.content)
                assertEquals("1600", item.args["maxEdgePx"]?.jsonPrimitive?.content)
                assertEquals(ios.deviceId, item.args["targetDeviceId"]?.jsonPrimitive?.content)

                // Mac uploads a > 64 KiB screenshot directly to /v2/relay/items targeting iOS
                val largePngBytes = ByteArray(80_000) { (it % 251).toByte() }
                val relayResp = client.post("/v2/relay/items") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody(
                        """{"kind":"image","mimeType":"image/png","targetDeviceId":"${ios.deviceId}","dataBase64":"${Base64.getEncoder().encodeToString(largePngBytes)}"}""",
                    )
                }
                assertEquals(HttpStatusCode.Created, relayResp.status)
                val uploadedRelayId = json.decodeFromString<RelayItemMetadata>(relayResp.bodyAsText()).id

                // Mac returns only relayId in /result (well under 64 KiB)
                val resSubmit = client.post("/v2/devices/self/calls/${item.callId}/result") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"status":"ok","result":{"relayId":"$uploadedRelayId","mimeType":"image/png"}}""")
                }
                assertEquals(HttpStatusCode.OK, resSubmit.status)

                val resp = peekJob.await()
                assertEquals(HttpStatusCode.OK, resp.status)
                json.parseToJsonElement(resp.bodyAsText()).jsonObject
            }

            assertEquals("ok", peekJson["status"]?.jsonPrimitive?.content)
            assertEquals(mac.deviceId, peekJson["deviceId"]?.jsonPrimitive?.content)
            assertEquals("image/png", peekJson["mimeType"]?.jsonPrimitive?.content)
            val relayId = assertNotNull(peekJson["relayId"]?.jsonPrimitive?.content)
            assertNull(peekJson["dataBase64"])

            // iOS can download the screenshot; Harmony cannot
            assertEquals(HttpStatusCode.OK, client.get("/v2/relay/items/$relayId") { bearerAuth(ios.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$relayId") { bearerAuth(harmony.token) }.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `handoff supports contract v2 fields, 256 KiB limit, 30 messages with relay attachments, and legacy compatibility`() = testApplication {
        val dir = tempDir("xdev-p0-handoff")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val mac = pair(state, "macos", "Studio Mac")
        application { configureCloudGateway(state) }

        try {
            // 1. Auth required
            assertEquals(
                HttpStatusCode.Unauthorized,
                client.post("/v2/handoff") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"summary":"test"}""")
                }.status,
            )

            // 2. Contract §2.3 fields: 30 messages + attachments.relayId + pendingTask + sourceConversationId + sourceDeviceName
            val attachment = uploadRelay(client, ios.token, mac.deviceId, "application/pdf")
            val thirtyMessages = (1..30).map { idx ->
                HandoffRecentMessage(
                    role = if (idx % 2 == 1) "user" else "assistant",
                    text = "消息 #$idx",
                    attachments = if (idx == 30) {
                        listOf(HandoffMessageAttachment(relayId = attachment.id, mimeType = "application/pdf", name = "spec.pdf"))
                    } else emptyList(),
                )
            }
            val createResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            targetDeviceId = mac.deviceId,
                            sourceDeviceName = "Arquiel 的 iPhone",
                            sourceConversationId = "conv-ios-42",
                            title = "跨设备合同联调",
                            summary = "接".repeat(801),
                            messages = thirtyMessages,
                            pendingTask = "检查 Android 虚拟屏自动刷新",
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, createResp.status)
            val created = json.decodeFromString<HandoffItem>(createResp.bodyAsText())
            assertEquals("conv-ios-42", created.sourceConversationId)
            assertEquals("conv-ios-42", created.conversationId) // backward compatible
            assertEquals("Arquiel 的 iPhone", created.sourceDeviceName)
            assertEquals("检查 Android 虚拟屏自动刷新", created.pendingTask)
            assertEquals(30, created.messages.size)
            assertEquals(800, created.summary.length)
            assertEquals(12, created.recentMessages.size)
            assertTrue(created.recentMessages.last().attachments.isEmpty())
            assertEquals(attachment.id, created.messages.last().attachments.single().relayId)
            assertEquals("spec.pdf", created.messages.last().attachments.single().name)
            assertEquals(created.createdAtMs + 900_000L, created.expiresAtMs)

            val outsideRelayAudience = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(HandoffCreateRequest(summary = "广播接力", messages = thirtyMessages)))
            }
            assertEquals(HttpStatusCode.BadRequest, outsideRelayAudience.status)
            assertTrue(outsideRelayAudience.bodyAsText().contains("invalid_attachment_relay_id"))

            val badRole = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"summary":"接力","messages":[{"role":"system","text":"旧版专用"}]}""")
            }
            assertEquals(HttpStatusCode.BadRequest, badRole.status)

            // 3. >30 messages are truncated from newest to oldest (keeping latest 30) instead of hard-rejecting 400
            val thirtyOneResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            summary = "超消息条数截断",
                            messages = (1..31).map { HandoffRecentMessage(role = "user", text = "m$it") },
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, thirtyOneResp.status)
            val truncatedItem = json.decodeFromString<HandoffItem>(thirtyOneResp.bodyAsText())
            assertEquals("continue", truncatedItem.kind)
            assertEquals(30, truncatedItem.messages.size)
            assertEquals("m2", truncatedItem.messages.first().text)
            assertEquals("m31", truncatedItem.messages.last().text)

            // 3b. Phase 2 return_result kind + targetConversationId + invalid kind rejection
            val returnResultResp = client.post("/v2/handoff") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            kind = "return_result",
                            targetDeviceId = ios.deviceId,
                            targetConversationId = "conv-ios-42",
                            sourceConversationId = "conv-mac-99",
                            summary = "Mac 已整理完成并带回结果",
                            messages = listOf(HandoffRecentMessage(role = "assistant", text = "最终结论如下")),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, returnResultResp.status)
            val returnedItem = json.decodeFromString<HandoffItem>(returnResultResp.bodyAsText())
            assertEquals("return_result", returnedItem.kind)
            assertEquals("conv-ios-42", returnedItem.targetConversationId)
            assertEquals("conv-mac-99", returnedItem.sourceConversationId)

            val badKindResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"kind":"invalid_kind","summary":"bad"}""")
            }
            assertEquals(HttpStatusCode.BadRequest, badKindResp.status)

            // 4. Payload > 128 KiB and <= 256 KiB succeeds; payload > 256 KiB returns 413
            val midMessages = (1..25).map { HandoffRecentMessage(role = "user", text = "a".repeat(3_500)) }
            val midPayload = json.encodeToString(HandoffCreateRequest(summary = "大上下文接力", messages = midMessages))
            // Use 200 KiB raw JSON by padding with 25 * ~3500 + extra valid JSON spacing
            val padded180KiB = midPayload + " ".repeat((180 * 1024 - midPayload.length).coerceAtLeast(0))
            assertTrue(padded180KiB.toByteArray().size in (128 * 1024 + 1)..(256 * 1024))
            val okBigResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(padded180KiB)
            }
            assertEquals(HttpStatusCode.Created, okBigResp.status)

            val over256KiB = """{"summary":"too big"}""" + " ".repeat(256 * 1024 + 64)
            val tooBigResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(over256KiB)
            }
            assertEquals(HttpStatusCode.PayloadTooLarge, tooBigResp.status)

            // 5. Legacy fields (conversationId + recentMessages) still work
            val legacyResp = client.post("/v2/handoff") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"conversationId":"legacy-c1","host":"cloud","summary":"${"接".repeat(801)}","recentMessages":[{"role":"system","text":"${"a".repeat(1001)}"}]}""")
            }
            assertEquals(HttpStatusCode.Created, legacyResp.status)
            val legacyItem = json.decodeFromString<HandoffItem>(legacyResp.bodyAsText())
            assertEquals("legacy-c1", legacyItem.conversationId)
            assertEquals("legacy-c1", legacyItem.sourceConversationId)
            assertEquals(1, legacyItem.recentMessages.size)
            assertEquals(1, legacyItem.messages.size)
            assertEquals(801, legacyItem.summary.length)
            assertEquals(1000, legacyItem.recentMessages.single().text.length)

            // Mac receives all four handoffs via /v2/handoff/latest (initial + truncated + big + legacy)
            val latest = json.decodeFromString<HandoffListResponse>(
                client.get("/v2/handoff/latest") { bearerAuth(mac.token) }.bodyAsText(),
            )
            assertEquals(4, latest.items.size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `a busy sender displaces its own handoffs first when the store is full`() {
        val store = HandoffStore(maxItems = 2)
        val ios = PairedDevice("ios", "iPhone", "ios", "", pairedAt = 0.0, lastSeenAt = 0.0)
        val android = ios.copy(id = "android", name = "Android", platform = "android")
        val mac = ios.copy(id = "mac", name = "Mac", platform = "macos")

        for ((sender, summary) in listOf(ios to "保留", android to "初始接力", android to "最新接力")) {
            val result = store.create(sender, HandoffCreateRequest(targetDeviceId = mac.id, summary = summary))
            assertTrue(result is HandoffCreateOutcome.Created)
        }
        assertEquals(setOf("保留", "最新接力"), store.listLatestForTarget(mac).items.map { it.summary }.toSet())
    }

    @Test
    fun `cross-device inbox aggregates approvals, handoffs, relayItems, and initiator-only callReceipts with since filtering`() = testApplication {
        val dir = tempDir("xdev-p0-inbox")
        val nowSec = AtomicLong(1_765_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val mac = pair(state, "macos", "Studio Mac")
        val android = pair(state, "android", "Xiaomi Phone")
        application { configureCloudGateway(state) }

        try {
            // 1. Auth & since validation
            assertEquals(HttpStatusCode.Unauthorized, client.get("/v2/cross-device/inbox").status)
            assertEquals(HttpStatusCode.BadRequest, client.get("/v2/cross-device/inbox?since=-1") { bearerAuth(ios.token) }.status)
            assertEquals(HttpStatusCode.BadRequest, client.get("/v2/cross-device/inbox?since=abc") { bearerAuth(ios.token) }.status)

            // 2. Seed one pending approval, one handoff to iOS, one relayItem to iOS, and one completed call initiated by iOS
            state.upsertSession(
                SessionDto(
                    key = "amber:work:wi-inbox-1",
                    subject = "执行部署脚本",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = nowSec.get().toDouble(),
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-inbox-1",
                        tool = "workspace_file_write",
                        detail = "更新配置",
                        highRisk = false,
                        riskLevel = "L2",
                        requiresLocalApproval = false,
                    ),
                ),
            )

            // Handoff from Mac -> iOS
            assertEquals(
                HttpStatusCode.Created,
                client.post("/v2/handoff") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"targetDeviceId":"${ios.deviceId}","sourceConversationId":"mac-c1","title":"继续讨论","summary":"Mac 发起接力","messages":[{"role":"user","text":"继续"}]}""")
                }.status,
            )

            // Relay item from Mac -> iOS
            assertEquals(
                HttpStatusCode.Created,
                client.post("/v2/relay/items") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"kind":"clipboard","targetDeviceId":"${ios.deviceId}","mimeType":"text/plain","text":"同步给 iPhone 的链接"}""")
                }.status,
            )

            // Call initiated by iOS -> Mac, settled with ok
            client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","platform":"macos","tools":["device_status"],"consent":{"deviceStatus":true}}""")
            }
            client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }
            val iosCall = json.decodeFromString<ClientDeviceCallResponse>(
                client.post("/v2/devices/${mac.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"tool":"device_status","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            val drained = json.decodeFromString<List<DeviceCallPollItem>>(
                client.get("/v2/devices/self/calls?wait=0") { bearerAuth(mac.token) }.bodyAsText(),
            )
            client.post("/v2/devices/self/calls/${drained.single().callId}/result") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"status":"ok","result":{"batteryPercent":100}}""")
            }

            // 3. First inbox fetch on iOS (since=0) gets all 4 categories
            val inbox1 = json.decodeFromString<CrossDeviceInboxResponse>(
                client.get("/v2/cross-device/inbox?since=0") { bearerAuth(ios.token) }.bodyAsText(),
            )
            assertEquals(nowSec.get() * 1_000L, inbox1.now)
            assertEquals(1, inbox1.approvals.size)
            assertEquals("tc-inbox-1", inbox1.approvals.single().toolCallId)
            assertEquals(1, inbox1.handoffs.size)
            assertEquals("mac-c1", inbox1.handoffs.single().sourceConversationId)
            assertEquals(1, inbox1.relayItems.size)
            assertEquals("clipboard", inbox1.relayItems.single().kind)
            assertEquals(1, inbox1.callReceipts.size)
            assertEquals(iosCall.callId, inbox1.callReceipts.single().callId)
            assertEquals("completed", inbox1.callReceipts.single().status)

            // 4. Android does NOT see iOS-targeted handoff, relayItem, or iOS's callReceipt (only shared pending approval)
            val androidInbox = json.decodeFromString<CrossDeviceInboxResponse>(
                client.get("/v2/cross-device/inbox?since=0") { bearerAuth(android.token) }.bodyAsText(),
            )
            assertEquals(1, androidInbox.approvals.size)
            assertTrue(androidInbox.handoffs.isEmpty())
            assertTrue(androidInbox.relayItems.isEmpty())
            assertTrue(androidInbox.callReceipts.isEmpty())

            // 5. A write after the snapshot can land in the same millisecond as its cursor.
            val atBoundary = client.post("/v2/handoff") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"targetDeviceId":"${ios.deviceId}","summary":"时间戳相同的新接力"}""")
            }
            assertEquals(HttpStatusCode.Created, atBoundary.status)
            nowSec.addAndGet(5)
            val inbox2 = json.decodeFromString<CrossDeviceInboxResponse>(
                client.get("/v2/cross-device/inbox?since=${inbox1.now}") { bearerAuth(ios.token) }.bodyAsText(),
            )
            assertEquals(nowSec.get() * 1_000L, inbox2.now)
            assertEquals(1, inbox2.approvals.size)
            val boundaryId = json.decodeFromString<HandoffItem>(atBoundary.bodyAsText()).id
            assertEquals(setOf(boundaryId, inbox1.handoffs.single().id), inbox2.handoffs.map { it.id }.toSet())
            assertEquals(inbox1.relayItems, inbox2.relayItems)
            assertEquals(inbox1.callReceipts, inbox2.callReceipts)

            // 6. New handoff after inbox1.now shows up on next incremental poll
            nowSec.addAndGet(2)
            assertEquals(
                HttpStatusCode.Created,
                client.post("/v2/handoff") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"targetDeviceId":"${ios.deviceId}","summary":"第二条接力"}""")
                }.status,
            )
            val inbox3 = json.decodeFromString<CrossDeviceInboxResponse>(
                client.get("/v2/cross-device/inbox?since=${inbox2.now}") { bearerAuth(ios.token) }.bodyAsText(),
            )
            assertEquals(1, inbox3.handoffs.size)
            assertEquals("第二条接力", inbox3.handoffs.single().summary)
            assertTrue(inbox3.relayItems.isEmpty())
            assertTrue(inbox3.callReceipts.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }
}

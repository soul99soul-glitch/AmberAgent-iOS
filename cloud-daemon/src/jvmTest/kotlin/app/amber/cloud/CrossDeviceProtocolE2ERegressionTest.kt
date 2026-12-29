package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.ApnsConfig
import app.amber.cloud.gateway.ApnsPushSender
import app.amber.cloud.gateway.ApprovalResolveRequest
import app.amber.cloud.gateway.ApprovalResolveResponse
import app.amber.cloud.gateway.BoardItemDto
import app.amber.cloud.gateway.BoardResponseDto
import app.amber.cloud.gateway.ClientDeviceCallResponse
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.CrossDeviceEventBus
import app.amber.cloud.gateway.CrossDeviceEventEnvelope
import app.amber.cloud.gateway.CrossDeviceInboxResponse
import app.amber.cloud.gateway.CrossDeviceOrchestrationCard
import app.amber.cloud.gateway.DeviceApprovalReportRequest
import app.amber.cloud.gateway.DeviceApprovalReportResponse
import app.amber.cloud.gateway.DeviceCallPollItem
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceCapabilitiesSnapshot
import app.amber.cloud.gateway.DeviceExternalSessionsRequest
import app.amber.cloud.gateway.DeviceTasksSnapshotRequest
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.FcmConfig
import app.amber.cloud.gateway.FcmPushSender
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffDeleteResponse
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffMessageAttachment
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.HmsConfig
import app.amber.cloud.gateway.HmsPushSender
import app.amber.cloud.gateway.LanAccelConfig
import app.amber.cloud.gateway.LanTicketIssueResponse
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.RelayItemCreateRequest
import app.amber.cloud.gateway.RelayItemDeleteResponse
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayItemMetadata
import app.amber.cloud.gateway.ScheduleListResponseDto
import app.amber.cloud.gateway.ScheduleSummaryDto
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.StatusResponseDto
import app.amber.cloud.gateway.WorkerDeviceCallAuthContext
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.gateway.configureDialogueRoutes
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.WorkItemState
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.DeviceToolInvokeExecutor
import com.sun.net.httpserver.HttpServer
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.prepareGet
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.contentType
import io.ktor.http.headersOf
import io.ktor.server.application.call
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import io.ktor.utils.io.readLine
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.io.File
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.URI
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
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

    @Test
    fun `mac_run_task acceptance keeps its worker pending and terminal error reaches the originating conversation`() = testApplication {
        val dir = tempDir("xdev-mac-accepted-error")
        val state = CloudGatewayState(dir)
        val executor = DeviceToolInvokeExecutor(state, CloudMemoryStore(File(dir, "memory")))
        application { configureCloudGateway(state) }
        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone")
            val mac = pairViaHttp(client, state, "macos", "Mac")
            announceCapabilities(client, mac, listOf("mac_run_task", "mac_open_url"), mapOf("mac_run_task" to true, "mac_open_url" to true), bringOnline = false)
            coroutineScope {
                val macSse = openSse(client, state, mac)
                val iosSse = openSse(client, state, iphone)
                try {
                    val worker = async {
                        withContext(WorkerDeviceCallAuthContext("cloud-task", true, "conv-mac-error", iphone.deviceId, iphone.name, "Mac 文件整理")) {
                            executor.executeDeviceCall(buildJsonObject {
                                put("deviceId", mac.deviceId)
                                put("tool", "mac_run_task")
                                put("arguments", buildJsonObject { put("task", "整理文件") })
                            })
                        }
                    }
                    val callId = macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED).payload.jsonObject.getValue("callId").jsonPrimitive.content
                    suspend fun submit(body: String, id: String = callId) = client.post("/v2/devices/self/calls/$id/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                    val acceptedBody = """{"status":"accepted","result":{"accepted":true,"workItemId":"mac-work-error"}}"""
                    assertEquals(HttpStatusCode.OK, submit(acceptedBody).status)
                    assertNull(withTimeoutOrNull(100L) { worker.await() })
                    assertTrue(pollInbox(client, iphone).callReceipts.none { it.callId == callId })

                    val failure = """{"status":"error","result":{"summary":"Mac 找不到指定文件","workItemId":"mac-work-error"}}"""
                    assertEquals(HttpStatusCode.OK, submit(failure).status)
                    val workerReceipt = withTimeout(2_000) { worker.await() }
                    assertEquals("failed", workerReceipt["status"]?.jsonPrimitive?.content)
                    assertEquals("Mac 找不到指定文件", workerReceipt["error"]?.jsonObject?.get("message")?.jsonPrimitive?.content)
                    val evt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED)
                    assertEquals("conv-mac-error", evt.conversationId)
                    val receipt = json.decodeFromString<ClientDeviceCallResponse>(evt.payload.toString())
                    assertEquals("failed", receipt.status)
                    assertEquals("Mac 找不到指定文件", receipt.error?.message)
                    assertEquals(receipt, pollInbox(client, iphone).callReceipts.single { it.callId == callId })

                    val unrelated = client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"mac_open_url","arguments":{"url":"https://example.test"},"waitSeconds":0}""")
                    }
                    assertEquals(HttpStatusCode.OK, unrelated.status)
                    val unrelatedId = json.decodeFromString<ClientDeviceCallResponse>(unrelated.bodyAsText()).callId
                    val rejected = submit(acceptedBody, unrelatedId)
                    assertEquals(HttpStatusCode.BadRequest, rejected.status)
                    assertEquals("invalid_result_status", json.parseToJsonElement(rejected.bodyAsText()).jsonObject["error"]?.jsonPrimitive?.content)
                } finally {
                    macSse.close()
                    iosSse.close()
                }
            }
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun `mac_run_task expires thirty minutes after the first acceptance and fails its orchestration step`() = testApplication {
        val dir = tempDir("xdev-mac-accepted-timeout")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val executor = DeviceToolInvokeExecutor(state, CloudMemoryStore(File(dir, "memory")))
        application { configureCloudGateway(state) }
        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone")
            val mac = pairViaHttp(client, state, "macos", "Mac")
            announceCapabilities(client, mac, listOf("mac_run_task"), mapOf("mac_run_task" to true), bringOnline = false)
            coroutineScope {
                val macSse = openSse(client, state, mac)
                val iosSse = openSse(client, state, iphone)
                try {
                    val worker = async {
                        withContext(WorkerDeviceCallAuthContext("cloud-task", true, "conv-mac-timeout", iphone.deviceId, iphone.name, "Mac 文件整理")) {
                            executor.executeDeviceCall(buildJsonObject {
                                put("deviceId", mac.deviceId)
                                put("tool", "mac_run_task")
                                put("stepId", "s1")
                                put("arguments", buildJsonObject { put("task", "整理文件") })
                            })
                        }
                    }
                    val callId = macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED).payload.jsonObject.getValue("callId").jsonPrimitive.content
                    val running = iosSse.nextEvent(CrossDeviceEventBus.EVENT_ORCHESTRATION_STEP_UPDATED)
                    assertEquals("running", json.decodeFromString<CrossDeviceOrchestrationCard>(running.payload.toString()).payload.steps.single().status)
                    suspend fun submit(body: String) = client.post("/v2/devices/self/calls/$callId/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                    nowSec.addAndGet(10)
                    val acceptedBody = """{"status":"accepted","result":{"accepted":true,"workItemId":"mac-work-timeout"}}"""
                    assertEquals(HttpStatusCode.OK, submit(acceptedBody).status)
                    nowSec.addAndGet(1_799)
                    val retry = submit(acceptedBody)
                    assertEquals(HttpStatusCode.OK, retry.status)
                    assertEquals("true", json.parseToJsonElement(retry.bodyAsText()).jsonObject["replayed"]?.jsonPrimitive?.content)
                    assertFalse(worker.isCompleted)
                    assertTrue(pollInbox(client, iphone).callReceipts.none { it.callId == callId })

                    nowSec.incrementAndGet()
                    state.deviceToolMailbox.expireStaleCalls()
                    val expired = withTimeout(2_000) { worker.await() }
                    val timeoutMessage = "Mac 没有在 30 分钟内返回结果"
                    assertEquals("failed", expired["status"]?.jsonPrimitive?.content)
                    assertEquals(timeoutMessage, expired["error"]?.jsonObject?.get("message")?.jsonPrimitive?.content)
                    val events = List(2) { iosSse.nextEvent() }
                    val failedStep = events.single { it.type == CrossDeviceEventBus.EVENT_ORCHESTRATION_STEP_UPDATED }
                    val card = json.decodeFromString<CrossDeviceOrchestrationCard>(failedStep.payload.toString())
                    assertEquals("failed", card.payload.steps.single().status)
                    assertEquals(timeoutMessage, card.payload.steps.single().outputSummary)
                    val receipt = events.single { it.type == CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED }
                    assertEquals("conv-mac-timeout", receipt.conversationId)
                    assertEquals(timeoutMessage, pollInbox(client, iphone).callReceipts.single { it.callId == callId }.error?.message)
                    val late = submit("""{"status":"ok","result":{"summary":"已完成","workItemId":"mac-work-timeout"}}""")
                    assertEquals(HttpStatusCode.Gone, late.status)
                } finally {
                    macSse.close()
                    iosSse.close()
                }
            }
        } finally {
            state.close()
            dir.deleteRecursively()
        }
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

            // Cloud records Mac's pending L2 remote approval, a cloud L3 approval, and an L3 local-only Mac approval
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

            // Paired foreground app with biometric confirmation releases cloud L3.
            val cloudApprove = client.post("/v2/approvals/${highRiskApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Surface", "app")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", trustedForeground = true, biometricVerified = true)))
            }
            assertEquals(HttpStatusCode.OK, cloudApprove.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(cloudApprove.bodyAsText()).status)

            // A target-local operation still requires the decision on that device.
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

            val localRemoteResponse = client.post("/v2/approvals/${localOnlyApproval.id}/resolve") {
                bearerAuth(iphone.token)
                header("X-Amber-Trusted-Foreground", "true")
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.Forbidden, localRemoteResponse.status)
            assertEquals("requires_local_approval", json.parseToJsonElement(localRemoteResponse.bodyAsText()).jsonObject["code"]?.jsonPrimitive?.content)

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

            // Only the local-only L3 item remains pending alongside the completed L2 call receipt.
            val afterInbox = pollInbox(client, iphone, since = 0L)
            assertEquals(setOf(localOnlyApproval.id), afterInbox.approvals.map { it.id }.toSet())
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
            announceCapabilities(client, android, listOf("device_clipboard_read"), mapOf("clipboard" to true))
            announceCapabilities(client, harmony, listOf("device_clipboard_read"), mapOf("clipboard" to true))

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

            // iPhone spreads 6 default-bucket calls evenly across 3 different targets (2 each) — none of the targets hit per-target 6/min
            val targets = listOf(
                mac to "mac_open_url",
                mac to "mac_open_url",
                android to "device_clipboard_read",
                android to "device_clipboard_read",
                harmony to "device_clipboard_read",
                harmony to "device_clipboard_read",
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
                    setBody("""{"tool":"device_clipboard_read","arguments":{},"waitSeconds":0}""")
                }.bodyAsText(),
            )
            assertEquals("failed", seventh.status)
            assertEquals("rate_limited", seventh.error?.code)

            // A different initiator (Android) calling Harmony is NOT blocked by iPhone's rate window
            val otherInitiator = invokeAndComplete(android, harmony, "device_clipboard_read")
            assertEquals("pending", otherInitiator.status)

            // After 60 seconds, iPhone's sliding window clears and calls succeed again
            nowSec.addAndGet(60)
            // Keep Harmony live after clock jump
            assertEquals(HttpStatusCode.OK, client.get("/v2/devices/self/calls?wait=0") { bearerAuth(harmony.token) }.status)
            val afterWindow = invokeAndComplete(iphone, harmony, "device_clipboard_read")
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

    // =========================================================================
    // Phase 2 Protocol E2E Helpers & Scenarios S1–S11 (§7)
    // =========================================================================

    private data class SseFrame(
        val id: String?,
        val event: String?,
        val data: String,
    )

    private class SseSubscription(
        val headers: Headers,
        val frames: Channel<SseFrame>,
        val pings: Channel<String>,
        private val job: Job,
        private val parser: Json,
    ) {
        suspend fun nextEvent(expectedType: String? = null, timeoutMs: Long = 2_000L): CrossDeviceEventEnvelope =
            withTimeout(timeoutMs) {
                while (true) {
                    val frame = frames.receive()
                    val envelope = parser.decodeFromString<CrossDeviceEventEnvelope>(frame.data)
                    assertEquals(envelope.eventSeq.toString(), frame.id)
                    assertEquals(envelope.type, frame.event)
                    if (expectedType == null || envelope.type == expectedType) {
                        return@withTimeout envelope
                    }
                }
                error("unreachable")
            }

        suspend fun close() {
            job.cancel()
            frames.close()
            pings.close()
            runCatching { job.join() }
        }
    }

    private suspend fun CoroutineScope.openSse(
        client: HttpClient,
        state: CloudGatewayState,
        device: SimDevice,
        after: Long? = null,
        lastEventId: Long? = null,
        topics: String? = null,
        deviceState: String = "active",
    ): SseSubscription {
        val queryParts = buildList {
            if (after != null) add("after=$after")
            if (topics != null) add("topics=$topics")
            add("deviceState=$deviceState")
        }
        val url = "/v2/events/stream?${queryParts.joinToString("&")}"
        val frames = Channel<SseFrame>(capacity = Channel.UNLIMITED)
        val pings = Channel<String>(capacity = Channel.UNLIMITED)
        val headersDeferred = CompletableDeferred<Headers>()

        val job = launch {
            try {
                client.prepareGet(url) {
                    bearerAuth(device.token)
                    header(HttpHeaders.Accept, ContentType.Text.EventStream.toString())
                    if (lastEventId != null) {
                        header("Last-Event-ID", lastEventId.toString())
                    }
                }.execute { response ->
                    assertEquals(HttpStatusCode.OK, response.status, "SSE connect failed: ${response.status}")
                    headersDeferred.complete(response.headers)
                    val ch = response.bodyAsChannel()
                    var currentId: String? = null
                    var currentEvent: String? = null
                    val dataLines = StringBuilder()
                    while (!ch.isClosedForRead) {
                        val line = ch.readLine() ?: break
                        when {
                            line.startsWith(": ") -> {
                                pings.trySend(line.removePrefix(": ").trim())
                            }
                            line.startsWith("id:") -> {
                                currentId = line.removePrefix("id:").trim()
                            }
                            line.startsWith("event:") -> {
                                currentEvent = line.removePrefix("event:").trim()
                            }
                            line.startsWith("data:") -> {
                                if (dataLines.isNotEmpty()) dataLines.append('\n')
                                dataLines.append(line.removePrefix("data:").trim())
                            }
                            line.isEmpty() -> {
                                if (dataLines.isNotEmpty()) {
                                    frames.trySend(SseFrame(currentId, currentEvent, dataLines.toString()))
                                    currentId = null
                                    currentEvent = null
                                    dataLines.setLength(0)
                                }
                            }
                        }
                    }
                }
            } catch (_: Exception) {
                if (!headersDeferred.isCompleted) {
                    headersDeferred.completeExceptionally(IllegalStateException("SSE failed before headers"))
                }
            }
        }

        val headers = withTimeout(3_000L) { headersDeferred.await() }
        // Wait briefly until server registers SSE liveness & flow collector.
        repeat(40) {
            if (state.deviceToolMailbox.isLive(device.deviceId)) return@repeat
            delay(10)
        }
        delay(25)
        return SseSubscription(headers, frames, pings, job, json)
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private suspend fun closeKernel(kernel: CloudAgentKernel) {
        kernel.router.awaitIdle(includeWorkers = true)
        kernel.nativeDialogue.closeAndJoin()
        kernel.conversationTagger.closeAndJoin()
        kernel.commitmentExtractor.closeAndJoin()
        kernel.supertagStore.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
        kernel.gatewayState.eventBus.close()
        kernel.gatewayState.macMergeStore.close()
    }

    private fun generateEcPem(): String {
        val kp = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        return buildString {
            appendLine("-----BEGIN PRIVATE KEY-----")
            appendLine(Base64.getMimeEncoder(64, "\n".toByteArray()).encodeToString(kp.private.encoded))
            appendLine("-----END PRIVATE KEY-----")
        }
    }

    private fun generateRsaPem(): String {
        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        return buildString {
            appendLine("-----BEGIN PRIVATE KEY-----")
            appendLine(Base64.getMimeEncoder(64, "\n".toByteArray()).encodeToString(kp.private.encoded))
            appendLine("-----END PRIVATE KEY-----")
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.1 S1: 选目标 Mac 接力（SSE <1s 送达）+ 完整附件 + return_result 带回原对话
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S1 - phone selects Mac handoff via SSE with attachment and return_result back to origin conversation`() = testApplication {
        val dir = tempDir("xdev-p2-s1")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")

            // Data boundary: local-only conversation on iPhone writes zero data to cloud before explicit handoff
            assertTrue(pollInbox(client, mac).handoffs.isEmpty())
            assertTrue(pollInbox(client, mac).relayItems.isEmpty())

            coroutineScope {
                val iosSse = openSse(client, state, iphone)
                val macSse = openSse(client, state, mac)
                val androidSse = openSse(client, state, android)
                try {
                    val pdfBytes = "%PDF-1.7\n%Phase2-S1-Contract\n".toByteArray() + ByteArray(8_192) { (it * 13 and 0xFF).toByte() }
                    val relay1 = uploadRelay(
                        client = client,
                        sender = iphone,
                        kind = "file",
                        mimeType = "application/pdf",
                        targetDeviceId = mac.deviceId,
                        filename = "contract.pdf",
                        bytes = pdfBytes,
                    )
                    val convIos = "conv-ios-s1"
                    val roundtripId = "rt_9f3c7d2a1b4e4f8ea2b1c3d4e5f60718"
                    val createResp = client.post("/v2/handoff") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                HandoffCreateRequest(
                                    kind = "continue",
                                    roundtripId = roundtripId,
                                    autoReturn = true,
                                    targetDeviceId = mac.deviceId,
                                    sourceDeviceName = iphone.name,
                                    sourceConversationId = convIos,
                                    title = "合同审核接力",
                                    summary = "手机端已完成初读，请 Mac 继续整理重点条款",
                                    messages = listOf(
                                        HandoffRecentMessage(role = "user", text = "帮我看这份合同"),
                                        HandoffRecentMessage(
                                            role = "assistant",
                                            text = "已定位到关键条款，建议在 Mac 上继续整理",
                                            attachments = listOf(HandoffMessageAttachment(relay1.id, "application/pdf", "contract.pdf")),
                                        ),
                                    ),
                                    pendingTask = "输出重点清单并带回手机",
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, createResp.status)
                    val handoff1 = json.decodeFromString<HandoffItem>(createResp.bodyAsText())
                    assertEquals("continue", handoff1.kind)

                    // Mac receives handoff.created over SSE in <1s; Android must NOT receive targeted handoff
                    val macEvent = macSse.nextEvent(CrossDeviceEventBus.EVENT_HANDOFF_CREATED, timeoutMs = 1_000L)
                    val receivedHandoff = json.decodeFromString<HandoffItem>(macEvent.payload.toString())
                    assertEquals(handoff1.id, receivedHandoff.id)
                    assertEquals("continue", receivedHandoff.kind)
                    assertEquals(convIos, receivedHandoff.sourceConversationId)
                    assertEquals(JsonPrimitive(roundtripId), macEvent.payload.jsonObject["roundtripId"])
                    assertEquals(JsonPrimitive(true), macEvent.payload.jsonObject["autoReturn"])
                    assertNull(withTimeoutOrNull(150L) { androidSse.frames.receive() })

                    // Mac downloads attachment and verifies exact SHA-256 before deleting handoff
                    val dl1 = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${relay1.id}") { bearerAuth(mac.token) }.bodyAsText(),
                    )
                    assertEquals(sha256Hex(pdfBytes), sha256Hex(Base64.getDecoder().decode(assertNotNull(dl1.dataBase64))))
                    assertEquals(HttpStatusCode.OK, client.delete("/v2/handoff/${handoff1.id}") { bearerAuth(mac.token) }.status)
                    val deletedEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_HANDOFF_DELETED, timeoutMs = 1_000L)
                    assertEquals(handoff1.id, deletedEvt.payload.jsonObject["id"]?.jsonPrimitive?.content)

                    // Mac returns result via kind="return_result" + targetConversationId=convIos + output attachment
                    val resultBytes = "# 合同重点清单\n1. 交付周期\n2. 违约条款\n".toByteArray()
                    val relay2 = uploadRelay(
                        client = client,
                        sender = mac,
                        kind = "file",
                        mimeType = "text/markdown",
                        targetDeviceId = iphone.deviceId,
                        filename = "summary.md",
                        bytes = resultBytes,
                    )
                    val returnResp = client.post("/v2/handoff") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                HandoffCreateRequest(
                                    kind = "return_result",
                                    roundtripId = roundtripId,
                                    autoReturn = true,
                                    targetDeviceId = iphone.deviceId,
                                    targetConversationId = convIos,
                                    sourceDeviceName = mac.name,
                                    sourceConversationId = "conv-mac-s1",
                                    summary = "Mac 已整理完成",
                                    messages = listOf(
                                        HandoffRecentMessage(
                                            role = "assistant",
                                            text = "合同重点已整理为 summary.md",
                                            attachments = listOf(HandoffMessageAttachment(relay2.id, "text/markdown", "summary.md")),
                                        ),
                                    ),
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, returnResp.status)

                    val iosReturnEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_HANDOFF_CREATED, timeoutMs = 1_000L)
                    val returned = json.decodeFromString<HandoffItem>(iosReturnEvt.payload.toString())
                    assertEquals("return_result", returned.kind)
                    assertEquals(convIos, returned.targetConversationId)
                    assertEquals("Mac 已整理完成", returned.summary)
                    assertEquals(JsonPrimitive(roundtripId), iosReturnEvt.payload.jsonObject["roundtripId"])
                    assertEquals(JsonPrimitive(false), iosReturnEvt.payload.jsonObject["autoReturn"])

                    val dl2 = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${relay2.id}") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertEquals(sha256Hex(resultBytes), sha256Hex(Base64.getDecoder().decode(assertNotNull(dl2.dataBase64))))
                } finally {
                    iosSse.close()
                    macSse.close()
                    androidSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.1 S2: 手机经云端 SSE 让 Mac 执行任务（不启 47821，不挂 /calls 轮询）
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S2 - phone delegates mac_run_task via cloud SSE only and receives device_call completed`() = testApplication {
        val dir = tempDir("xdev-p2-s2")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            // Mac declares capabilities WITHOUT calling /v2/devices/self/calls — SSE alone makes Mac live!
            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task"),
                consent = mapOf("mac_run_task" to true),
                bringOnline = false,
            )
            assertFalse(state.deviceToolMailbox.isLive(mac.deviceId))

            coroutineScope {
                val macSse = openSse(client, state, mac)
                val iosSse = openSse(client, state, iphone)
                try {
                    assertTrue(state.deviceToolMailbox.isLive(mac.deviceId))

                    val callResp = client.post("/v2/devices/${mac.deviceId}/calls") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"tool":"mac_run_task","arguments":{"task":"截图当前桌面"},"waitSeconds":0,"conversationId":"conv-ios-s2"}""")
                    }
                    assertEquals(HttpStatusCode.OK, callResp.status)
                    val pending = json.decodeFromString<ClientDeviceCallResponse>(callResp.bodyAsText())
                    assertEquals("pending", pending.status)

                    // Mac receives device_call.queued via SSE (<1s)
                    val queuedEvt = macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_000L)
                    val queuedCall = json.decodeFromString<DeviceCallPollItem>(queuedEvt.payload.toString())
                    assertEquals(pending.callId, queuedCall.callId)
                    assertEquals("mac_run_task", queuedCall.tool)

                    repeat(2) { attempt ->
                        val accepted = client.post("/v2/devices/self/calls/${queuedCall.callId}/result") {
                            bearerAuth(mac.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"status":"accepted","result":{"accepted":true,"workItemId":"mac-work-s2"}}""")
                        }
                        assertEquals(HttpStatusCode.OK, accepted.status, accepted.bodyAsText())
                        assertEquals((attempt > 0).toString(), json.parseToJsonElement(accepted.bodyAsText()).jsonObject["replayed"]?.jsonPrimitive?.content)
                    }
                    assertTrue(pollInbox(client, iphone).callReceipts.none { it.callId == pending.callId })
                    assertNull(withTimeoutOrNull(100) { iosSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED) })
                    nowSec.addAndGet(61)

                    // Mac uploads >64KiB screenshot to relay targeting iPhone and submits result
                    val shotBytes = ByteArray(75_000) { (it * 19 and 0xFF).toByte() }
                    val shotRelay = uploadRelay(client, mac, "image", "image/png", targetDeviceId = iphone.deviceId, filename = "desk.png", bytes = shotBytes)
                    val submitResp = client.post("/v2/devices/self/calls/${queuedCall.callId}/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"summary":"桌面截图已完成","workItemId":"mac-work-s2","attachments":[{"relayId":"${shotRelay.id}","mimeType":"image/png","name":"desk.png"}]}}""")
                    }
                    assertEquals(HttpStatusCode.OK, submitResp.status)

                    // iPhone receives device_call.completed via SSE (<1s)
                    val completedEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED, timeoutMs = 1_000L)
                    assertEquals("conv-ios-s2", completedEvt.conversationId)
                    val receipt = json.decodeFromString<ClientDeviceCallResponse>(completedEvt.payload.toString())
                    assertEquals(pending.callId, receipt.callId)
                    assertEquals("completed", receipt.status)
                    assertTrue(pollInbox(client, iphone).callReceipts.any { it.callId == pending.callId })

                    val dl = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${shotRelay.id}") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertEquals(sha256Hex(shotBytes), sha256Hex(Base64.getDecoder().decode(assertNotNull(dl.dataBase64))))
                } finally {
                    macSse.close()
                    iosSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.1 S3: 经 SSE 看屏 Mac 与 Android + 私密 relay + 撤回授权返回 device_denied
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S3 - screen-peek Mac and Android via SSE with private relay and consent revocation`() = testApplication {
        val dir = tempDir("xdev-p2-s3")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            announceCapabilities(client, mac, listOf("screen.snapshot"), mapOf("screen.snapshot" to true), bringOnline = false)
            announceCapabilities(client, android, listOf("screen.snapshot"), mapOf("screen.snapshot" to true), bringOnline = false)

            coroutineScope {
                val macSse = openSse(client, state, mac)
                val androidSse = openSse(client, state, android)
                try {
                    for ((target, sse) in listOf(mac to macSse, android to androidSse)) {
                        val shot = ByteArray(4_096) { ((it + target.name.length) and 0xFF).toByte() }
                        val peekJob = async {
                            client.post("/v2/devices/screen-peek") {
                                bearerAuth(iphone.token)
                                contentType(ContentType.Application.Json)
                                setBody("""{"deviceId":"${target.deviceId}","uploadToRelay":true}""")
                            }
                        }
                        val queued = json.decodeFromString<DeviceCallPollItem>(
                            sse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_500L).payload.toString(),
                        )
                        assertEquals("screen.snapshot", queued.tool)
                        val rel = uploadRelay(client, target, "image", "image/jpeg", targetDeviceId = iphone.deviceId, bytes = shot)
                        assertEquals(
                            HttpStatusCode.OK,
                            client.post("/v2/devices/self/calls/${queued.callId}/result") {
                                bearerAuth(target.token)
                                contentType(ContentType.Application.Json)
                                setBody("""{"status":"ok","result":{"relayId":"${rel.id}","mimeType":"image/jpeg"}}""")
                            }.status,
                        )
                        val peekJson = json.parseToJsonElement(withTimeout(2_000L) { peekJob.await().bodyAsText() }).jsonObject
                        assertEquals("ok", peekJson["status"]?.jsonPrimitive?.content)
                        val relayId = assertNotNull(peekJson["relayId"]?.jsonPrimitive?.content)
                        assertEquals(HttpStatusCode.OK, client.get("/v2/relay/items/$relayId") { bearerAuth(iphone.token) }.status)
                        assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$relayId") { bearerAuth(harmony.token) }.status)
                    }

                    // Revoke screen.snapshot consent -> in-flight call cancelled and screen-peek returns device_denied
                    val inflightJob = async {
                        client.post("/v2/devices/screen-peek") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"deviceId":"${mac.deviceId}","uploadToRelay":true}""")
                        }
                    }
                    macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_500L)
                    announceCapabilities(client, mac, listOf("screen.snapshot"), mapOf("screen.snapshot" to false), bringOnline = false)
                    val cancelledPeek = json.parseToJsonElement(withTimeout(2_000L) { inflightJob.await().bodyAsText() }).jsonObject
                    assertEquals("call_cancelled", cancelledPeek["code"]?.jsonPrimitive?.content)

                    val deniedPeek = json.parseToJsonElement(
                        client.post("/v2/devices/screen-peek") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"deviceId":"${mac.deviceId}","uploadToRelay":true}""")
                        }.bodyAsText(),
                    ).jsonObject
                    assertEquals("device_denied", deniedPeek["status"]?.jsonPrimitive?.content)
                } finally {
                    macSse.close()
                    androidSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.1 S4: 跨设备发 1.2 MiB PDF 经 SSE 实时送达并保留原始字节
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S4 - cross-device 1_2MiB PDF relay notifies target via SSE and preserves exact bytes`() = testApplication {
        val dir = tempDir("xdev-p2-s4")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            val pdfBytes = "%PDF-1.7\n".toByteArray() + ByteArray(1_200_000) { ((it * 29 + 3) and 0xFF).toByte() }
            coroutineScope {
                val iosSse = openSse(client, state, iphone)
                try {
                    val created = uploadRelay(
                        client = client,
                        sender = mac,
                        kind = "file",
                        mimeType = "application/pdf",
                        targetDeviceId = iphone.deviceId,
                        filename = "spec-1.2mb.pdf",
                        bytes = pdfBytes,
                    )
                    val relayEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_RELAY_CREATED, timeoutMs = 1_000L)
                    val meta = json.decodeFromString<RelayItemMetadata>(relayEvt.payload.toString())
                    assertEquals(created.id, meta.id)
                    assertEquals("application/pdf", meta.mimeType)

                    val full = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${created.id}") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertEquals("application/pdf", full.mimeType)
                    assertEquals(sha256Hex(pdfBytes), sha256Hex(Base64.getDecoder().decode(assertNotNull(full.dataBase64))))
                    assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${created.id}") { bearerAuth(harmony.token) }.status)
                } finally {
                    iosSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.1 S5: Mac 上报待审批、远程 L3 批准与本机决定回执
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S5 - Mac reports L2 and L3 approvals via cloud SSE with remote L3 approved and owner decisions synced`() = testApplication {
        val dir = tempDir("xdev-p2-s5")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")
            // Also pair a non-native / untrusted surface client to verify the 3rd D6 condition
            val untrustedPair = state.pairDevice(
                secret = state.issuePairingTicket(),
                platform = "linux",
                deviceName = "CLI Viewer",
                trustedApprovalSurface = false,
            ) as CloudGatewayState.PairResult.Success

            coroutineScope {
                val macSse = openSse(client, state, mac)
                val iosSse = openSse(client, state, iphone)
                val androidSse = openSse(client, state, android, topics = "approval.created,approval.resolved")
                val harmonySse = openSse(client, state, harmony)
                try {
                    // Mac reports 1 L2 approval and 2 L3 (requiresLocalApproval=true) approvals
                    val l2Resp = client.post("/v2/devices/self/approvals") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                DeviceApprovalReportRequest(
                                    id = "mac_run1_l2",
                                    kind = "tool_approval",
                                    conversationId = "conv-s5",
                                    toolCallId = "tc-l2",
                                    toolName = "workspace_file_write",
                                    detail = "写入 notes.md",
                                    riskLevel = "L2",
                                    highRisk = false,
                                    requiresLocalApproval = false,
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, l2Resp.status)
                    val l2 = json.decodeFromString<DeviceApprovalReportResponse>(l2Resp.bodyAsText())

                    val l3Request = DeviceApprovalReportRequest(
                        id = "mac_run1_l3_approve",
                        kind = "tool_approval",
                        conversationId = "conv-s5",
                        toolCallId = "tc-l3-a",
                        toolName = "terminal_exec",
                        detail = "rm -rf /tmp/demo-build",
                        riskLevel = "L3",
                        highRisk = true,
                        requiresLocalApproval = true,
                        diffPreview = "$ rm -rf /tmp/demo-build",
                    )
                    val l3ApproveResp = client.post("/v2/devices/self/approvals") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(l3Request))
                    }
                    assertEquals(HttpStatusCode.Created, l3ApproveResp.status)

                    val l3DenyResp = client.post("/v2/devices/self/approvals") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                DeviceApprovalReportRequest(
                                    id = "mac_run1_l3_deny",
                                    kind = "tool_approval",
                                    conversationId = "conv-s5",
                                    toolCallId = "tc-l3-d",
                                    toolName = "terminal_exec",
                                    detail = "rm -rf ~/important",
                                    riskLevel = "L3",
                                    highRisk = true,
                                    requiresLocalApproval = true,
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, l3DenyResp.status)

                    // iOS / Android / Harmony all receive approval.created via SSE (<1s)
                    for (sub in listOf(iosSse, androidSse, harmonySse)) {
                        val e1 = sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_CREATED, timeoutMs = 1_000L)
                        val e2 = sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_CREATED, timeoutMs = 1_000L)
                        val e3 = sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_CREATED, timeoutMs = 1_000L)
                        assertEquals(setOf("mac_run1_l2", "mac_run1_l3_approve", "mac_run1_l3_deny"), setOf(e1, e2, e3).map { it.payload.jsonObject["id"]?.jsonPrimitive?.content }.toSet())
                    }

                    // L2 remote approve -> 200 & Mac receives approval.resolved(approved)
                    val l2Resolve = client.post("/v2/approvals/${l2.id}/resolve") {
                        bearerAuth(iphone.token)
                        header("X-Amber-Trusted-Foreground", "true")
                        header("X-Amber-Biometric-Verified", "true")
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                    }
                    assertEquals(HttpStatusCode.OK, l2Resolve.status)
                    val macResL2 = macSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED, timeoutMs = 1_000L)
                    assertEquals("approved", macResL2.payload.jsonObject["status"]?.jsonPrimitive?.content)
                    assertEquals("mac_run1_l2", macResL2.payload.jsonObject["id"]?.jsonPrimitive?.content)

                    // D6: L3 missing biometric -> 403
                    assertEquals(
                        HttpStatusCode.Forbidden,
                        client.post("/v2/approvals/mac_run1_l3_approve/resolve") {
                            bearerAuth(iphone.token)
                            header("X-Amber-Surface", "app")
                            header("X-Amber-Trusted-Foreground", "true")
                            contentType(ContentType.Application.Json)
                            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                        }.status,
                    )
                    // D6: L3 missing foreground -> 403
                    assertEquals(
                        HttpStatusCode.Forbidden,
                        client.post("/v2/approvals/mac_run1_l3_approve/resolve") {
                            bearerAuth(iphone.token)
                            header("X-Amber-Surface", "app")
                            header("X-Amber-Biometric-Verified", "true")
                            contentType(ContentType.Application.Json)
                            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                        }.status,
                    )
                    // D6: L3 from lockscreen surface -> 403
                    assertEquals(
                        HttpStatusCode.Forbidden,
                        client.post("/v2/approvals/mac_run1_l3_approve/resolve") {
                            bearerAuth(iphone.token)
                            header("X-Amber-Surface", "lockscreen")
                            header("X-Amber-Trusted-Foreground", "true")
                            header("X-Amber-Biometric-Verified", "true")
                            contentType(ContentType.Application.Json)
                            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                        }.status,
                    )
                    // D6: L3 from non-native/untrusted device -> 403
                    assertEquals(
                        HttpStatusCode.Forbidden,
                        client.post("/v2/approvals/mac_run1_l3_approve/resolve") {
                            bearerAuth(untrustedPair.token)
                            header("X-Amber-Surface", "app")
                            header("X-Amber-Trusted-Foreground", "true")
                            header("X-Amber-Biometric-Verified", "true")
                            contentType(ContentType.Application.Json)
                            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                        }.status,
                    )

                    assertTrue(pollInbox(client, iphone, since = 0L).approvals.any { it.id == l3Request.id })
                    // The paired iPhone sends both headers and JSON after Face ID succeeds.
                    val l3Remote = client.post("/v2/approvals/${l3Request.id}/resolve") {
                        bearerAuth(iphone.token)
                        header("X-Amber-Surface", "app")
                        header("X-Amber-Trusted-Foreground", "true")
                        header("X-Amber-Biometric-Verified", "true")
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", trustedForeground = true, biometricVerified = true)))
                    }
                    assertEquals(HttpStatusCode.OK, l3Remote.status)
                    val result = json.decodeFromString<ApprovalResolveResponse>(l3Remote.bodyAsText())
                    assertTrue(result.resolved)
                    assertEquals(l3Request.id, result.id)
                    assertEquals("approved", result.status)
                    assertFalse(pollInbox(client, iphone, since = 0L).approvals.any { it.id == l3Request.id })
                    val grant = macSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED).payload.jsonObject
                    assertEquals(l3Request.id, grant["id"]?.jsonPrimitive?.content)
                    assertEquals("approved", grant["status"]?.jsonPrimitive?.content)
                    assertEquals(iphone.deviceId, grant["actorDeviceId"]?.jsonPrimitive?.content)
                    assertEquals("false", grant["statusOnly"]?.jsonPrimitive?.content)

                    // A separate owner-local decision must still be status-only.
                    val local = l3Request.copy(id = "mac_run1_l3_local", toolCallId = "tc-l3-local")
                    val report = client.post("/v2/devices/self/approvals") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(local))
                    }
                    assertEquals(HttpStatusCode.Created, report.status)
                    val ownerSync = client.post("/v2/approvals/${local.id}/resolve") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                    }
                    assertEquals(HttpStatusCode.OK, ownerSync.status)
                    val receipt = macSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED, timeoutMs = 1_000L)
                    assertEquals(local.id, receipt.payload.jsonObject["id"]?.jsonPrimitive?.content)
                    for (sub in listOf(iosSse, androidSse, harmonySse)) {
                        sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED) // earlier L2
                        sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED) // remote L3
                        val mobileReceipt = sub.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED)
                        assertEquals(receipt.eventSeq, mobileReceipt.eventSeq)
                        assertEquals("true", mobileReceipt.payload.jsonObject["statusOnly"]?.jsonPrimitive?.content)
                    }

                    // Remote deny of L3 works without biometric -> 200 & Mac receives denied
                    val l3Deny = client.post("/v2/approvals/mac_run1_l3_deny/resolve") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(ApprovalResolveRequest(decision = "deny")))
                    }
                    assertEquals(HttpStatusCode.OK, l3Deny.status)
                    val macResL3Deny = macSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED, timeoutMs = 1_000L)
                    assertEquals("denied", macResL3Deny.payload.jsonObject["status"]?.jsonPrimitive?.content)
                    assertEquals("mac_run1_l3_deny", macResL3Deny.payload.jsonObject["id"]?.jsonPrimitive?.content)
                } finally {
                    macSse.close()
                    iosSse.close()
                    androidSse.close()
                    harmonySse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S6: SSE 响应头、心跳、dialogue.event、Last-Event-ID 续传与 stream.reset
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S6 - SSE headers, heartbeat ping, dialogue event, Last-Event-ID replay, and stream reset`() = testApplication {
        assertEquals(20_000L, CrossDeviceEventBus.DEFAULT_HEARTBEAT_INTERVAL_MS)
        val dir = tempDir("xdev-p2-s6")
        val nowMs = AtomicLong(1_765_100_000_000L)
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("云端已收到") },
            masterSecretOverride = "s6-secret",
            clockMs = { nowMs.get() },
        )
        // Use a dedicated fast-heartbeat gateway state backed by the same orchestration.db for deterministic ping testing
        val state = CloudGatewayState(
            dataDir = dir,
            clockEpochSeconds = { nowMs.get() / 1_000.0 },
            sseHeartbeatIntervalMs = 200L,
        )
        state.dialogueEventById = kernel.orchestrationStore.dialogue::findEvent
        kernel.orchestrationStore.dialogue.onEventAppended = { event ->
            val targetId = if (event.privateAudienceOnly) event.audienceOwnerId else null
            if (!event.privateAudienceOnly || targetId != null) {
                state.eventBus.publish(
                    type = CrossDeviceEventBus.EVENT_DIALOGUE_EVENT,
                    payload = buildJsonObject { put("dialogueEventId", event.id) },
                    targetDeviceId = targetId,
                    conversationId = event.conversationId,
                    eventId = "dialogue_event:${event.id}:${event.seq}",
                    occurredAtMs = nowMs.get(),
                )
            }
        }
        application {
            configureCloudGateway(state)
            configureDialogueRoutes(state, kernel)
        }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            coroutineScope {
                val sse1 = openSse(client, state, android)
                // 1. Verify SSE headers and : ping heartbeat
                assertTrue(sse1.headers[HttpHeaders.ContentType].orEmpty().startsWith("text/event-stream"))
                assertEquals("no", sse1.headers["X-Accel-Buffering"])
                assertEquals("no-cache, no-transform", sse1.headers[HttpHeaders.CacheControl])
                val ping = withTimeout(2_000L) { sse1.pings.receive() }
                assertTrue(ping.startsWith("ping "))

                // 2. Verify POST /v2/dialogue/messages emits dialogue.event over SSE
                val msgResp = client.post("/v2/dialogue/messages") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"requestId":"req-s6-1","text":"云端对话 SSE 验证","conversationId":"$PRIMARY_CONVERSATION_ID"}""")
                }
                assertTrue(msgResp.status == HttpStatusCode.Accepted || msgResp.status == HttpStatusCode.OK)
                val dlgEvt = sse1.nextEvent(CrossDeviceEventBus.EVENT_DIALOGUE_EVENT, timeoutMs = 2_000L)
                val e1 = dlgEvt.eventSeq
                assertTrue(e1 > 0L)
                sse1.close()

                // 3. While Android is disconnected, emit 1 handoff + 1 relay + 1 approval (E2, E3, E4)
                val hResp = client.post("/v2/handoff") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"targetDeviceId":"${android.deviceId}","summary":"断线期间接力"}""")
                }
                assertEquals(HttpStatusCode.Created, hResp.status)
                val rMeta = uploadRelay(client, iphone, "clipboard", "text/plain", targetDeviceId = android.deviceId, text = "断线期间剪贴板")
                val aResp = client.post("/v2/devices/self/approvals") {
                    bearerAuth(mac.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"id":"apr_s6_1","kind":"tool_approval","toolCallId":"tc-s6","toolName":"workspace_file_write","detail":"写入配置","riskLevel":"L2","highRisk":false}""")
                }
                assertEquals(HttpStatusCode.Created, aResp.status)

                // 4. Reconnect with Last-Event-ID: E1 -> ordered replay of E2, E3, E4 with zero duplicates
                val sse2 = openSse(client, state, android, lastEventId = e1)
                val replayed = mutableListOf<CrossDeviceEventEnvelope>()
                repeat(3) {
                    val evt = sse2.nextEvent(timeoutMs = 2_000L)
                    if (evt.type in setOf(
                            CrossDeviceEventBus.EVENT_HANDOFF_CREATED,
                            CrossDeviceEventBus.EVENT_RELAY_CREATED,
                            CrossDeviceEventBus.EVENT_APPROVAL_CREATED,
                        )
                    ) {
                        replayed.add(evt)
                    } else {
                        // Consume any extra dialogue event from worker response and keep reading
                        var next = evt
                        while (next.type !in setOf(
                                CrossDeviceEventBus.EVENT_HANDOFF_CREATED,
                                CrossDeviceEventBus.EVENT_RELAY_CREATED,
                                CrossDeviceEventBus.EVENT_APPROVAL_CREATED,
                            )
                        ) {
                            next = sse2.nextEvent(timeoutMs = 2_000L)
                        }
                        replayed.add(next)
                    }
                }
                assertEquals(
                    listOf(
                        CrossDeviceEventBus.EVENT_HANDOFF_CREATED,
                        CrossDeviceEventBus.EVENT_RELAY_CREATED,
                        CrossDeviceEventBus.EVENT_APPROVAL_CREATED,
                    ),
                    replayed.map { it.type },
                )
                assertEquals(3, replayed.map { it.eventSeq }.distinct().size)
                assertTrue(replayed[0].eventSeq < replayed[1].eventSeq && replayed[1].eventSeq < replayed[2].eventSeq)
                assertEquals(rMeta.id, replayed[1].payload.jsonObject["id"]?.jsonPrimitive?.content)
                sse2.close()

                // 5. Advance clock > 24h so old events are pruned, reconnect with expired cursor E1 -> stream.reset
                nowMs.addAndGet(25L * 60L * 60L * 1_000L)
                val sse3 = openSse(client, state, android, lastEventId = e1)
                val resetEvt = sse3.nextEvent(CrossDeviceEventBus.EVENT_STREAM_RESET, timeoutMs = 2_000L)
                assertEquals("cursor_expired", resetEvt.payload.jsonObject["reason"]?.jsonPrimitive?.content)
                assertTrue((resetEvt.payload.jsonObject["latestEventSeq"]?.jsonPrimitive?.longOrNull ?: 0L) >= replayed.last().eventSeq)
                sse3.close()

                // Fallback reconciliation via Phase 1 inbox succeeds
                val fallbackInbox = pollInbox(client, android, since = 0L)
                assertTrue(fallbackInbox.approvals.any { it.id == "apr_s6_1" })
            }
        } finally {
            closeKernel(kernel)
            state.eventBus.close()
            state.macMergeStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun `SSE replays matching rows beyond filtered traffic and preserves a live burst`() = testApplication {
        val dir = tempDir("xdev-sse-replay")
        val state = CloudGatewayState(dir, sseHeartbeatIntervalMs = 100L)
        application { configureCloudGateway(state) }
        try {
            val phone = pairViaHttp(client, state, "ios", "iPhone")
            val first = state.eventBus.publish("sync.hint", buildJsonObject { put("revision", 0) })
            repeat(2_005) { state.eventBus.publish("ignored.event", JsonNull) }
            val next = state.eventBus.publish("sync.hint", buildJsonObject { put("revision", 1) })
            val duplicate = state.eventBus.publish("sync.hint", JsonNull, eventId = next.envelope.eventId)
            assertEquals(next, duplicate)
            assertEquals(next.envelope.eventSeq, state.eventBus.latestEventSeq())
            coroutineScope {
                val sse = openSse(client, state, phone, after = first.envelope.eventSeq, topics = "sync")
                try {
                    assertEquals(next.envelope.eventSeq, sse.nextEvent().eventSeq)
                    val burst = (2..321).map { revision ->
                        state.eventBus.publish("sync.hint", buildJsonObject { put("revision", revision) }).envelope.eventSeq
                    }
                    assertEquals(burst, List(burst.size) { sse.nextEvent().eventSeq })
                    assertEquals(HttpStatusCode.OK, client.post("/v1/unpair") { bearerAuth(phone.token) }.status)
                    state.eventBus.publish("sync.hint", JsonNull)
                    withTimeout(2_000L) {
                        while (state.hasActiveForegroundSse(phone.deviceId)) delay(10)
                    }
                    assertNull(withTimeoutOrNull(150L) { sse.nextEvent() })
                } finally {
                    sse.close()
                }
            }
        } finally {
            state.eventBus.close()
            state.macMergeStore.close()
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S7: CompositePushSender (APNs/FCM/HMS) + 零正文红线 + 前台免扰 + 失效清理 + DELETE push-token
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S7 - CompositePushSender routes APNs FCM HMS with zero-body privacy, foreground DND, invalid token cleanup, and DELETE push-token`() = testApplication {
        val dir = tempDir("xdev-p2-s7")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })

        val apnsRequests = CopyOnWriteArrayList<HttpRequestData>()
        val fcmRequests = CopyOnWriteArrayList<HttpRequestData>()
        val hmsRequests = CopyOnWriteArrayList<HttpRequestData>()
        val failInvalidTokens = AtomicBoolean(false)

        val apnsHttp = HttpClient(
            MockEngine { req ->
                apnsRequests.add(req)
                if (failInvalidTokens.get()) {
                    respond("""{"reason":"Unregistered"}""", HttpStatusCode.Gone, headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()))
                } else {
                    respond("", HttpStatusCode.OK)
                }
            },
        )
        val fcmHttp = HttpClient(
            MockEngine { req ->
                if (req.url.toString().contains("oauth2.googleapis.com")) {
                    respond("""{"access_token":"mock-fcm-access-token","expires_in":3600}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()))
                } else {
                    fcmRequests.add(req)
                    if (failInvalidTokens.get()) {
                        respond(
                            """{"error":{"code":404,"status":"NOT_FOUND","details":[{"errorCode":"UNREGISTERED"}]}}""",
                            HttpStatusCode.NotFound,
                            headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
                        )
                    } else {
                        respond("""{"name":"projects/demo/messages/1"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()))
                    }
                }
            },
        )
        val hmsHttp = HttpClient(
            MockEngine { req ->
                hmsRequests.add(req)
                if (failInvalidTokens.get()) {
                    respond("""{"code":"80300007","msg":"All the tokens are invalid"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()))
                } else {
                    respond("""{"code":"80000000","msg":"Success"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()))
                }
            },
        )

        val rsaPem = generateRsaPem()
        val apnsSender = ApnsPushSender(
            config = ApnsConfig("KID123", "TEAM123", "app.amber.ios", generateEcPem()),
            deviceLookup = state::findDeviceById,
            onInvalidToken = { id, tok, reason -> state.clearPushToken(id, tok, reason) },
            httpClient = apnsHttp,
        )
        val fcmSender = FcmPushSender(
            config = FcmConfig("demo-proj", "bot@demo-proj.iam.gserviceaccount.com", rsaPem),
            gatewayId = state.identity.id,
            onInvalidToken = { id, tok, reason -> state.clearPushToken(id, tok, reason) },
            httpClient = fcmHttp,
        )
        val hmsSender = HmsPushSender(
            config = HmsConfig("hms-proj", "hms-key-1", "hms-sub-1", rsaPem),
            onInvalidToken = { id, tok, reason -> state.clearPushToken(id, tok, reason) },
            httpClient = hmsHttp,
        )

        // First verify partial credentials silently skip unconfigured channels on normal push and return 503 on test-push
        val partialComposite = CompositePushSender(apns = apnsSender, fcm = null, hms = null)
        assertTrue(partialComposite.send(app.amber.cloud.gateway.PushMessagePayload("d", "android", "tok", "t", "b")).isSuccess)
        assertTrue(partialComposite.send(app.amber.cloud.gateway.PushMessagePayload("d", "harmony", "tok", "t", "b")).isSuccess)

        state.pushSender = CompositePushSender(apns = apnsSender, fcm = fcmSender, hms = hmsSender)
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val android = pairViaHttp(client, state, "android", "Xiaomi 16")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            // Register tokens on all 3 mobile platforms
            assertEquals(HttpStatusCode.OK, client.post("/v1/push-token") {
                bearerAuth(iphone.token); contentType(ContentType.Application.Json)
                setBody("""{"token":"ios-tok-01","platform":"ios","provider":"apns","environment":"sandbox"}""")
            }.status)
            assertEquals(HttpStatusCode.OK, client.post("/v1/push-token") {
                bearerAuth(android.token); contentType(ContentType.Application.Json)
                setBody("""{"token":"fcm-tok-01","platform":"android","provider":"fcm"}""")
            }.status)
            assertEquals(HttpStatusCode.OK, client.post("/v1/push-token") {
                bearerAuth(harmony.token); contentType(ContentType.Application.Json)
                setBody("""{"token":"hms-tok-01","platform":"harmony","provider":"hms"}""")
            }.status)

            // Test-push on all 3 platforms succeeds with 200 delivered=true
            for (dev in listOf(iphone, android, harmony)) {
                val tp = client.post("/v1/test-push") { bearerAuth(dev.token) }
                assertEquals(HttpStatusCode.OK, tp.status, "test-push failed for ${dev.platform}: ${tp.bodyAsText()}")
                assertEquals("true", json.parseToJsonElement(tp.bodyAsText()).jsonObject["delivered"]?.jsonPrimitive?.content)
            }
            // Verify HMS test push includes testMessage=true
            val hmsTestBody = (hmsRequests.last().body as TextContent).text
            assertTrue(hmsTestBody.contains("\"testMessage\":true"))

            // Verify missing provider on test-push returns 503 push_provider_not_configured
            state.pushSender = partialComposite
            val unconfResp = client.post("/v1/test-push") { bearerAuth(android.token) }
            assertEquals(HttpStatusCode.ServiceUnavailable, unconfResp.status)
            assertTrue(unconfResp.bodyAsText().contains("push_provider_not_configured"))
            state.pushSender = CompositePushSender(apns = apnsSender, fcm = fcmSender, hms = hmsSender)

            apnsRequests.clear()
            fcmRequests.clear()
            hmsRequests.clear()

            // iPhone holds active foreground SSE; Android & Harmony are offline
            coroutineScope {
                val iosSse = openSse(client, state, iphone, deviceState = "active")
                try {
                    // Trigger sensitive handoff + high-risk L3 approval
                    val hResp = client.post("/v2/handoff") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"summary":"机密密码 sk-123456 请勿泄露","messages":[{"role":"user","text":"我的密码是 sk-123456"}]}""")
                    }
                    assertEquals(HttpStatusCode.Created, hResp.status)

                    val aResp = client.post("/v2/devices/self/approvals") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                DeviceApprovalReportRequest(
                                    id = "apr_s7_l3",
                                    kind = "tool_approval",
                                    toolCallId = "tc-s7-secret",
                                    toolName = "terminal_exec",
                                    detail = "export TOKEN=sk-123456 && rm -rf /prod",
                                    riskLevel = "L3",
                                    highRisk = true,
                                    requiresLocalApproval = true,
                                    diffPreview = "- secret=sk-123456",
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, aResp.status)

                    // Foreground iPhone must NOT receive duplicate system pushes!
                    assertEquals(0, apnsRequests.size, "Foreground SSE device must not receive system push")
                    // Offline Android & Harmony must each receive 2 pushes (handoff + L3 approval)
                    assertEquals(2, fcmRequests.size)
                    assertEquals(2, hmsRequests.size)

                    // Inspect EVERY mock push payload: zero plaintext leakage & zero quick-approve for L3
                    val allBodies = (fcmRequests + hmsRequests).map { (it.body as TextContent).text }
                    for (body in allBodies) {
                        assertFalse(body.contains("机密密码"), "Push leaked Chinese secret: $body")
                        assertFalse(body.contains("sk-123456"), "Push leaked token secret: $body")
                        assertFalse(body.contains("rm -rf"), "Push leaked command detail: $body")
                        assertFalse(body.contains("/prod"), "Push leaked path: $body")
                    }
                    // Verify FCM data-only structure & HMS push-type: 0 + foregroundShow: false
                    val fcmL3Body = json.parseToJsonElement((fcmRequests.last().body as TextContent).text).jsonObject
                    val fcmData = fcmL3Body["message"]!!.jsonObject["data"]!!.jsonObject
                    assertEquals("1", fcmData["amber_v"]?.jsonPrimitive?.content)
                    assertEquals("approval", fcmData["type"]?.jsonPrimitive?.content)
                    assertEquals("true", fcmData["high_risk"]?.jsonPrimitive?.content)
                    assertNull(fcmL3Body["message"]!!.jsonObject["notification"])
                    assertNull(fcmData["category"])
                    assertNull(fcmData["toolCallId"])

                    assertEquals("0", hmsRequests.last().headers["push-type"])
                    val hmsL3Body = json.parseToJsonElement((hmsRequests.last().body as TextContent).text).jsonObject
                    assertEquals("false", hmsL3Body["payload"]!!.jsonObject["notification"]!!.jsonObject["foregroundShow"]?.jsonPrimitive?.content)
                } finally {
                    iosSse.close()
                }
            }

            // Invalid token responses (APNs 410, FCM UNREGISTERED, HMS 80300007) automatically clear push tokens
            failInvalidTokens.set(true)
            for (dev in listOf(iphone, android, harmony)) {
                client.post("/v1/test-push") { bearerAuth(dev.token) }
                val statusDto = json.decodeFromString<StatusResponseDto>(
                    client.get("/v1/status") { bearerAuth(dev.token) }.bodyAsText(),
                )
                assertFalse(statusDto.device.pushRegistered, "Expected pushToken cleared for ${dev.platform}")
            }

            // Re-register and verify DELETE /v1/push-token actively unregisters token
            assertEquals(HttpStatusCode.OK, client.post("/v1/push-token") {
                bearerAuth(android.token); contentType(ContentType.Application.Json)
                setBody("""{"token":"fcm-tok-02","platform":"android"}""")
            }.status)
            assertTrue(json.decodeFromString<StatusResponseDto>(client.get("/v1/status") { bearerAuth(android.token) }.bodyAsText()).device.pushRegistered)
            assertEquals(HttpStatusCode.OK, client.delete("/v1/push-token") { bearerAuth(android.token) }.status)
            assertFalse(json.decodeFromString<StatusResponseDto>(client.get("/v1/status") { bearerAuth(android.token) }.bodyAsText()).device.pushRegistered)
        } finally {
            apnsHttp.close()
            fcmHttp.close()
            hmsHttp.close()
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S8: Mac 任务与定时任务并入看板，外部会话仅保留在状态接口 + mac_schedule_control 经 SSE 下发
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S8 - Mac tasks merge into board while external-sessions stay in status with mac_schedule_control via SSE`() = testApplication {
        val dir = tempDir("xdev-p2-s8")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")

            // Mac declares mac_schedule_control (reusing consent["mac_run_task"] == true)
            announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task", "mac_schedule_control"),
                consent = mapOf("mac_run_task" to true),
                bringOnline = false,
            )

            // Create 1 cloud schedule to verify unified view merges cloud + Mac
            assertEquals(
                HttpStatusCode.OK,
                client.post("/v1/amber/schedules") {
                    bearerAuth(iphone.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"name":"云端晨报","prompt":"整理每日要点","rule":"daily"}""")
                }.status,
            )

            val now = nowSec.get().toDouble()
            state.upsertSession(SessionDto(key = "codex:legacy", agent = "codex", subject = "旧会话",
                state = "running", updatedAt = now))
            state.upsertSession(SessionDto(key = "amber:approval", subject = "确认写入", state = "waiting",
                waitReason = "permission", updatedAt = now,
                pendingApproval = PendingApprovalDto("tool-1", "workspace_file_write", highRisk = false)))

            // Older Macs send the same external session through both reporting paths.
            val snapResp = client.put("/v2/devices/self/tasks-snapshot") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceTasksSnapshotRequest(
                            schedules = listOf(
                                ScheduleSummaryDto(
                                    id = "mac-sched-1",
                                    name = "Mac 本地代码备份",
                                    prompt = "备份工程",
                                    rule = "daily",
                                    enabled = true,
                                    executionHost = "mac",
                                ),
                            ),
                            runs = listOf(
                                BoardItemDto(
                                    id = "mac-run-1",
                                    kind = "run",
                                    column = "running",
                                    title = "Mac 正在编译测试",
                                    detail = "运行中",
                                    updatedAt = nowSec.get().toDouble(),
                                    executionHost = "mac",
                                ),
                                BoardItemDto(
                                    id = "session:claude:repo-amber",
                                    kind = "agentSession",
                                    column = "needsYou",
                                    title = "Claude Code 重构登录模块",
                                    detail = "turnEnd",
                                    updatedAt = now,
                                ),
                            ),
                            sampledAtMs = nowSec.get() * 1_000L,
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, snapResp.status)

            val extResp = client.post("/v2/devices/self/external-sessions") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceExternalSessionsRequest(
                            sessions = listOf(
                                SessionDto(
                                    key = "claude:repo-amber",
                                    agent = "claude",
                                    subject = "Claude Code 重构登录模块",
                                    summary = "等待你确认迁移方案",
                                    state = "waiting",
                                    waitReason = "input",
                                    monitored = true,
                                    updatedAt = nowSec.get().toDouble(),
                                ),
                            ),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, extResp.status)

            // iPhone fetches unified board and schedules
            val schedulesDto = json.decodeFromString<ScheduleListResponseDto>(
                client.get("/v1/amber/schedules") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertTrue(schedulesDto.schedules.any { it.name == "云端晨报" })
            val macSched = assertNotNull(schedulesDto.schedules.firstOrNull { it.id == "mac-sched-1" })
            assertEquals("mac", macSched.executionHost)

            val boardDto = json.decodeFromString<BoardResponseDto>(
                client.get("/v1/amber/board") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertTrue(boardDto.board.any { it.id == "mac-run-1" && it.executionHost == "mac" && it.column == "running" })
            assertTrue(boardDto.board.any { it.scheduleId == "mac-sched-1" && it.executionHost == "mac" })
            assertTrue(boardDto.board.any { it.kind == "schedule" && it.title == "云端晨报" })
            assertTrue(boardDto.board.any { it.id == "run:approval" && it.column == "needsYou" && it.approval?.toolCallId == "tool-1" })
            assertFalse(boardDto.board.any { it.kind == "agentSession" || it.id.startsWith("session:") ||
                it.id.startsWith("ext:") || it.id == "run:codex:legacy" || it.detail == "turnEnd" })
            val status = json.decodeFromString<StatusResponseDto>(
                client.get("/v1/status") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            assertTrue(status.sessions.any { it.key == "claude:repo-amber" && it.subject == "Claude Code 重构登录模块" && it.state == "waiting" })
            assertTrue(status.sessions.any { it.key == "codex:legacy" })

            // iPhone triggers POST /v1/amber/schedules/mac-sched-1/run -> Mac receives device_call.queued(mac_schedule_control) via SSE
            coroutineScope {
                val macSse = openSse(client, state, mac)
                try {
                    val runResp = client.post("/v1/amber/schedules/mac-sched-1/run") { bearerAuth(iphone.token) }
                    assertEquals(HttpStatusCode.OK, runResp.status, runResp.bodyAsText())
                    val queuedEvt = macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_000L)
                    val callItem = json.decodeFromString<DeviceCallPollItem>(queuedEvt.payload.toString())
                    assertEquals("mac_schedule_control", callItem.tool)
                    assertEquals("run", callItem.args["action"]?.jsonPrimitive?.content)
                    assertEquals("mac-sched-1", callItem.args["scheduleId"]?.jsonPrimitive?.content)
                } finally {
                    macSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S9: 局域网加速票据 (SSE lan_ticket.issued)、mock 12MiB 直传/401/410 与 1.5s 回退云端
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S9 - LAN ticket issuance via SSE, mock 12MiB LAN upload with 401 and 410 checks, and 1_5s fallback to cloud`() = testApplication {
        val dir = tempDir("xdev-p2-s9")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        // Lightweight mock LAN data-plane server verifying X-Amber-Lan-Ticket against secretHash & expiresAtMs
        val validTickets = java.util.concurrent.ConcurrentHashMap<String, Pair<String, Long>>()
        val usedTickets = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        val receivedBytes = AtomicLong(0L)
        val lanServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        lanServer.createContext("/lan/v1/transfers/") { exchange ->
            val ticketId = exchange.requestURI.path.substringAfterLast('/')
            val headerVal = exchange.requestHeaders.getFirst("X-Amber-Lan-Ticket").orEmpty()
            val parts = headerVal.split('.', limit = 2)
            val entry = validTickets[ticketId]
            val nowMs = nowSec.get() * 1_000L
            when {
                entry == null || parts.size != 2 || parts[0] != ticketId -> {
                    exchange.sendResponseHeaders(401, -1)
                }
                CloudGatewayState.sha256Hex(parts[1]) != entry.first -> {
                    exchange.sendResponseHeaders(401, -1)
                }
                nowMs >= entry.second -> {
                    exchange.sendResponseHeaders(410, -1)
                }
                !usedTickets.add(ticketId) -> {
                    exchange.sendResponseHeaders(401, -1)
                }
                else -> {
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    exchange.requestBody.use { input ->
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            total += n
                        }
                    }
                    receivedBytes.set(total)
                    val ok = """{"received":$total}""".toByteArray()
                    exchange.sendResponseHeaders(200, ok.size.toLong())
                    exchange.responseBody.use { it.write(ok) }
                }
            }
            exchange.close()
        }
        lanServer.start()
        val lanPort = lanServer.address.port

        try {
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")

            // Mac announces lanAccel + screen.snapshot
            val capResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceCapabilitiesRequest(
                            protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                            appVersion = "2.10.0",
                            platform = "macos",
                            tools = listOf("screen.snapshot"),
                            consent = mapOf("screen.snapshot" to true),
                            lanAccel = LanAccelConfig(
                                enabled = true,
                                addresses = listOf("127.0.0.1"),
                                port = lanPort,
                                spkiFingerprint = "mock-spki-sha256-base64",
                            ),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, capResp.status)

            coroutineScope {
                val macSse = openSse(client, state, mac)
                try {
                    val twelveMiB = 12L * 1024L * 1024L
                    val ticketResp = client.post("/v2/devices/${mac.deviceId}/lan-ticket") {
                        bearerAuth(iphone.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"scope":"file_upload","sizeBytes":$twelveMiB,"mimeType":"application/octet-stream","filename":"recording.bin"}""")
                    }
                    assertEquals(HttpStatusCode.OK, ticketResp.status, ticketResp.bodyAsText())
                    val issued = json.decodeFromString<LanTicketIssueResponse>(ticketResp.bodyAsText())
                    assertEquals(lanPort, issued.lanAccel.port)

                    // Mac receives lan_ticket.issued via SSE before client uploads
                    val ticketEvt = macSse.nextEvent(CrossDeviceEventBus.EVENT_LAN_TICKET_ISSUED, timeoutMs = 1_000L)
                    val evtObj = ticketEvt.payload.jsonObject
                    assertEquals(issued.ticketId, evtObj["ticketId"]?.jsonPrimitive?.content)
                    val secretHash = assertNotNull(evtObj["secretHash"]?.jsonPrimitive?.content)
                    assertEquals(CloudGatewayState.sha256Hex(issued.secret), secretHash)
                    val expiresAtMs = assertNotNull(evtObj["expiresAtMs"]?.jsonPrimitive?.longOrNull)
                    validTickets[issued.ticketId] = secretHash to expiresAtMs

                    // 1. Valid 12 MiB streaming upload succeeds with 200
                    val uploadStatus = withContext(Dispatchers.IO) {
                        val conn = URI("http://127.0.0.1:$lanPort/lan/v1/transfers/${issued.ticketId}").toURL().openConnection() as HttpURLConnection
                        conn.requestMethod = "PUT"
                        conn.doOutput = true
                        conn.setRequestProperty("X-Amber-Lan-Ticket", "${issued.ticketId}.${issued.secret}")
                        conn.setFixedLengthStreamingMode(twelveMiB)
                        conn.outputStream.use { out ->
                            val chunk = ByteArray(64 * 1024) { 0x5A }
                            var remaining = twelveMiB
                            while (remaining > 0) {
                                val toWrite = minOf(remaining, chunk.size.toLong()).toInt()
                                out.write(chunk, 0, toWrite)
                                remaining -= toWrite
                            }
                        }
                        conn.responseCode.also { conn.disconnect() }
                    }
                    assertEquals(200, uploadStatus)
                    assertEquals(twelveMiB, receivedBytes.get())
                    val reusedCode = withContext(Dispatchers.IO) {
                        val conn = URI("http://127.0.0.1:$lanPort/lan/v1/transfers/${issued.ticketId}").toURL().openConnection() as HttpURLConnection
                        conn.requestMethod = "PUT"
                        conn.setRequestProperty("X-Amber-Lan-Ticket", "${issued.ticketId}.${issued.secret}")
                        conn.responseCode.also { conn.disconnect() }
                    }
                    assertEquals(401, reusedCode)

                    // 2. Wrong secret -> 401
                    val badSecretCode = withContext(Dispatchers.IO) {
                        val conn = URI("http://127.0.0.1:$lanPort/lan/v1/transfers/${issued.ticketId}").toURL().openConnection() as HttpURLConnection
                        conn.requestMethod = "PUT"
                        conn.doOutput = true
                        conn.setRequestProperty("X-Amber-Lan-Ticket", "${issued.ticketId}.wrong-secret")
                        conn.outputStream.use { it.write(byteArrayOf(1, 2, 3)) }
                        conn.responseCode.also { conn.disconnect() }
                    }
                    assertEquals(401, badSecretCode)

                    // 3. Expired ticket (> 60s) -> 410
                    nowSec.addAndGet(61)
                    val expiredCode = withContext(Dispatchers.IO) {
                        val conn = URI("http://127.0.0.1:$lanPort/lan/v1/transfers/${issued.ticketId}").toURL().openConnection() as HttpURLConnection
                        conn.requestMethod = "PUT"
                        conn.doOutput = true
                        conn.setRequestProperty("X-Amber-Lan-Ticket", "${issued.ticketId}.${issued.secret}")
                        conn.outputStream.use { it.write(byteArrayOf(1, 2, 3)) }
                        conn.responseCode.also { conn.disconnect() }
                    }
                    assertEquals(410, expiredCode)

                    // 4. Unreachable LAN address -> fails within 1.5s and seamlessly falls back to cloud /v2/relay/items
                    val closedPort = ServerSocket(0).use { it.localPort }
                    assertEquals(
                        HttpStatusCode.OK,
                        client.put("/v2/devices/self/capabilities") {
                            bearerAuth(mac.token)
                            contentType(ContentType.Application.Json)
                            setBody(
                                json.encodeToString(
                                    DeviceCapabilitiesRequest(
                                        protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                                        appVersion = "2.10.0",
                                        platform = "macos",
                                        tools = listOf("screen.snapshot"),
                                        consent = mapOf("screen.snapshot" to true),
                                        lanAccel = LanAccelConfig(
                                            enabled = true,
                                            addresses = listOf("127.0.0.1"),
                                            port = closedPort,
                                            spkiFingerprint = "mock-spki-sha256-base64",
                                        ),
                                    ),
                                ),
                            )
                        }.status,
                    )
                    val ticket2 = json.decodeFromString<LanTicketIssueResponse>(
                        client.post("/v2/devices/${mac.deviceId}/lan-ticket") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"scope":"file_upload","sizeBytes":1048576,"mimeType":"image/jpeg","filename":"photo.jpg"}""")
                        }.bodyAsText(),
                    )
                    val oneMiBImage = ByteArray(1_048_576) { (it and 0xFF).toByte() }
                    val tStart = System.currentTimeMillis()
                    val lanSucceeded = withContext(Dispatchers.IO) {
                        runCatching {
                            val conn = URI("http://127.0.0.1:${ticket2.lanAccel.port}/lan/v1/transfers/${ticket2.ticketId}").toURL().openConnection() as HttpURLConnection
                            conn.connectTimeout = 1_500
                            conn.readTimeout = 1_500
                            conn.requestMethod = "PUT"
                            conn.doOutput = true
                            conn.outputStream.use { it.write(oneMiBImage) }
                            conn.responseCode == 200
                        }.getOrDefault(false)
                    }
                    val elapsedMs = System.currentTimeMillis() - tStart
                    assertFalse(lanSucceeded)
                    assertTrue(elapsedMs < 1_500L, "LAN probe must fail within 1.5s (took ${elapsedMs}ms)")

                    // Automatic fallback to cloud /v2/relay/items succeeds
                    val fallbackRelay = uploadRelay(client, iphone, "image", "image/jpeg", targetDeviceId = mac.deviceId, filename = "photo.jpg", bytes = oneMiBImage)
                    val dlFallback = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${fallbackRelay.id}") { bearerAuth(mac.token) }.bodyAsText(),
                    )
                    assertEquals(sha256Hex(oneMiBImage), sha256Hex(Base64.getDecoder().decode(assertNotNull(dlFallback.dataBase64))))
                } finally {
                    macSse.close()
                }
            }
        } finally {
            lanServer.stop(0)
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S10: 新旧兼容与降级（一期客户端调二期云端 + 二期客户端遇 SSE 404 降级轮询）
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S10 - Phase 1 client works with Phase 2 cloud and Phase 2 client degrades gracefully on SSE 404`() = testApplication {
        val dir = tempDir("xdev-p2-s10")
        val nowSec = AtomicLong(1_765_100_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application {
            configureCloudGateway(state)
            // Simulated Phase 1 legacy route prefix where SSE returns 404 while inbox remains 200
            routing {
                get("/legacy-p1/v2/events/stream") {
                    call.respondText("""{"error":"not_found"}""", ContentType.Application.Json, HttpStatusCode.NotFound)
                }
            }
        }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone P1")
            val mac = pairViaHttp(client, state, "macos", "Mac P2")

            // 1. Phase 1 client posts handoff WITHOUT Phase 2 kind/targetConversationId and polls inbox
            val p1Create = client.post("/v2/handoff") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody("""{"sourceConversationId":"p1-conv","summary":"一期客户端接力","messages":[{"role":"user","text":"hello"}]}""")
            }
            assertEquals(HttpStatusCode.Created, p1Create.status)
            val created = json.decodeFromString<HandoffItem>(p1Create.bodyAsText())
            assertEquals("continue", created.kind)
            assertNull(created.targetConversationId)

            val macInbox = pollInbox(client, mac, since = 0L)
            assertEquals(listOf(created.id), macInbox.handoffs.map { it.id })

            // 2. Phase 2 client encounters 404 on SSE -> silently falls back to Phase 1 GET /v2/cross-device/inbox
            val sseProbe = client.get("/legacy-p1/v2/events/stream") { bearerAuth(mac.token) }
            assertEquals(HttpStatusCode.NotFound, sseProbe.status)
            val degradedInbox = pollInbox(client, mac, since = 0L)
            assertEquals(listOf(created.id), degradedInbox.handoffs.map { it.id })
        } finally {
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 §7.2 S11 (D7): 云端 Worker 授权调用 device_call + SSE orchestration.step_updated 单卡片进度
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 S11 - Cloud Worker cross-device orchestration calls iOS then Mac via device_call and streams orchestration step_updated`() = testApplication {
        val dir = tempDir("xdev-p2-s11")
        val nowMs = AtomicLong(1_765_100_000_000L)
        val stepCounter = AtomicInteger(0)
        var iphoneIdHolder = ""
        var macIdHolder = ""
        var photoRelayIdHolder = ""

        val model = CloudModelClient { messages, tools ->
            val names = tools.map { it.name }.toSet()
            if ("task_finish" !in names) {
                return@CloudModelClient UIMessage.assistant("ok")
            }
            // Verify Cloud Worker sees device_list and device_call (unlocked by D7) while NOT seeing personal mail device_tool_invoke
            assertTrue("device_call" in names, "Worker must be authorized to call device_call")
            assertTrue("device_list" in names, "Worker must be authorized to call device_list")
            assertFalse("device_tool_invoke" in names, "Worker must NOT get owner-only personal mail device_tool_invoke")
            when (stepCounter.getAndIncrement()) {
                0 -> UIMessage.assistant("").copy(
                    parts = listOf(
                        UIMessagePart.Tool(
                            toolCallId = "tc-orch-1",
                            toolName = "device_call",
                            input = """{"deviceId":"$iphoneIdHolder","tool":"device_media_latest","arguments":{"kind":"image"},"stepId":"s1","stepTitle":"手机拍照","taskTitle":"拍合同并由 Mac 整理重点清单"}""",
                        ),
                    ),
                )
                1 -> UIMessage.assistant("").copy(
                    parts = listOf(
                        UIMessagePart.Tool(
                            toolCallId = "tc-orch-2",
                            toolName = "device_call",
                            input = """{"deviceId":"$macIdHolder","tool":"mac_run_task","arguments":{"task":"整理合同重点清单","inputRelayIds":["$photoRelayIdHolder"]},"stepId":"s2","stepTitle":"Mac 整理重点清单"}""",
                        ),
                    ),
                )
                else -> {
                    val macTool = messages.flatMap { it.parts }.filterIsInstance<UIMessagePart.Tool>()
                        .last { it.toolCallId == "tc-orch-2" }
                    val output = json.parseToJsonElement((macTool.output.single() as UIMessagePart.Text).text).jsonObject
                    val result = output.getValue("result").jsonObject
                    assertEquals("Mac 已整理出重点清单", result.getValue("summary").jsonPrimitive.content)
                    assertEquals("checklist.md", result.getValue("attachments").jsonArray.single().jsonObject.getValue("name").jsonPrimitive.content)
                    UIMessage.assistant("").copy(
                        parts = listOf(
                            UIMessagePart.Tool(
                                toolCallId = "tc-orch-finish",
                                toolName = "task_finish",
                                input = """{"outcome":"completed","summary":"已完成合同拍照并由 Mac 整理出重点清单"}""",
                            ),
                        ),
                    )
                }
            }
        }

        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = model,
            masterSecretOverride = "s11-secret",
            clockMs = { nowMs.get() },
        )
        // Drive the Worker explicitly in-test so we can deterministically check security boundaries first.
        kernel.orchestrationKernel.autoExecuteWorkersInBackground = false
        val state = kernel.gatewayState
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            iphoneIdHolder = iphone.deviceId
            macIdHolder = mac.deviceId

            announceCapabilities(client, iphone, listOf("device_media_latest"), mapOf("mediaBridge" to true), bringOnline = false)
            announceCapabilities(client, mac, listOf("mac_run_task"), mapOf("mac_run_task" to true), bringOnline = false)

            coroutineScope {
                val iosSse = openSse(client, state, iphone)
                val macSse = openSse(client, state, mac)
                val capturedOrchCards = CopyOnWriteArrayList<CrossDeviceOrchestrationCard>()

                try {
                    // Record owner source message & dispatch Worker work item
                    val ownerSource = app.amber.cloud.orchestration.SourceMessageProvenance(
                        sessionId = PRIMARY_CONVERSATION_ID.toString(),
                        messageId = "native:msg-s11",
                        senderId = iphone.deviceId,
                        channelId = "app",
                        senderRole = app.amber.cloud.channel.SenderRole.OWNER,
                        origin = app.amber.cloud.orchestration.MessageProvenanceOrigin.OWNER_HUMAN,
                        rawTextHash = CloudGatewayState.sha256Hex("拍合同并由 Mac 整理重点清单"),
                        createdAtEpochMs = nowMs.get(),
                    )
                    kernel.orchestrationStore.recordSourceMessage(ownerSource, "拍合同并由 Mac 整理重点清单")
                    val coordinator = CloudPrincipal.CloudCoordinator(
                        activeSessionId = PRIMARY_CONVERSATION_ID.toString(),
                        activeTurnId = "turn-s11",
                    )
                    val dispatch = kernel.orchestrationKernel.submitWorkBatch(
                        principal = coordinator,
                        requestId = "req-s11-orch",
                        contextMessageIds = listOf(ownerSource.messageId),
                        items = listOf(
                            app.amber.cloud.orchestration.WorkItemSubmissionSpec(
                                taskKey = "photo-to-mac-summary",
                                title = "拍合同并由 Mac 整理重点清单",
                                brief = "先从手机获取最新合同照片，再交给 Mac 整理重点清单",
                                targetNode = app.amber.cloud.orchestration.ExecutionTargetNode.CloudSubagent(rolePrompt = "cross-device-worker"),
                                conversationId = PRIMARY_CONVERSATION_ID.toString(),
                            ),
                        ),
                        nowEpochMs = nowMs.get(),
                    )
                    val workItem = dispatch.items.single()
                    val workerPrincipal = kernel.orchestrationKernel.workerPrincipalFor(workItem)

                    // Security boundary: Worker CANNOT call personal mail via device_call
                    val mailBlocked = kernel.orchestrationKernel.executeWorkerTool(
                        principal = workerPrincipal,
                        toolName = "device_call",
                        args = buildJsonObject {
                            put("deviceId", mac.deviceId)
                            put("tool", "local_mail_search")
                        },
                    ).jsonObject
                    assertEquals("device_tool_forbidden", mailBlocked["error"]?.jsonPrimitive?.content)

                    // Launch Worker execution & respond to both device calls over SSE
                    val workerJob = async {
                        val report = kernel.workerTurnRunner.run(workItem, workerPrincipal)
                        kernel.orchestrationKernel.reportWorkerSettlement(workerPrincipal, report, nowMs.get())
                    }

                    // Drain iOS SSE: respond to Step 1 (device_media_latest) while collecting orchestration.step_updated cards
                    val iosResponder = launch {
                        while (true) {
                            val evt = iosSse.nextEvent(timeoutMs = 5_000L)
                            when (evt.type) {
                                CrossDeviceEventBus.EVENT_ORCHESTRATION_STEP_UPDATED -> {
                                    val card = json.decodeFromString<CrossDeviceOrchestrationCard>(evt.payload.toString())
                                    capturedOrchCards.add(card)
                                    if (card.status == "done") break
                                }
                                CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED -> {
                                    val callItem = json.decodeFromString<DeviceCallPollItem>(evt.payload.toString())
                                    if (callItem.tool == "device_media_latest") {
                                        val photoRelay = uploadRelay(
                                            client = client,
                                            sender = iphone,
                                            kind = "image",
                                            mimeType = "image/jpeg",
                                            targetDeviceId = mac.deviceId,
                                            filename = "contract-photo.jpg",
                                            bytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x01, 0x02),
                                        )
                                        photoRelayIdHolder = photoRelay.id
                                        client.post("/v2/devices/self/calls/${callItem.callId}/result") {
                                            bearerAuth(iphone.token)
                                            contentType(ContentType.Application.Json)
                                            setBody("""{"status":"ok","result":{"summary":"已获取最新合同照片","relayId":"${photoRelay.id}","mimeType":"image/jpeg","name":"contract-photo.jpg"}}""")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Mac handles Step 2 (mac_run_task) over SSE
                    val macResponder = launch {
                        val evt = macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 5_000L)
                        val callItem = json.decodeFromString<DeviceCallPollItem>(evt.payload.toString())
                        assertEquals("mac_run_task", callItem.tool)
                        val accepted = client.post("/v2/devices/self/calls/${callItem.callId}/result") {
                            bearerAuth(mac.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"status":"accepted","result":{"accepted":true,"workItemId":"mac-work-s11"}}""")
                        }
                        assertEquals(HttpStatusCode.OK, accepted.status, accepted.bodyAsText())
                        assertFalse(workerJob.isCompleted)
                        assertTrue(pollInbox(client, iphone).callReceipts.none { it.callId == callItem.callId })
                        assertEquals(WorkItemState.WORKING, kernel.orchestrationStore.getWorkItem(workItem.workItemId)?.state)
                        val health = kernel.orchestrationKernel.runDeterministicHealthTick(nowMs.get() + 20 * 60_000L)
                        assertTrue(health.none { it.workItemId == workItem.workItemId })
                        val summaryRelay = uploadRelay(
                            client = client,
                            sender = mac,
                            kind = "file",
                            mimeType = "text/markdown",
                            targetDeviceId = iphone.deviceId,
                            filename = "checklist.md",
                            bytes = "# 重点清单\n- 条款A".toByteArray(),
                        )
                        client.post("/v2/devices/self/calls/${callItem.callId}/result") {
                            bearerAuth(mac.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"status":"ok","result":{"summary":"Mac 已整理出重点清单","workItemId":"mac-work-s11","attachments":[{"relayId":"${summaryRelay.id}","mimeType":"text/markdown","name":"checklist.md"}]}}""")
                        }
                    }

                    val settled = withTimeout(5_000L) { workerJob.await() }
                    assertEquals(WorkItemState.COMPLETED, settled.state)
                    withTimeout(3_000L) { iosResponder.join() }
                    withTimeout(3_000L) { macResponder.join() }

                    // Assert single-card orchestration progression: s1 running -> s1 done -> s2 running -> s2 done -> card done
                    assertTrue(capturedOrchCards.size >= 5, "Expected >=5 orchestration.step_updated events, got ${capturedOrchCards.size}")
                    assertTrue(capturedOrchCards.all { it.kind == "orchestration" })
                    assertEquals(1, capturedOrchCards.map { it.cardId }.distinct().size)

                    val step1Running = capturedOrchCards.first()
                    assertEquals("running", step1Running.status)
                    assertEquals("running", step1Running.payload.steps[0].status)

                    val finalCard = capturedOrchCards.last()
                    assertEquals("done", finalCard.status)
                    assertEquals(2, finalCard.payload.steps.size)
                    assertEquals(listOf("done", "done"), finalCard.payload.steps.map { it.status })
                    assertEquals("手机拍照", finalCard.payload.steps[0].title)
                    assertEquals("Mac 整理重点清单", finalCard.payload.steps[1].title)
                    assertNotNull(finalCard.payload.steps[0].relayId)
                    assertNotNull(finalCard.payload.steps[1].relayId)
                    assertEquals("已完成合同拍照并由 Mac 整理出重点清单", finalCard.payload.finalResult?.summary)
                    assertTrue((finalCard.payload.finalResult?.attachments?.size ?: 0) >= 2)
                } finally {
                    iosSse.close()
                    macSse.close()
                }
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 Addendum D-lite: PUT/GET capabilities + device_list 透传 toolSpecs（单设备 ≤16 KiB）
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 addendum D-lite - capabilities stores toolSpecs verbatim up to 16KiB and exposes them in capabilities and device_list`() = testApplication {
        val dir = tempDir("xdev-p2-dlite")
        val nowMs = AtomicLong(1_765_200_000_000L)
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") },
            masterSecretOverride = "dlite-secret",
            clockMs = { nowMs.get() },
        )
        val state = kernel.gatewayState
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")

            // 1. Omitting toolSpecs preserves legacy behavior (toolSpecs is null)
            val legacySnap = announceCapabilities(
                client = client,
                device = mac,
                tools = listOf("mac_run_task"),
                consent = mapOf("mac_run_task" to true),
            )
            assertNull(legacySnap.toolSpecs)

            // 2. Uploading toolSpecs stores verbatim without interpreting schema contents
            val rawSpecs = """[
              {
                "name": "mac_run_task",
                "description": "在 Mac 上执行本地任务并返回结果",
                "parameters": {
                  "type": "object",
                  "properties": { "task": { "type": "string" } },
                  "required": ["task"],
                  "x-custom-hint": "keep-verbatim"
                }
              }
            ]"""
            val expectedSpecs = json.parseToJsonElement(rawSpecs).jsonArray
            val putOk = client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol": "device-tool/1",
                        "appVersion": "2.10.0",
                        "platform": "macos",
                        "tools": ["mac_run_task"],
                        "consent": { "mac_run_task": true },
                        "toolSpecs": $rawSpecs
                    }""",
                )
            }
            assertEquals(HttpStatusCode.OK, putOk.status, putOk.bodyAsText())
            val putSnap = json.decodeFromString<DeviceCapabilitiesSnapshot>(putOk.bodyAsText())
            assertEquals(expectedSpecs, putSnap.toolSpecs)

            // 3. GET /v2/devices/capabilities returns toolSpecs verbatim
            val listedCaps = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(
                client.get("/v2/devices/capabilities") { bearerAuth(iphone.token) }.bodyAsText(),
            )
            val listedMac = listedCaps.single { it.deviceId == mac.deviceId }
            assertEquals(expectedSpecs, listedMac.toolSpecs)

            // 4. device_list tool returns toolSpecs verbatim alongside capabilities
            val deviceListResult = withContext(
                app.amber.cloud.orchestration.RouterTurnAuthContext(
                    ownerAuthorized = true,
                    conversationId = PRIMARY_CONVERSATION_ID.toString(),
                ),
            ) {
                kernel.deviceToolExecutor.executeDeviceList().jsonArray
            }
            val macEntry = deviceListResult.first { it.jsonObject["deviceId"]?.jsonPrimitive?.content == mac.deviceId }.jsonObject
            assertEquals(expectedSpecs, macEntry["toolSpecs"]?.jsonArray)

            // 5. toolSpecs > 16 KiB is rejected with 400 tool_specs_too_large
            val oversizedPad = "x".repeat(16_500)
            val putTooLarge = client.put("/v2/devices/self/capabilities") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol": "device-tool/1",
                        "appVersion": "2.10.0",
                        "platform": "macos",
                        "tools": ["mac_run_task"],
                        "consent": { "mac_run_task": true },
                        "toolSpecs": [{"name":"mac_run_task","description":"$oversizedPad","parameters":{}}]
                    }""",
                )
            }
            assertEquals(HttpStatusCode.BadRequest, putTooLarge.status)
            assertTrue(putTooLarge.bodyAsText().contains("tool_specs_too_large"))
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    // -------------------------------------------------------------------------
    // Phase 2 Addendum F-lite: screen.record 授权/撤回取消 + 8 MiB MP4 私密 relay
    // -------------------------------------------------------------------------
    @Test
    fun `phase2 addendum F-lite - screen record enforces consent, cancels in-flight calls on revocation, and relays private MP4 up to 8MiB`() = testApplication {
        val dir = tempDir("xdev-p2-flite")
        val nowSec = AtomicLong(1_765_200_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        application { configureCloudGateway(state) }

        try {
            val iphone = pairViaHttp(client, state, "ios", "iPhone 18 Pro")
            val mac = pairViaHttp(client, state, "macos", "Studio Mac")
            val harmony = pairViaHttp(client, state, "harmony", "Huawei Pura")

            // 1. Unconsented screen.record is denied (missing consent, explicit false, and conflicting alias)
            announceCapabilities(client, mac, listOf("screen.record"), emptyMap(), bringOnline = false)
            coroutineScope {
                val macSse = openSse(client, state, mac)
                val iosSse = openSse(client, state, iphone)
                try {
                    suspend fun approveRecording(callId: String, trusted: Boolean = true): HttpStatusCode =
                        client.post("/v2/approvals/${DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX}$callId/resolve") {
                            bearerAuth(iphone.token)
                            if (trusted) {
                                header("X-Amber-Trusted-Foreground", "true")
                                header("X-Amber-Biometric-Verified", "true")
                            }
                            contentType(ContentType.Application.Json)
                            setBody("""{"decision":"approve"}""")
                        }.status

                    val deniedMissing = json.decodeFromString<ClientDeviceCallResponse>(
                        client.post("/v2/devices/${mac.deviceId}/calls") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"tool":"screen.record","arguments":{"seconds":5},"waitSeconds":0}""")
                        }.bodyAsText(),
                    )
                    assertEquals("failed", deniedMissing.status)
                    assertEquals("device_denied", deniedMissing.error?.code)

                    announceCapabilities(
                        client,
                        mac,
                        listOf("screen.record"),
                        mapOf("screen.record" to true, "screenRecord" to false),
                        bringOnline = false,
                    )
                    val deniedConflict = json.decodeFromString<ClientDeviceCallResponse>(
                        client.post("/v2/devices/${mac.deviceId}/calls") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"tool":"screen.record","arguments":{"seconds":5},"waitSeconds":0}""")
                        }.bodyAsText(),
                    )
                    assertEquals("device_denied", deniedConflict.error?.code)

                    // 2. Authorized screen.record delivers via SSE and returns private MP4 relay (<= 8 MiB); > 8 MiB rejected 413
                    announceCapabilities(client, mac, listOf("screen.record"), mapOf("screen.record" to true), bringOnline = false)
                    val callStart = json.decodeFromString<ClientDeviceCallResponse>(
                        client.post("/v2/devices/${mac.deviceId}/calls") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"tool":"screen.record","arguments":{"seconds":6},"waitSeconds":0,"conversationId":"conv-flite"}""")
                        }.bodyAsText(),
                    )
                    assertEquals("pending", callStart.status)
                    assertEquals(HttpStatusCode.Forbidden, approveRecording(callStart.callId, trusted = false))
                    assertNull(withTimeoutOrNull(120L) { macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED) })
                    assertEquals(HttpStatusCode.OK, approveRecording(callStart.callId))
                    val queued = json.decodeFromString<DeviceCallPollItem>(
                        macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_500L).payload.toString(),
                    )
                    assertEquals("screen.record", queued.tool)
                    assertEquals(iphone.deviceId, queued.args["targetDeviceId"]?.jsonPrimitive?.content)

                    // Oversized (> 8 MiB) MP4 upload rejected with 413
                    val over8MiB = ByteArray(8 * 1024 * 1024 + 64) { 0x11 }
                    val overResp = client.post("/v2/relay/items") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                RelayItemCreateRequest(
                                    kind = "video",
                                    targetDeviceId = iphone.deviceId,
                                    mimeType = "video/mp4",
                                    filename = "too-large.mp4",
                                    dataBase64 = Base64.getEncoder().encodeToString(over8MiB),
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.PayloadTooLarge, overResp.status)

                    // Broadcast (non-private) MP4 relay is rejected as a screen.record result
                    val broadcastMp4 = uploadRelay(
                        client = client,
                        sender = mac,
                        kind = "video",
                        mimeType = "video/mp4",
                        targetDeviceId = null,
                        filename = "broadcast.mp4",
                        bytes = byteArrayOf(0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70),
                    )
                    val badPrivateSubmit = client.post("/v2/devices/self/calls/${queued.callId}/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"relayId":"${broadcastMp4.id}","durationMs":6000,"sizeBytes":8}}""")
                    }
                    assertEquals(HttpStatusCode.BadRequest, badPrivateSubmit.status)

                    // Private MP4 + poster targeted to iPhone succeeds
                    val mp4Bytes = byteArrayOf(0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70) + ByteArray(64_000) { (it * 7 and 0xFF).toByte() }
                    val videoRelay = uploadRelay(
                        client = client,
                        sender = mac,
                        kind = "video",
                        mimeType = "video/mp4",
                        targetDeviceId = iphone.deviceId,
                        filename = "mac-screen.mp4",
                        bytes = mp4Bytes,
                    )
                    val posterRelay = uploadRelay(
                        client = client,
                        sender = mac,
                        kind = "image",
                        mimeType = "image/jpeg",
                        targetDeviceId = iphone.deviceId,
                        filename = "poster.jpg",
                        bytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xD9.toByte()),
                    )
                    val okSubmit = client.post("/v2/devices/self/calls/${queued.callId}/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"relayId":"${videoRelay.id}","posterRef":"${posterRelay.id}","durationMs":6000,"sizeBytes":${mp4Bytes.size}}}""")
                    }
                    assertEquals(HttpStatusCode.OK, okSubmit.status)

                    val completedEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED, timeoutMs = 1_500L)
                    val completedResp = json.decodeFromString<ClientDeviceCallResponse>(completedEvt.payload.toString())
                    assertEquals("completed", completedResp.status)
                    assertEquals(videoRelay.id, completedResp.result?.jsonObject?.get("relayId")?.jsonPrimitive?.content)

                    // iPhone downloads exact MP4; Harmony gets 404
                    val dlVideo = json.decodeFromString<RelayItemFull>(
                        client.get("/v2/relay/items/${videoRelay.id}") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertEquals("video/mp4", dlVideo.mimeType)
                    assertEquals(sha256Hex(mp4Bytes), sha256Hex(Base64.getDecoder().decode(assertNotNull(dlVideo.dataBase64))))
                    assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/${videoRelay.id}") { bearerAuth(harmony.token) }.status)

                    // 3. Revoking screen.record consent cancels in-flight call and rejects late result with 409 call_cancelled
                    val inflight = json.decodeFromString<ClientDeviceCallResponse>(
                        client.post("/v2/devices/${mac.deviceId}/calls") {
                            bearerAuth(iphone.token)
                            contentType(ContentType.Application.Json)
                            setBody("""{"tool":"screen.record","arguments":{"seconds":10},"waitSeconds":0}""")
                        }.bodyAsText(),
                    )
                    assertEquals("pending", inflight.status)
                    assertNull(withTimeoutOrNull(120L) { macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED) })
                    assertEquals(HttpStatusCode.OK, approveRecording(inflight.callId))
                    macSse.nextEvent(CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED, timeoutMs = 1_500L)

                    announceCapabilities(client, mac, listOf("screen.record"), mapOf("screen.record" to false), bringOnline = false)
                    val cancelledStatus = json.decodeFromString<ClientDeviceCallResponse>(
                        client.get("/v2/devices/calls/${inflight.callId}") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertEquals("failed", cancelledStatus.status)
                    assertEquals("call_cancelled", cancelledStatus.error?.code)

                    val lateResult = client.post("/v2/devices/self/calls/${inflight.callId}/result") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"relayId":"${videoRelay.id}"}}""")
                    }
                    assertEquals(HttpStatusCode.Conflict, lateResult.status)
                } finally {
                    macSse.close()
                    iosSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `android high-risk approval reaches iPhone over SSE pending and inbox and resolves back to android alongside mac return_result`() = testApplication {
        val dir = tempDir("amber-android-approval-e2e")
        val state = CloudGatewayState(dir)
        application { configureCloudGateway(state) }
        try {

            val android = pairViaHttp(client, state, "android", "OPPO Find X8 Ultra")
            val iphone = pairViaHttp(client, state, "ios", "iPhone")
            val mac = pairViaHttp(client, state, "macos", "Arquiel的Mac mini")

            coroutineScope {
                val androidSse = openSse(client, state, android)
                val iosSse = openSse(client, state, iphone)
                try {
                    // 1. Android reports a high-risk L3 approval via /v2/devices/self/approvals
                    val reportResp = client.post("/v2/devices/self/approvals") {
                        bearerAuth(android.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                DeviceApprovalReportRequest(
                                    id = "android_l3_oppo_1",
                                    kind = "tool_approval",
                                    conversationId = "android-local-conv-99",
                                    toolCallId = "call_oppo_1",
                                    toolName = "android_virtual_screen_run",
                                    detail = "确认在 OPPO Find X8 执行高风险操作",
                                    riskLevel = "L3",
                                    highRisk = true,
                                    requiresLocalApproval = false,
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, reportResp.status)

                    // iPhone receives approval.created on SSE with Android metadata
                    val createdEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_CREATED, timeoutMs = 1_500L)
                    assertEquals("android_l3_oppo_1", createdEvt.payload.jsonObject["id"]?.jsonPrimitive?.content)
                    assertEquals("android", createdEvt.payload.jsonObject["sourcePlatform"]?.jsonPrimitive?.content)
                    assertEquals(android.deviceId, createdEvt.payload.jsonObject["sourceDeviceId"]?.jsonPrimitive?.content)

                    // iPhone sees the Android approval in /v2/approvals/pending and /v2/cross-device/inbox
                    val pendingResp = client.get("/v2/approvals/pending") { bearerAuth(iphone.token) }
                    assertEquals(HttpStatusCode.OK, pendingResp.status)
                    assertTrue(pendingResp.bodyAsText().contains("android_l3_oppo_1"))

                    val inboxResp = json.decodeFromString<CrossDeviceInboxResponse>(
                        client.get("/v2/cross-device/inbox?since=0") { bearerAuth(iphone.token) }.bodyAsText(),
                    )
                    assertTrue(inboxResp.approvals.any { it.id == "android_l3_oppo_1" && it.sourcePlatform == "android" })

                    // iPhone approves with trusted foreground + biometric proof -> Android receives executable approval.resolved
                    val resolveResp = client.post("/v2/approvals/android_l3_oppo_1/resolve") {
                        bearerAuth(iphone.token)
                        header("X-Amber-Surface", "app")
                        header("X-Amber-Trusted-Foreground", "true")
                        header("X-Amber-Biometric-Verified", "true")
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                ApprovalResolveRequest(
                                    decision = "approve",
                                    actorDeviceId = iphone.deviceId,
                                    actorPlatform = "ios",
                                    trustedForeground = true,
                                    biometricVerified = true,
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.OK, resolveResp.status)
                    val resolved = json.decodeFromString<ApprovalResolveResponse>(resolveResp.bodyAsText())
                    assertEquals("approved", resolved.status)

                    val androidResolvedEvt = androidSse.nextEvent(CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED, timeoutMs = 1_500L)
                    assertEquals("android_l3_oppo_1", androidResolvedEvt.payload.jsonObject["id"]?.jsonPrimitive?.content)
                    assertEquals("approved", androidResolvedEvt.payload.jsonObject["status"]?.jsonPrimitive?.content)
                    assertEquals("false", androidResolvedEvt.payload.jsonObject["statusOnly"]?.jsonPrimitive?.content)

                    // 2. Mac mini posts return_result handoff targeting iPhone -> iPhone receives full HandoffItem on SSE
                    val handoffResp = client.post("/v2/handoff") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(
                            json.encodeToString(
                                HandoffCreateRequest(
                                    kind = "return_result",
                                    roundtripId = "rt_mac_to_ios_1",
                                    autoReturn = false,
                                    host = "local",
                                    targetDeviceId = iphone.deviceId,
                                    targetConversationId = "7d243d6f-a404-4427-9dc2-e969f3f069ed",
                                    sourceDeviceName = "Arquiel的Mac mini",
                                    sourceConversationId = "f4a5b69e-d5c0-419f-b4b2-90b0f23da2bf",
                                    title = "来自 Arquiel的Mac mini 的回复",
                                    summary = "《燕云十六声》二周年版本 12 月 25 日上线",
                                    messages = listOf(
                                        HandoffRecentMessage(role = "assistant", text = "《燕云十六声》二周年版本 12 月 25 日上线"),
                                    ),
                                ),
                            ),
                        )
                    }
                    assertEquals(HttpStatusCode.Created, handoffResp.status)
                    val handoffEvt = iosSse.nextEvent(CrossDeviceEventBus.EVENT_HANDOFF_CREATED, timeoutMs = 1_500L)
                    val decodedHandoff = json.decodeFromString<HandoffItem>(handoffEvt.payload.toString())
                    assertEquals("return_result", decodedHandoff.kind)
                    assertEquals("7d243d6f-a404-4427-9dc2-e969f3f069ed", decodedHandoff.targetConversationId)
                    assertEquals("rt_mac_to_ios_1", decodedHandoff.roundtripId)
                    assertTrue(decodedHandoff.expiresAtMs > 0L)
                } finally {
                    androidSse.close()
                    iosSse.close()
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }
}

package app.amber.cloud

import app.amber.cloud.gateway.ApnsConfig
import app.amber.cloud.gateway.ApnsPushSender
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.CrossDeviceEventBus
import app.amber.cloud.gateway.DeviceCallResultRequest
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceCapabilitiesSnapshot
import app.amber.cloud.gateway.DeviceInvokeOutcome
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.EventReplayResult
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.DeviceToolInvokeExecutor
import app.amber.cloud.runtime.TurnPrivacyState
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.contentType
import io.ktor.http.headersOf
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ApnsStandbyWakeupTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    private fun generateTestEcPem(): String {
        val kp = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        return buildString {
            appendLine("-----BEGIN PRIVATE KEY-----")
            appendLine(Base64.getMimeEncoder(64, "\n".toByteArray()).encodeToString(kp.private.encoded))
            appendLine("-----END PRIVATE KEY-----")
        }
    }

    @Test
    fun `pushReachable is populated across capabilities endpoint, presence SSE broadcasts, and renderConnectedDevicesTail`() = testApplication {
        val dir = Files.createTempDirectory("apns-standby-presence").toFile()
        val state = CloudGatewayState(dir)
        val iphone = state.pairDevice(state.issuePairingTicket(), "ios", "B-iPhone") as CloudGatewayState.PairResult.Success
        val mac = state.pairDevice(state.issuePairingTicket(), "macos", "C-Mac") as CloudGatewayState.PairResult.Success
        val android = state.pairDevice(state.issuePairingTicket(), "android", "A-Android") as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(state) }

        try {
            // Register capabilities for all three devices before push is configured
            for ((token, platform) in listOf(iphone.token to "ios", mac.token to "macos", android.token to "android")) {
                val resp = client.put("/v2/devices/self/capabilities") {
                    bearerAuth(token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"$platform","tools":["device_status"],"consent":{"deviceStatus":true}}""")
                }
                assertEquals(HttpStatusCode.OK, resp.status)
                val snap = json.decodeFromString<DeviceCapabilitiesSnapshot>(resp.bodyAsText())
                assertFalse(snap.pushReachable, "pushConfigured=false 时 pushReachable 应为 false")
            }

            // Configure CompositePushSender with APNs only (no FCM)
            state.pushSender = CompositePushSender(apns = PushSender { Result.success(Unit) })
            val beforeSeq = state.eventBus.latestEventSeq()

            // iOS registers APNs token -> triggers EVENT_DEVICE_PRESENCE with pushReachable=true
            val regIos = client.post("/v1/push-token") {
                bearerAuth(iphone.token)
                contentType(ContentType.Application.Json)
                setBody("""{"token":"apns-tok-01","environment":"production"}""")
            }
            assertEquals(HttpStatusCode.OK, regIos.status)

            // Android registers FCM token, but FCM provider is not configured -> pushReachable remains false
            val regAndroid = client.post("/v1/push-token") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody("""{"token":"fcm-tok-01","provider":"fcm"}""")
            }
            assertEquals(HttpStatusCode.OK, regAndroid.status)

            // Verify GET /v2/devices/capabilities
            val listResp = client.get("/v2/devices/capabilities") { bearerAuth(mac.token) }
            assertEquals(HttpStatusCode.OK, listResp.status)
            val snapshots = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(listResp.bodyAsText()).associateBy { it.deviceId }
            assertTrue(snapshots.getValue(iphone.deviceId).pushReachable)
            assertFalse(snapshots.getValue(mac.deviceId).pushReachable)
            assertFalse(snapshots.getValue(android.deviceId).pushReachable)

            // Verify EVENT_DEVICE_PRESENCE broadcast from push-token registration
            val macDevice = state.findDeviceById(mac.deviceId)!!
            val replay1 = state.eventBus.replayAfter(macDevice, beforeSeq, setOf(CrossDeviceEventBus.EVENT_DEVICE_PRESENCE))
            val events1 = assertIs<EventReplayResult.Events>(replay1).events
            assertTrue(events1.any {
                val obj = it.envelope.payload.jsonObject
                obj["deviceId"]?.jsonPrimitive?.content == iphone.deviceId &&
                    obj["pushReachable"]?.jsonPrimitive?.boolean == true
            })

            // Rename iPhone -> EVENT_DEVICE_PRESENCE preserves pushReachable=true
            val seqBeforeRename = state.eventBus.latestEventSeq()
            val renameResp = client.patch("/v2/devices/${iphone.deviceId}") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"name":"B-iPhone Pro"}""")
            }
            assertEquals(HttpStatusCode.OK, renameResp.status)
            val replayRename = assertIs<EventReplayResult.Events>(
                state.eventBus.replayAfter(macDevice, seqBeforeRename, setOf(CrossDeviceEventBus.EVENT_DEVICE_PRESENCE))
            ).events
            assertTrue(replayRename.any {
                val obj = it.envelope.payload.jsonObject
                obj["deviceId"]?.jsonPrimitive?.content == iphone.deviceId &&
                    obj["deviceName"]?.jsonPrimitive?.content == "B-iPhone Pro" &&
                    obj["pushReachable"]?.jsonPrimitive?.boolean == true
            })

            // Render connected devices tail: Mac=live, iPhone=standby(push), Android=offline
            // Alphabetical names would be A-Android < B-iPhone Pro < C-Mac, so sorting must strictly be live -> standby(push) -> offline
            state.deviceToolMailbox.registerSseConnection(mac.deviceId)
            val tail = state.deviceToolMailbox.renderConnectedDevicesTail(state.loadDevicesStrict())!!
            val deviceLines = tail.lines().filter { it.startsWith("- ") }
            assertEquals(3, deviceLines.size)
            assertTrue(deviceLines[0].contains("C-Mac") && deviceLines[0].contains("·live·"), "Expected live first: $deviceLines")
            assertTrue(deviceLines[1].contains("B-iPhone Pro") && deviceLines[1].contains("·standby(push)·"), "Expected standby(push) second: $deviceLines")
            assertTrue(deviceLines[2].contains("A-Android") && deviceLines[2].contains("·offline·"), "Expected offline third: $deviceLines")

            // DELETE /v1/push-token -> EVENT_DEVICE_PRESENCE flips pushReachable=false
            val seqBeforeDel = state.eventBus.latestEventSeq()
            val delResp = client.delete("/v1/push-token") { bearerAuth(iphone.token) }
            assertEquals(HttpStatusCode.OK, delResp.status)
            val replayDel = assertIs<EventReplayResult.Events>(
                state.eventBus.replayAfter(macDevice, seqBeforeDel, setOf(CrossDeviceEventBus.EVENT_DEVICE_PRESENCE))
            ).events
            assertTrue(replayDel.any {
                val obj = it.envelope.payload.jsonObject
                obj["deviceId"]?.jsonPrimitive?.content == iphone.deviceId &&
                    obj["pushReachable"]?.jsonPrimitive?.boolean == false
            })
        } finally {
            state.close()
        }
    }

    @Test
    fun `ApnsPushSender formats device_call_wakeup background headers and payload per contract`() = runBlocking {
        val dir = Files.createTempDirectory("apns-wakeup-payload").toFile()
        val state = CloudGatewayState(dir)
        val requests = CopyOnWriteArrayList<HttpRequestData>()
        val mockClient = HttpClient(
            MockEngine { req ->
                requests.add(req)
                respond(
                    content = "",
                    status = HttpStatusCode.OK,
                    headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
                )
            }
        )
        try {
            val paired = state.pairDevice(state.issuePairingTicket(), "ios", "Owner iPhone") as CloudGatewayState.PairResult.Success
            state.registerPushToken(state.findDeviceById(paired.deviceId)!!, "tok-ios-wakeup", "sandbox")
            val sender = ApnsPushSender(
                config = ApnsConfig("KID1234567", "TEAM123456", "app.amber.ios", generateTestEcPem()),
                deviceLookup = state::findDeviceById,
                httpClient = mockClient,
            )

            // Without callId
            val res1 = sender.send(
                PushMessagePayload(
                    deviceId = paired.deviceId,
                    platform = "ios",
                    pushToken = "tok-ios-wakeup",
                    title = "",
                    body = "",
                    category = ApnsPushSender.DEVICE_CALL_WAKEUP_CATEGORY,
                    silent = true,
                    interruptionLevel = "passive",
                    type = "device_call_wakeup",
                    toolName = "local_calendar_list",
                )
            )
            assertTrue(res1.isSuccess)
            val req1 = requests[0]
            assertEquals("background", req1.headers["apns-push-type"])
            assertEquals("5", req1.headers["apns-priority"])
            val body1 = json.parseToJsonElement((req1.body as TextContent).text).jsonObject
            assertEquals(1, body1["aps"]!!.jsonObject["content-available"]!!.jsonPrimitive.int)
            assertEquals(setOf("content-available"), body1["aps"]!!.jsonObject.keys)
            assertEquals("device_call_wakeup", body1["type"]!!.jsonPrimitive.content)
            assertEquals("local_calendar_list", body1["tool"]!!.jsonPrimitive.content)
            assertNull(body1["callId"])

            // With callId
            val res2 = sender.send(
                PushMessagePayload(
                    deviceId = paired.deviceId,
                    platform = "ios",
                    pushToken = "tok-ios-wakeup",
                    title = "",
                    body = "",
                    toolCallId = "call-xyz-99",
                    category = ApnsPushSender.DEVICE_CALL_WAKEUP_CATEGORY,
                    silent = true,
                    interruptionLevel = "passive",
                    type = "device_call_wakeup",
                    toolName = "device_status",
                )
            )
            assertTrue(res2.isSuccess)
            val body2 = json.parseToJsonElement((requests[1].body as TextContent).text).jsonObject
            assertEquals("device_call_wakeup", body2["type"]!!.jsonPrimitive.content)
            assertEquals("device_status", body2["tool"]!!.jsonPrimitive.content)
            assertEquals("call-xyz-99", body2["callId"]!!.jsonPrimitive.content)
        } finally {
            mockClient.close()
            state.close()
        }
    }

    @Test
    fun `standby iOS lightweight tool triggers wakeup push, waits for pollCalls reconnect, and executes normally`() = runBlocking {
        val dir = Files.createTempDirectory("apns-wakeup-success").toFile()
        val clockSec = AtomicLong(1_765_000_000L)
        val sentPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val state = CloudGatewayState(
            dataDir = dir,
            pushSender = PushSender { payload ->
                sentPushes.add(payload)
                Result.success(Unit)
            },
            clockEpochSeconds = { clockSec.get().toDouble() },
        )
        try {
            val iphonePair = state.pairDevice(state.issuePairingTicket(), "ios", "Owner iPhone") as CloudGatewayState.PairResult.Success
            val macPair = state.pairDevice(state.issuePairingTicket(), "macos", "Offline Mac") as CloudGatewayState.PairResult.Success
            val iphone = state.findDeviceById(iphonePair.deviceId)!!
            val mac = state.findDeviceById(macPair.deviceId)!!
            state.registerPushToken(iphone, "ios-wakeup-token-1", "production")

            // Both Mac (no push, offline) and iPhone (APNs standby) declare local_calendar_list
            state.applyDeviceCapabilities(
                mac,
                DeviceCapabilitiesRequest(
                    protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                    appVersion = "2.0",
                    platform = "macos",
                    tools = listOf("local_calendar_list", "device_status"),
                    consent = mapOf("calendar" to true, "deviceStatus" to true),
                ),
            )
            state.applyDeviceCapabilities(
                iphone,
                DeviceCapabilitiesRequest(
                    protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                    appVersion = "2.0",
                    platform = "ios",
                    tools = listOf("local_calendar_list", "device_status"),
                    consent = mapOf("calendar" to true, "deviceStatus" to true),
                ),
            )
            assertFalse(state.deviceToolMailbox.isLive(iphone.id))

            // 1. Direct invoke() wakes standby iPhone via APNs and completes after pollCalls reconnects
            coroutineScope {
                val invokeJob = async {
                    state.deviceToolMailbox.invoke(
                        deviceId = iphone.id,
                        tool = "device_status",
                        args = buildJsonObject {},
                        timeoutMs = 12_000L,
                    )
                }
                withTimeout(2_000) {
                    while (sentPushes.isEmpty()) delay(10)
                }
                assertEquals(1, sentPushes.size)
                assertEquals(ApnsPushSender.DEVICE_CALL_WAKEUP_CATEGORY, sentPushes[0].category)
                assertEquals("device_status", sentPushes[0].toolName)

                // iPhone wakes up and starts short poll
                val polled = state.deviceToolMailbox.pollCalls(iphone, waitSeconds = 5)
                assertEquals(1, polled.size)
                assertEquals("device_status", polled[0].tool)
                state.deviceToolMailbox.submitResult(
                    iphone,
                    polled[0].callId,
                    DeviceCallResultRequest(status = "ok", result = buildJsonObject { put("battery", 88) }),
                )

                val outcome = withTimeout(3_000) { invokeJob.await() }
                val completed = assertIs<DeviceInvokeOutcome.Completed>(outcome)
                assertEquals("ok", completed.status)
                assertEquals(88, completed.result.jsonObject["battery"]!!.jsonPrimitive.int)
            }

            // 2. Advance past live grace + 15s cooldown -> auto-selection via DeviceToolInvokeExecutor prefers standby iOS over offline Mac
            clockSec.addAndGet(60L)
            assertFalse(state.deviceToolMailbox.isLive(iphone.id))
            val memoryStore = CloudMemoryStore(File(dir, "memory.db"))
            val executor = DeviceToolInvokeExecutor(state, memoryStore, clockMs = { clockSec.get() * 1_000L })
            val authCtx = RouterTurnAuthContext(
                conversationId = "conv-standby-wakeup",
                ownerAuthorized = true,
                isHubIsolated = false,
                directPrivateOwnerTurn = true,
                nativePrivateOwnerTurn = true,
                turnPrivacyState = TurnPrivacyState(),
            )
            coroutineScope {
                val autoJob = async {
                    withContext(authCtx) {
                        executor.execute(
                            buildJsonObject {
                                put("tool", "device_status")
                                put("device", "auto")
                            }
                        )
                    }
                }
                withTimeout(2_000) {
                    while (sentPushes.size < 2) delay(10)
                }
                assertEquals(iphone.id, sentPushes[1].deviceId)
                val polled = state.deviceToolMailbox.pollCalls(iphone, waitSeconds = 5)
                assertEquals(1, polled.size)
                state.deviceToolMailbox.submitResult(
                    iphone,
                    polled[0].callId,
                    DeviceCallResultRequest(status = "ok", result = buildJsonObject { put("battery", 77) }),
                )
                val autoResult = withTimeout(3_000) { autoJob.await() }
                assertEquals(true, autoResult["ok"]?.jsonPrimitive?.boolean)
                assertEquals(iphone.id, autoResult["deviceId"]?.jsonPrimitive?.content)
            }

            // 3. invokeFromClient also wakes standby iOS and executes
            clockSec.addAndGet(60L)
            assertFalse(state.deviceToolMailbox.isLive(iphone.id))
            coroutineScope {
                val clientCallJob = async {
                    state.deviceToolMailbox.invokeFromClient(
                        requester = mac,
                        targetDeviceId = iphone.id,
                        tool = "device_status",
                        arguments = buildJsonObject {},
                        waitSeconds = 12,
                        pairedDevices = state.loadDevicesStrict(),
                    )
                }
                withTimeout(2_000) {
                    while (sentPushes.size < 3) delay(10)
                }
                val polled = state.deviceToolMailbox.pollCalls(iphone, waitSeconds = 5)
                assertEquals(1, polled.size)
                state.deviceToolMailbox.submitResult(
                    iphone,
                    polled[0].callId,
                    DeviceCallResultRequest(status = "ok", result = buildJsonObject { put("battery", 66) }),
                )
                val resp = withTimeout(3_000) { clientCallJob.await() }
                assertEquals("completed", resp.status)
                assertEquals(66, resp.result?.jsonObject?.get("battery")?.jsonPrimitive?.int)
            }
        } finally {
            state.close()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun `standby wakeup timeout returns device_offline with Chinese explanation and respects 10s cap`() = runTest {
        val dir = Files.createTempDirectory("apns-wakeup-timeout").toFile()
        val pushCount = AtomicInteger(0)
        val state = CloudGatewayState(
            dataDir = dir,
            pushSender = PushSender {
                pushCount.incrementAndGet()
                Result.success(Unit)
            },
            clockEpochSeconds = { (1_765_000_000_000L + testScheduler.currentTime) / 1_000.0 },
        )
        try {
            val iphonePair = state.pairDevice(state.issuePairingTicket(), "ios", "Sleeping iPhone") as CloudGatewayState.PairResult.Success
            val iphone = state.findDeviceById(iphonePair.deviceId)!!
            state.registerPushToken(iphone, "ios-sleep-token", "production")
            state.applyDeviceCapabilities(
                iphone,
                DeviceCapabilitiesRequest(
                    protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                    appVersion = "2.0",
                    platform = "ios",
                    tools = listOf("device_status"),
                    consent = mapOf("deviceStatus" to true),
                ),
            )

            val outcome = state.deviceToolMailbox.invoke(
                deviceId = iphone.id,
                tool = "device_status",
                args = buildJsonObject {},
                timeoutMs = 15_000L,
            )
            val err = assertIs<DeviceInvokeOutcome.Error>(outcome)
            assertEquals("device_offline", err.code)
            assertEquals(DeviceToolMailbox.STANDBY_WAKEUP_TIMEOUT_MESSAGE, err.message)
            assertEquals(1, pushCount.get())
            assertEquals(DeviceToolMailbox.WAKEUP_WAIT_TIMEOUT_MS, testScheduler.currentTime)
        } finally {
            state.close()
        }
    }

    @Test
    fun `screen, ui, and virtual_display tools never trigger wakeup push`() = runBlocking {
        val dir = Files.createTempDirectory("apns-wakeup-forbidden").toFile()
        val pushCount = AtomicInteger(0)
        val state = CloudGatewayState(
            dataDir = dir,
            pushSender = PushSender {
                pushCount.incrementAndGet()
                Result.success(Unit)
            },
        )
        try {
            val iphonePair = state.pairDevice(state.issuePairingTicket(), "ios", "Standby iPhone") as CloudGatewayState.PairResult.Success
            val macPair = state.pairDevice(state.issuePairingTicket(), "macos", "Requester Mac") as CloudGatewayState.PairResult.Success
            val iphone = state.findDeviceById(iphonePair.deviceId)!!
            val mac = state.findDeviceById(macPair.deviceId)!!
            state.registerPushToken(iphone, "ios-screen-token", "production")
            state.applyDeviceCapabilities(
                iphone,
                DeviceCapabilitiesRequest(
                    protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                    appVersion = "2.0",
                    platform = "ios",
                    tools = listOf("screen.snapshot", "device_status"),
                    consent = mapOf("screen.snapshot" to true, "deviceStatus" to true),
                ),
            )

            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("screen.snapshot"))
            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("screen.record"))
            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("screen_record"))
            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("ui.tap"))
            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("virtual_display.run"))
            assertTrue(DeviceToolMailbox.isWakeupForbiddenTool("android_virtual_screen_screenshot"))
            assertFalse(DeviceToolMailbox.isWakeupForbiddenTool("local_calendar_list"))
            assertFalse(DeviceToolMailbox.isWakeupForbiddenTool("device_status"))

            val invokeRes = state.deviceToolMailbox.invoke(
                deviceId = iphone.id,
                tool = "screen.snapshot",
                args = buildJsonObject {},
                timeoutMs = 5_000L,
            )
            assertEquals("device_offline", assertIs<DeviceInvokeOutcome.Error>(invokeRes).code)
            assertEquals(0, pushCount.get(), "screen.snapshot 绝不能触发唤醒推送")

            val clientRes = state.deviceToolMailbox.invokeFromClient(
                requester = mac,
                targetDeviceId = iphone.id,
                tool = "screen.snapshot",
                arguments = buildJsonObject {},
                waitSeconds = 5,
                pairedDevices = state.loadDevicesStrict(),
            )
            assertEquals("failed", clientRes.status)
            assertEquals("device_offline", clientRes.error?.code)
            assertEquals(0, pushCount.get(), "客户端调用 screen.snapshot 绝不能触发唤醒推送")

            assertFalse(state.sendDeviceCallWakeupPush(iphone.id, "screen_record"))
            assertFalse(state.sendDeviceCallWakeupPush(iphone.id, "ui.click"))
            assertFalse(state.sendDeviceCallWakeupPush(iphone.id, "virtual_display.start"))
            assertEquals(0, pushCount.get())
        } finally {
            state.close()
        }
    }

    @Test
    fun `sendDeviceCallWakeupPush enforces 15s per-device cooldown and skips live devices`() = runBlocking {
        val dir = Files.createTempDirectory("apns-wakeup-cooldown").toFile()
        val clockSec = AtomicLong(1_765_000_000L)
        val pushCount = AtomicInteger(0)
        val state = CloudGatewayState(
            dataDir = dir,
            pushSender = PushSender {
                pushCount.incrementAndGet()
                Result.success(Unit)
            },
            clockEpochSeconds = { clockSec.get().toDouble() },
        )
        try {
            val iphonePair = state.pairDevice(state.issuePairingTicket(), "ios", "Cooldown iPhone") as CloudGatewayState.PairResult.Success
            val iphone = state.findDeviceById(iphonePair.deviceId)!!
            state.registerPushToken(iphone, "ios-cooldown-token", "sandbox")

            // First push succeeds
            assertTrue(state.sendDeviceCallWakeupPush(iphone.id, "local_calendar_list"))
            assertEquals(1, pushCount.get())

            // Within 15s cooldown -> throttled
            clockSec.addAndGet(14L)
            assertFalse(state.sendDeviceCallWakeupPush(iphone.id, "local_calendar_list"))
            assertEquals(1, pushCount.get())

            // At 15s -> allowed again
            clockSec.addAndGet(1L)
            assertTrue(state.sendDeviceCallWakeupPush(iphone.id, "local_calendar_list"))
            assertEquals(2, pushCount.get())

            // Live device -> skipped even after cooldown expires
            clockSec.addAndGet(20L)
            state.deviceToolMailbox.registerSseConnection(iphone.id)
            assertFalse(state.sendDeviceCallWakeupPush(iphone.id, "local_calendar_list"))
            assertEquals(2, pushCount.get())
        } finally {
            state.close()
        }
    }
}

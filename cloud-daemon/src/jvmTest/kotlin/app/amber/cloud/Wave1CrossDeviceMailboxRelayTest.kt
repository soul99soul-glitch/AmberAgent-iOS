package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.DeviceCapabilitiesSnapshot
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.RelayItemCreateRequest
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayItemListResponse
import app.amber.cloud.gateway.RelayItemMetadata
import app.amber.cloud.gateway.RelayStore
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.DIALOGUE_CONTRACT_SCHEMA_VERSION
import app.amber.cloud.orchestration.DialoguePage
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.ToolRiskLevel
import app.amber.cloud.runtime.ToolRiskPolicy
import app.amber.cloud.runtime.TurnPrivacyState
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
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class Wave1CrossDeviceMailboxRelayTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    @Test
    fun `GET v2 devices capabilities lists paired devices and routes Wave 1 multi-device tools`() = testApplication {
        val dir = Files.createTempDirectory("wave1-mailbox-route").toFile()
        val fakeClockSec = AtomicLong(1_700_000_000L)
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") },
            clockMs = { fakeClockSec.get() * 1_000L },
        )
        val state = kernel.gatewayState
        val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone 18 Pro") as CloudGatewayState.PairResult.Success
        val android = state.pairDevice(state.issuePairingTicket(), "android", "Xiaomi M261DB") as CloudGatewayState.PairResult.Success

        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }

        try {
            // 1. Unauthenticated rejected
            assertEquals(HttpStatusCode.Unauthorized, client.get("/v2/devices/capabilities").status)

            // 2. iOS announces device_status + clipboard + media; android_virtual_screen_* is stripped for iOS
            val iosCapResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol":"device-tool/1",
                        "appVersion":"2.7.0",
                        "platform":"ios",
                        "tools":["device_status","device_clipboard_read","device_media_latest","android_virtual_screen_run"],
                        "consent":{"deviceStatus":true,"clipboard":true,"mediaBridge":true,"virtualScreen":true}
                    }"""
                )
            }
            assertEquals(HttpStatusCode.OK, iosCapResp.status)
            val iosSnap = json.decodeFromString<DeviceCapabilitiesSnapshot>(iosCapResp.bodyAsText())
            assertEquals(listOf("device_clipboard_read", "device_media_latest", "device_status"), iosSnap.tools)

            // 3. Android announces virtualScreen + device_status
            val androidCapResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol":"device-tool/1",
                        "appVersion":"2.7.0",
                        "platform":"android",
                        "tools":["device_status","android_virtual_screen_screenshot","android_virtual_screen_run"],
                        "consent":{"deviceStatus":true,"virtualScreen":true}
                    }"""
                )
            }
            assertEquals(HttpStatusCode.OK, androidCapResp.status)

            // 4. GET /v2/devices/capabilities returns both paired snapshots
            val listResp = client.get("/v2/devices/capabilities") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.OK, listResp.status)
            val snapshots = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(listResp.bodyAsText())
            assertEquals(2, snapshots.size)
            assertTrue(snapshots.any { it.deviceId == ios.deviceId && it.platform == "ios" })
            assertTrue(snapshots.any { it.deviceId == android.deviceId && it.platform == "android" })

            // 5. Invoke device_status routed by targetPlatform = "ios", and android_virtual_screen_run routed to android with extended timeout
            coroutineScope {
                val iosPoll = async { client.get("/v2/devices/self/calls?wait=5") { bearerAuth(ios.token) } }
                val androidPoll = async { client.get("/v2/devices/self/calls?wait=5") { bearerAuth(android.token) } }
                withTimeout(2_000) {
                    while (!state.deviceToolMailbox.isLive(ios.deviceId) || !state.deviceToolMailbox.isLive(android.deviceId)) {
                        delay(10)
                    }
                }

                val authCtx = RouterTurnAuthContext(
                    ownerAuthorized = true,
                    conversationId = "00000000-0000-4000-8000-000000000001",
                    isHubIsolated = false,
                    directPrivateOwnerTurn = true,
                    nativePrivateOwnerTurn = true,
                    turnPrivacyState = TurnPrivacyState(),
                )
                val iosInvoke = async {
                    withContext(authCtx) {
                        kernel.deviceToolExecutor.execute(
                            buildJsonObject {
                                put("tool", "device_status")
                                put("targetPlatform", "ios")
                                put("args", buildJsonObject {})
                            }
                        )
                    }
                }
                val androidInvoke = async {
                    withContext(authCtx) {
                        kernel.deviceToolExecutor.execute(
                            buildJsonObject {
                                put("tool", "android_virtual_screen_run")
                                put("targetDeviceId", android.deviceId)
                                put("args", buildJsonObject {
                                    put("instruction", "打开设置查看电量")
                                    put("timeoutSeconds", 55)
                                })
                            }
                        )
                    }
                }

                val iosCalls = json.parseToJsonElement(iosPoll.await().bodyAsText()).jsonArray
                assertEquals(1, iosCalls.size)
                val iosCallId = iosCalls[0].jsonObject["callId"]!!.jsonPrimitive.content
                assertEquals("device_status", iosCalls[0].jsonObject["tool"]!!.jsonPrimitive.content)

                val androidCalls = json.parseToJsonElement(androidPoll.await().bodyAsText()).jsonArray
                assertEquals(1, androidCalls.size)
                val androidCallObj = androidCalls[0].jsonObject
                val androidCallId = androidCallObj["callId"]!!.jsonPrimitive.content
                assertEquals("android_virtual_screen_run", androidCallObj["tool"]!!.jsonPrimitive.content)
                // Virtual screen call gets > 15s budget (55s)
                val deadlineAt = androidCallObj["deadlineAt"]!!.jsonPrimitive.content.toLong()
                assertTrue(deadlineAt - state.deviceToolMailbox.clockMs() >= 50_000L)

                // Submit results
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/$iosCallId/result") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"batteryPercent":88,"lowPowerMode":false},"durationMs":12}""")
                    }.status,
                )
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/$androidCallId/result") {
                        bearerAuth(android.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"summary":"已完成","relayId":"rly_demo"},"durationMs":900}""")
                    }.status,
                )

                val iosOut = iosInvoke.await()
                assertTrue(iosOut["ok"]!!.jsonPrimitive.boolean)
                assertEquals(ios.deviceId, iosOut["deviceId"]!!.jsonPrimitive.content)

                val androidOut = androidInvoke.await()
                assertTrue(androidOut["ok"]!!.jsonPrimitive.boolean)
                assertEquals(android.deviceId, androidOut["deviceId"]!!.jsonPrimitive.content)
            }
        } finally {
            runBlocking {
                kernel.nativeDialogue.closeAndJoin()
                kernel.conversationTagger.closeAndJoin()
                kernel.commitmentExtractor.closeAndJoin()
                kernel.supertagStore.close()
                kernel.agentRegistry.close()
                kernel.orchestrationStore.close()
            }
            dir.deleteRecursively()
        }
    }

    @Test
    fun `Amber Drop v2 relay items enforces auth, 8MB limit, targetSelf filter, and TTL expiry`() = testApplication {
        val dir = Files.createTempDirectory("wave1-relay-http").toFile()
        val fakeClockSec = AtomicLong(1_700_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { fakeClockSec.get().toDouble() })
        val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
        val mac = state.pairDevice(state.issuePairingTicket(), "macos", "Studio Mac") as CloudGatewayState.PairResult.Success
        val unrelated = state.pairDevice(state.issuePairingTicket(), "harmony", "Harmony") as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(state) }

        try {
            // 1. Auth required
            assertEquals(HttpStatusCode.Unauthorized, client.get("/v2/relay/items").status)

            // 2. Create clipboard item from Mac targeting iOS
            val createResp = client.post("/v2/relay/items") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        RelayItemCreateRequest(
                            kind = "clipboard",
                            targetPlatform = "ios",
                            mimeType = "text/plain",
                            text = "验证码测试文本 12345",
                            ttlSeconds = 60,
                        )
                    )
                )
            }
            assertEquals(HttpStatusCode.Created, createResp.status)
            val created = json.decodeFromString<RelayItemMetadata>(createResp.bodyAsText())
            assertEquals("clipboard", created.kind)
            assertEquals(mac.deviceId, created.sourceDeviceId)
            assertEquals("ios", created.targetPlatform)
            assertEquals(created.createdAtMs + 60_000L, created.expiresAtMs)
            assertNull(created.textPreview)
            val itemPath = "/v2/relay/items/${created.id}"
            assertEquals(HttpStatusCode.NotFound, client.get(itemPath) { bearerAuth(unrelated.token) }.status)
            assertEquals(HttpStatusCode.NotFound, client.delete(itemPath) { bearerAuth(unrelated.token) }.status)
            val otherList = client.get("/v2/relay/items?targetSelf=false") { bearerAuth(unrelated.token) }.bodyAsText()
            assertTrue(json.decodeFromString<RelayItemListResponse>(otherList).items.isEmpty())
            assertFalse(otherList.contains("12345"))

            // 3. List with targetSelf=true on iOS finds it; on Mac does not
            val iosList = json.decodeFromString<RelayItemListResponse>(
                client.get("/v2/relay/items?since=0&targetSelf=true") { bearerAuth(ios.token) }.bodyAsText()
            )
            assertEquals(1, iosList.items.size)
            assertEquals(created.id, iosList.items.single().id)

            val macList = json.decodeFromString<RelayItemListResponse>(
                client.get("/v2/relay/items?since=0&targetSelf=true") { bearerAuth(mac.token) }.bodyAsText()
            )
            assertTrue(macList.items.isEmpty())

            // 4. GET /v2/relay/items/{id} returns full payload
            val fullResp = client.get("/v2/relay/items/${created.id}") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.OK, fullResp.status)
            val full = json.decodeFromString<RelayItemFull>(fullResp.bodyAsText())
            assertEquals("验证码测试文本 12345", full.text)

            // 5. > 8 MB decoded payload rejected with 413
            val oversized = Base64.getEncoder().encodeToString(ByteArray((RelayStore.MAX_ITEM_BYTES + 16).toInt()))
            val bigResp = client.post("/v2/relay/items") {
                bearerAuth(mac.token)
                contentType(ContentType.Application.Json)
                setBody("""{"kind":"file","mimeType":"application/octet-stream","dataBase64":"$oversized"}""")
            }
            assertEquals(HttpStatusCode.PayloadTooLarge, bigResp.status)

            // 6. TTL expiration auto-prunes item
            fakeClockSec.addAndGet(60)
            val expiredGet = client.get("/v2/relay/items/${created.id}") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.NotFound, expiredGet.status)

            // 7. Create another and delete it explicitly
            val create2 = client.post("/v2/relay/items") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"kind":"clipboard","mimeType":"text/plain","text":"hello"}""")
            }
            assertEquals(HttpStatusCode.Created, create2.status)
            val id2 = json.decodeFromString<RelayItemMetadata>(create2.bodyAsText()).id
            val delResp = client.delete("/v2/relay/items/$id2") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.OK, delResp.status)
            assertTrue(json.parseToJsonElement(delResp.bodyAsText()).jsonObject["deleted"]!!.jsonPrimitive.boolean)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$id2") { bearerAuth(ios.token) }.status)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `DialogueRoutes negotiates attachments-v1, resolves relayId and inline images, and strips for legacy clients`() = testApplication {
        val dir = Files.createTempDirectory("wave1-attachments-v1").toFile()
        val capturedImageParts = AtomicInteger()
        val capturedFileContent = AtomicBoolean()
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { messages, _ ->
                capturedImageParts.addAndGet(messages.flatMap { it.parts }.count { it is UIMessagePart.Image })
                if (messages.any { it.toText().contains("let relayFixture = 42") }) capturedFileContent.set(true)
                UIMessage.assistant("已收到图片")
            },
        )
        val state = kernel.gatewayState
        val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone 18 Pro") as CloudGatewayState.PairResult.Success
        val target = state.pairDevice(state.issuePairingTicket(), "android", "Target") as CloudGatewayState.PairResult.Success
        val other = state.pairDevice(state.issuePairingTicket(), "android", "Other") as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }

        try {
            // 1. Pre-upload an image via /v2/relay/items
            val tinyPngB64 = Base64.getEncoder().encodeToString(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
            val relayResp = client.post("/v2/relay/items") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"kind":"image","mimeType":"image/png","filename":"shot.png","targetDeviceId":"${target.deviceId}","targetPlatform":"android","dataBase64":"$tinyPngB64"}""")
            }
            assertEquals(HttpStatusCode.Created, relayResp.status)
            val relayId = json.decodeFromString<RelayItemMetadata>(relayResp.bodyAsText()).id
            val denied = client.post("/v2/dialogue/messages") {
                bearerAuth(other.token)
                header("X-Amber-Dialogue-Version", "1")
                header("X-Amber-Dialogue-Features", "attachments-v1")
                setBody("""{"requestId":"unauthorized-attachment","attachments":[{"relayId":"$relayId","mimeType":"image/png"}]}""")
            }
            assertEquals(HttpStatusCode.BadRequest, denied.status)
            assertTrue(denied.bodyAsText().contains("attachment_relay_not_found"))
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/relay/items/$relayId") { bearerAuth(other.token) }.status)
            assertEquals(HttpStatusCode.OK, client.get("/v2/relay/items/$relayId") { bearerAuth(target.token) }.status)
            val textBytes = Base64.getEncoder().encodeToString("let relayFixture = 42".encodeToByteArray())

            // 2. POST /v2/dialogue/messages with X-Amber-Dialogue-Features: attachments-v1 + relayId & inline attachment
            val msgResp = client.post("/v2/dialogue/messages") {
                bearerAuth(ios.token)
                header("X-Amber-Dialogue-Version", DIALOGUE_CONTRACT_SCHEMA_VERSION.toString())
                header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1,attachments-v1")
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "requestId":"req-att-1",
                        "text":"帮我看下这张截图",
                        "attachments":[
                            {"relayId":"$relayId","mimeType":"image/png","filename":"shot.png","caption":"主屏截图"},
                            {"mimeType":"image/png","filename":"inline.png","dataBase64":"$tinyPngB64"},
                            {"mimeType":"text/plain","filename":"script.swift","dataBase64":"$textBytes"}
                        ]
                    }"""
                )
            }
            assertEquals(HttpStatusCode.Accepted, msgResp.status)
            val echoed = msgResp.headers["X-Amber-Dialogue-Features"]
            assertNotNull(echoed)
            assertTrue(echoed.contains("attachments-v1"))

            // 3. GET /v2/dialogue/events WITH attachments-v1 returns attachment metadata
            val modernEventsResp = client.get("/v2/dialogue/events?after=0&limit=50") {
                bearerAuth(ios.token)
                header("X-Amber-Dialogue-Version", DIALOGUE_CONTRACT_SCHEMA_VERSION.toString())
                header("X-Amber-Dialogue-Features", "attachments-v1")
            }
            assertEquals(HttpStatusCode.OK, modernEventsResp.status)
            val modernPage = json.decodeFromString<DialoguePage>(modernEventsResp.bodyAsText())
            val userEvent = modernPage.items.firstOrNull { it.kind == "user_message" }
            assertNotNull(userEvent)
            assertEquals(3, userEvent.attachments?.size)
            assertEquals(relayId, userEvent.attachments?.first()?.relayId)
            assertEquals("shot.png", userEvent.attachments?.first()?.filename)

            // 4. GET /v2/dialogue/events WITHOUT attachments-v1 strips attachments for legacy compatibility
            val legacyEventsResp = client.get("/v2/dialogue/events?after=0&limit=50") {
                bearerAuth(ios.token)
                header("X-Amber-Dialogue-Version", DIALOGUE_CONTRACT_SCHEMA_VERSION.toString())
            }
            val legacyPage = json.decodeFromString<DialoguePage>(legacyEventsResp.bodyAsText())
            val legacyUserEvent = legacyPage.items.firstOrNull { it.kind == "user_message" }
            assertNotNull(legacyUserEvent)
            assertNull(legacyUserEvent.attachments)

            // 5. Wait for router to invoke model and verify multimodal UIMessagePart.Image was injected
            withTimeout(5_000) {
                while (capturedImageParts.get() < 2 || !capturedFileContent.get()) delay(25)
            }
            assertTrue(capturedFileContent.get())
        } finally {
            runBlocking {
                kernel.router.awaitIdle(includeWorkers = true)
                kernel.nativeDialogue.closeAndJoin()
                kernel.conversationTagger.closeAndJoin()
                kernel.commitmentExtractor.closeAndJoin()
                kernel.supertagStore.close()
                kernel.agentRegistry.close()
                kernel.orchestrationStore.close()
            }
            dir.deleteRecursively()
        }
    }

    @Test
    fun `device_wake enforces android-only platform, remoteWake consent, bringToForeground forwarding, and standby FCM wakeup`() = testApplication {
        val dir = Files.createTempDirectory("wave1-device-wake").toFile()
        val fakeClockSec = AtomicLong(1_765_000_000L)
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") },
            clockMs = { fakeClockSec.get() * 1_000L },
        )
        val state = kernel.gatewayState
        val sentFcmPushes = CopyOnWriteArrayList<PushMessagePayload>()
        state.pushSender = CompositePushSender(
            fcm = PushSender { payload ->
                sentFcmPushes.add(payload)
                Result.success(Unit)
            },
        )
        val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone 18 Pro") as CloudGatewayState.PairResult.Success
        val android = state.pairDevice(state.issuePairingTicket(), "android", "OPPO Find X9 Ultra") as CloudGatewayState.PairResult.Success

        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }

        try {
            // Policy & tool schema check
            assertEquals(ToolRiskLevel.L1, ToolRiskPolicy.classifyDeviceTool("device_wake"))
            assertTrue("device_wake" in ToolRiskPolicy.P3_CLIENT_CALLABLE_TOOLS)
            assertEquals("remoteWake", DeviceToolMailbox.consentKeyForTool("device_wake"))
            assertFalse(DeviceToolMailbox.isWakeupForbiddenTool("device_wake"))
            val def = kernel.deviceToolExecutor.toolDefinition()
            assertTrue(def.description.contains("device_wake") && def.description.contains("canRemoteWake"))
            assertTrue(def.parameters.toString().contains("\"device_wake\""))

            // 1. iOS announcing device_wake gets it stripped
            val iosCapResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol":"device-tool/1",
                        "appVersion":"2.8.0",
                        "platform":"ios",
                        "tools":["device_status","device_wake"],
                        "consent":{"deviceStatus":true,"remoteWake":true}
                    }"""
                )
            }
            assertEquals(HttpStatusCode.OK, iosCapResp.status)
            val iosSnap = json.decodeFromString<DeviceCapabilitiesSnapshot>(iosCapResp.bodyAsText())
            assertEquals(listOf("device_status"), iosSnap.tools)

            // 2. Android announces device_wake with remoteWake=false -> denied and omitted from connected-devices tail
            val androidDeniedResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol":"device-tool/1",
                        "appVersion":"2.8.0",
                        "platform":"android",
                        "tools":["device_status","device_wake"],
                        "consent":{"deviceStatus":true,"remoteWake":false}
                    }"""
                )
            }
            assertEquals(HttpStatusCode.OK, androidDeniedResp.status)
            val androidDeniedSnap = json.decodeFromString<DeviceCapabilitiesSnapshot>(androidDeniedResp.bodyAsText())
            assertEquals(listOf("device_status", "device_wake"), androidDeniedSnap.tools)
            assertFalse(state.deviceToolMailbox.renderConnectedDevicesTail(state.loadDevicesStrict())!!.contains("remoteWake"))

            val authCtx = RouterTurnAuthContext(
                ownerAuthorized = true,
                conversationId = "00000000-0000-4000-8000-000000000009",
                isHubIsolated = false,
                directPrivateOwnerTurn = true,
                nativePrivateOwnerTurn = true,
                turnPrivacyState = TurnPrivacyState(),
            )
            val deniedOut = withContext(authCtx) {
                kernel.deviceToolExecutor.execute(
                    buildJsonObject {
                        put("tool", "device_wake")
                        put("targetDeviceId", android.deviceId)
                    }
                )
            }
            assertFalse(deniedOut["ok"]!!.jsonPrimitive.boolean)
            assertEquals("device_denied", deniedOut["error"]!!.jsonPrimitive.content)

            // 3. Invalid args rejected
            val badArgOut = withContext(authCtx) {
                kernel.deviceToolExecutor.execute(
                    buildJsonObject {
                        put("tool", "device_wake")
                        put("args", buildJsonObject { put("bringToForeground", "yes") })
                    }
                )
            }
            assertFalse(badArgOut["ok"]!!.jsonPrimitive.boolean)
            assertEquals("invalid_args", badArgOut["error"]!!.jsonPrimitive.content)

            // 4. Enable remoteWake=true and register FCM token on Android -> capability summary includes remoteWake
            val androidEnabledResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """{
                        "protocol":"device-tool/1",
                        "appVersion":"2.8.0",
                        "platform":"android",
                        "tools":["device_status","device_wake"],
                        "consent":{"deviceStatus":true,"remoteWake":true}
                    }"""
                )
            }
            assertEquals(HttpStatusCode.OK, androidEnabledResp.status)
            val tail = state.deviceToolMailbox.renderConnectedDevicesTail(state.loadDevicesStrict())!!
            assertTrue(tail.contains("remoteWake"), "Expected remoteWake in tail: $tail")

            val regFcm = client.post("/v1/push-token") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody("""{"token":"fcm-x9u-wake-token","provider":"fcm"}""")
            }
            assertEquals(HttpStatusCode.OK, regFcm.status)
            assertFalse(state.deviceToolMailbox.isLive(android.deviceId))

            // 5. Standby Android with FCM token: device_wake triggers FCM wakeup push, waits for poll reconnect, defaults bringToForeground=true, and gets >=25s budget
            coroutineScope {
                val standbyInvoke = async {
                    withContext(authCtx) {
                        kernel.deviceToolExecutor.execute(
                            buildJsonObject {
                                put("tool", "device_wake")
                            }
                        )
                    }
                }
                withTimeout(2_000) {
                    while (sentFcmPushes.isEmpty()) delay(10)
                }
                assertEquals(1, sentFcmPushes.size)
                assertEquals(CompositePushSender.PROVIDER_FCM, sentFcmPushes[0].pushProvider)
                assertEquals("device_call_wakeup", sentFcmPushes[0].type)
                assertEquals("device_wake", sentFcmPushes[0].toolName)

                val wakePoll = client.get("/v2/devices/self/calls?wait=5") { bearerAuth(android.token) }
                val polled = json.parseToJsonElement(wakePoll.bodyAsText()).jsonArray
                assertEquals(1, polled.size)
                val callObj = polled[0].jsonObject
                assertEquals("device_wake", callObj["tool"]!!.jsonPrimitive.content)
                assertTrue(callObj["args"]!!.jsonObject["bringToForeground"]!!.jsonPrimitive.boolean)
                val budgetMs = callObj["deadlineAt"]!!.jsonPrimitive.content.toLong() - state.deviceToolMailbox.clockMs()
                assertTrue(budgetMs >= 25_000L, "Expected >=25s budget for standby device_wake, got $budgetMs")
                val callId = callObj["callId"]!!.jsonPrimitive.content
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/$callId/result") {
                        bearerAuth(android.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"unlocked":true,"screenOn":true,"broughtToForeground":true},"durationMs":850}""")
                    }.status,
                )
                val out = standbyInvoke.await()
                assertTrue(out["ok"]!!.jsonPrimitive.boolean)
                assertEquals(android.deviceId, out["deviceId"]!!.jsonPrimitive.content)
            }

            // 6. Live Android: device_wake forwards explicit bringToForeground=false with >=25s budget without re-sending FCM wakeup
            coroutineScope {
                val poll = async { client.get("/v2/devices/self/calls?wait=5") { bearerAuth(android.token) } }
                withTimeout(2_000) {
                    while (!state.deviceToolMailbox.isLive(android.deviceId)) delay(10)
                }
                val invokeJob = async {
                    withContext(authCtx) {
                        kernel.deviceToolExecutor.execute(
                            buildJsonObject {
                                put("tool", "device_wake")
                                put("args", buildJsonObject { put("bringToForeground", false) })
                            }
                        )
                    }
                }
                val polled = json.parseToJsonElement(poll.await().bodyAsText()).jsonArray
                assertEquals(1, polled.size)
                val callObj = polled[0].jsonObject
                assertEquals("device_wake", callObj["tool"]!!.jsonPrimitive.content)
                assertFalse(callObj["args"]!!.jsonObject["bringToForeground"]!!.jsonPrimitive.boolean)
                val budgetMs = callObj["deadlineAt"]!!.jsonPrimitive.content.toLong() - state.deviceToolMailbox.clockMs()
                assertTrue(budgetMs >= 25_000L, "Expected >=25s budget for live device_wake, got $budgetMs")
                assertEquals(1, sentFcmPushes.size)

                val callId = callObj["callId"]!!.jsonPrimitive.content
                assertEquals(
                    HttpStatusCode.OK,
                    client.post("/v2/devices/self/calls/$callId/result") {
                        bearerAuth(android.token)
                        contentType(ContentType.Application.Json)
                        setBody("""{"status":"ok","result":{"unlocked":true,"screenOn":true,"broughtToForeground":false},"durationMs":420}""")
                    }.status,
                )
                val out = invokeJob.await()
                assertTrue(out["ok"]!!.jsonPrimitive.boolean)
                assertEquals(android.deviceId, out["deviceId"]!!.jsonPrimitive.content)
            }
        } finally {
            runBlocking {
                kernel.router.awaitIdle(includeWorkers = true)
                kernel.nativeDialogue.closeAndJoin()
                kernel.conversationTagger.closeAndJoin()
                kernel.commitmentExtractor.closeAndJoin()
                kernel.supertagStore.close()
                kernel.agentRegistry.close()
                kernel.orchestrationStore.close()
            }
            dir.deleteRecursively()
        }
    }
}

package app.amber.cloud

import app.amber.cloud.gateway.ClientDeviceCallResponse
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CrossDeviceEventBus
import app.amber.cloud.gateway.DeviceCallPollItem
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceCapabilitiesSnapshot
import app.amber.cloud.gateway.DeviceToolMailbox
import app.amber.cloud.gateway.PeerDirectIdentityInfo
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.configureCloudGateway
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
import kotlinx.coroutines.delay
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PeerDirectContractTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private fun tempDir(prefix: String): File = Files.createTempDirectory(prefix).toFile()

    private fun pair(state: CloudGatewayState, platform: String, name: String): CloudGatewayState.PairResult.Success =
        state.pairDevice(state.issuePairingTicket(), platform, name) as CloudGatewayState.PairResult.Success

    private fun spkiPin(seed: Int): String {
        val digest = MessageDigest.getInstance("SHA-256").digest("peer-direct-key-$seed".toByteArray(Charsets.UTF_8))
        return Base64.getEncoder().encodeToString(digest)
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    @Test
    fun `shared contract §7 signature input and 51-byte binary frame test vectors match byte-for-byte`() {
        val helloA = """{"type":"hello","v":1,"from":"phone-a","to":"phone-b","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","platform":"ios","name":"iPhone","features":["rpc","transfer"],"tools":[],"consent":{}}"""
        val helloB = """{"type":"hello","v":1,"from":"phone-b","to":"phone-a","nonce":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=","platform":"android","name":"Xiaomi","features":["rpc","transfer","screen"],"tools":["android_virtual_screen_run"],"consent":{"virtualScreen":true}}"""

        val shaA = MessageDigest.getInstance("SHA-256").digest(helloA.toByteArray(Charsets.UTF_8))
        val shaB = MessageDigest.getInstance("SHA-256").digest(helloB.toByteArray(Charsets.UTF_8))
        val signingInput = "amber-peer/1".toByteArray(Charsets.US_ASCII) + byteArrayOf(0x00) + shaA + shaB
        assertEquals(
            "4ad09aaed5e4e3579e8df461bc01e074cf9fd5319992cdf988e7e4879314f91d",
            sha256Hex(signingInput),
        )

        val uuidHex = "00112233445546778899aabbccddeeff"
        val uuidBytes = ByteArray(16) { i -> uuidHex.substring(i * 2, i * 2 + 2).toInt(16).toByte() }
        val payload = "abc".toByteArray(Charsets.US_ASCII)
        val frame = ByteBuffer.allocate(48 + payload.size).order(ByteOrder.BIG_ENDIAN).apply {
            put("APD1".toByteArray(Charsets.US_ASCII))
            put(2.toByte()) // transfer.chunk
            put(0.toByte()) // flags
            putShort(48.toShort()) // headerBytes
            put(uuidBytes)
            putInt(1) // seq
            putLong(0L) // offset
            putInt(payload.size)
            putShort(0) // width
            putShort(0) // height
            putInt(0) // reserved
            put(payload)
        }.array()
        assertEquals(51, frame.size)
        val actualHex = frame.joinToString("") { "%02x".format(it) }
        assertEquals(
            "415044310200003000112233445546778899aabbccddeeff000000010000000000000000000000030000000000000000616263",
            actualHex,
        )
    }

    @Test
    fun `peerDirect registration validates format, rejects conflicts, preserves persisted identity on null PUT, and returns full list after restart`() = testApplication {
        val dir = tempDir("peer-direct-reg")
        val nowSec = AtomicLong(1_800_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val android = pair(state, "android", "Xiaomi 15")
        val legacyMac = pair(state, "macos", "Studio Mac")
        val pinIos = spkiPin(1)
        val pinAndroid = spkiPin(2)
        val pinOther = spkiPin(3)

        application { configureCloudGateway(state) }

        try {
            // 1. Invalid peerDirect values return 400 without persisting
            val invalidPayloads = listOf(
                """{"protocol":"device-tool/1","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":2,"spkiSha256":"$pinIos"}}""",
                """{"protocol":"device-tool/1","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":"1","spkiSha256":"$pinIos"}}""",
                """{"protocol":"device-tool/1","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":1,"spkiSha256":"not-base64"}}""",
                """{"protocol":"device-tool/1","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":1,"spkiSha256":"$pinIos","extra":true}}""",
                // Non-canonical trailing padding bits ('B' has low bit 1 in 43rd char for 32-byte digest)
                """{"protocol":"device-tool/1","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":1,"spkiSha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB="}}""",
            )
            for (body in invalidPayloads) {
                val resp = client.put("/v2/devices/self/capabilities") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(body)
                }
                assertEquals(HttpStatusCode.BadRequest, resp.status, "Expected 400 for $body")
            }

            // 2. Invalid protocol with valid peerDirect must fail 400 and NOT persist pin to devices.json
            val badProtoResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/999","appVersion":"1.0","platform":"ios","tools":[],"consent":{},"peerDirect":{"v":1,"spkiSha256":"$pinIos"}}""")
            }
            assertEquals(HttpStatusCode.BadRequest, badProtoResp.status)
            assertNull(state.loadDevicesStrict().first { it.id == ios.deviceId }.peerDirect)

            // 3. Valid registration persists atomically with name update
            val okIosResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"ios","deviceName":"iPhone Direct","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinIos"}}""")
            }
            assertEquals(HttpStatusCode.OK, okIosResp.status)
            val storedIos = state.loadDevicesStrict().first { it.id == ios.deviceId }
            assertEquals("iPhone Direct", storedIos.name)
            assertEquals(PeerDirectIdentityInfo(1, pinIos), storedIos.peerDirect)

            // Re-PUT with identical pin is idempotent (200)
            val idempotentResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"ios","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinIos"}}""")
            }
            assertEquals(HttpStatusCode.OK, idempotentResp.status)

            // 4. Same device ID changing pin -> 409 Conflict
            val rotateResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"ios","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinOther"}}""")
            }
            assertEquals(HttpStatusCode.Conflict, rotateResp.status)

            // 5. Different device ID reusing existing pin -> 409 Conflict
            val duplicatePinResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"android","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinIos"}}""")
            }
            assertEquals(HttpStatusCode.Conflict, duplicatePinResp.status)

            // Register Android with its own pin
            val okAndroidResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"android","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinAndroid"}}""")
            }
            assertEquals(HttpStatusCode.OK, okAndroidResp.status)

            // 6. PUT omitting peerDirect preserves persisted identity on disk, but clears in-memory v1 capability
            val nullPutResp = client.put("/v2/devices/self/capabilities") {
                bearerAuth(android.token)
                contentType(ContentType.Application.Json)
                setBody("""{"protocol":"device-tool/1","appVersion":"1.9","platform":"android","tools":["device_status"],"consent":{"deviceStatus":true}}""")
            }
            assertEquals(HttpStatusCode.OK, nullPutResp.status)
            assertEquals(PeerDirectIdentityInfo(1, pinAndroid), state.loadDevicesStrict().first { it.id == android.deviceId }.peerDirect)
            assertNull(state.deviceToolMailbox.capabilitiesOf(android.deviceId)?.peerDirect)

            // 7. Ordinary GET returns only in-memory snapshots (ios + android, NOT legacyMac) and NO X-Amber-Peer-Direct header
            val legacyGet = client.get("/v2/devices/capabilities") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.OK, legacyGet.status)
            assertNull(legacyGet.headers["X-Amber-Peer-Direct"])
            val legacyList = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(legacyGet.bodyAsText())
            assertEquals(setOf(ios.deviceId, android.deviceId), legacyList.map { it.deviceId }.toSet())

            // 8. GET ?peerDirect=1 returns X-Amber-Peer-Direct: 1 and ALL 3 paired members (including offline legacyMac)
            val fullGet = client.get("/v2/devices/capabilities?peerDirect=1") { bearerAuth(ios.token) }
            assertEquals(HttpStatusCode.OK, fullGet.status)
            assertEquals("1", fullGet.headers["X-Amber-Peer-Direct"])
            val fullRawArray = json.parseToJsonElement(fullGet.bodyAsText()).jsonArray
            assertEquals(3, fullRawArray.size)
            val fullList = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(fullGet.bodyAsText())
            val macEntry = fullList.first { it.deviceId == legacyMac.deviceId }
            assertEquals("Studio Mac", macEntry.deviceName)
            assertEquals("macos", macEntry.platform)
            assertEquals("device-tool/1", macEntry.protocol)
            assertEquals("", macEntry.appVersion)
            assertTrue(macEntry.tools.isEmpty())
            assertTrue(macEntry.consent.isEmpty())
            assertFalse(macEntry.live)
            assertEquals(0L, macEntry.updatedAtMs)
            assertNull(macEntry.peerDirect)
            // Ensure peerDirect key is omitted when device has no identity
            val macRawObj = fullRawArray.first { it.jsonObject["deviceId"]?.jsonPrimitive?.content == legacyMac.deviceId }.jsonObject
            assertFalse("peerDirect" in macRawObj)
            // Persisted identity for android is still returned in ?peerDirect=1 even after null PUT
            assertEquals(PeerDirectIdentityInfo(1, pinAndroid), fullList.first { it.deviceId == android.deviceId }.peerDirect)
        } finally {
            state.close()
        }

        // 9. Restart CloudGatewayState on same dataDir (empty in-memory mailbox) -> ?peerDirect=1 still returns full roster with persisted pins
        val restarted = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        try {
            testApplication {
                application { configureCloudGateway(restarted) }
                val afterRestartLegacy = client.get("/v2/devices/capabilities") { bearerAuth(ios.token) }
                assertEquals(HttpStatusCode.OK, afterRestartLegacy.status)
                assertNull(afterRestartLegacy.headers["X-Amber-Peer-Direct"])
                assertEquals(0, json.parseToJsonElement(afterRestartLegacy.bodyAsText()).jsonArray.size)

                val afterRestartFull = client.get("/v2/devices/capabilities?peerDirect=1") { bearerAuth(ios.token) }
                assertEquals(HttpStatusCode.OK, afterRestartFull.status)
                assertEquals("1", afterRestartFull.headers["X-Amber-Peer-Direct"])
                val list = json.decodeFromString<List<DeviceCapabilitiesSnapshot>>(afterRestartFull.bodyAsText())
                assertEquals(3, list.size)
                assertEquals(PeerDirectIdentityInfo(1, pinIos), list.first { it.deviceId == ios.deviceId }.peerDirect)
                assertEquals(PeerDirectIdentityInfo(1, pinAndroid), list.first { it.deviceId == android.deviceId }.peerDirect)
                assertNull(list.first { it.deviceId == legacyMac.deviceId }.peerDirect)
                assertTrue(list.all { !it.live && it.updatedAtMs == 0L && it.protocol == "device-tool/1" && it.appVersion == "" })
            }
        } finally {
            restarted.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun blockRunRoutesRespectPlatformCapabilitiesConsentAndRedelivery() = testApplication {
        val dir = tempDir("peer-block-run")
        val state = CloudGatewayState(dir)
        application { configureCloudGateway(state) }
        try {
            val mailbox = state.deviceToolMailbox
            val peers = listOf("android", "harmony", "ios", "macos").associateWith { pair(state, it, it) }
            val devices = state.loadDevicesStrict().associateBy { it.id }
            for ((platform, peer) in peers) {
                val target = devices.getValue(peer.deviceId)
                val caller = peers.getValue(if (platform == "ios") "android" else "ios")
                val pin = PeerDirectIdentityInfo(1, spkiPin(platform.hashCode()))
                val path = "/v2/devices/${target.id}/calls"
                val request = """{"tool":"block_run","arguments":{"name":"recipe__check","inputs":{}},"waitSeconds":0}"""
                val invocation = java.util.UUID.randomUUID().toString()
                val deadline = mailbox.clockMs() + 20_000
                val envelope = """{"invocationId":"$invocation","deadlineAt":$deadline,"peerRequest":$request}"""

                suspend fun register(v1: Boolean, enabled: Boolean = true, advertised: Boolean = true) {
                    val caps = DeviceCapabilitiesRequest(
                        protocol = "device-tool/1", platform = platform,
                        tools = if (advertised) listOf("block_run") else emptyList(),
                        consent = mapOf("block_run" to enabled), peerDirect = if (v1) pin else null,
                    )
                    val response = client.put("/v2/devices/self/capabilities") {
                        bearerAuth(peer.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(DeviceCapabilitiesRequest.serializer(), caps))
                    }
                    assertEquals(HttpStatusCode.OK, response.status, platform)
                    assertTrue(mailbox.pollCalls(target, 0).isEmpty(), platform)
                }

                suspend fun postCall(body: String) = client.post(path) {
                    bearerAuth(caller.token)
                    contentType(ContentType.Application.Json)
                    setBody(body)
                }

                suspend fun invoke(body: String): ClientDeviceCallResponse {
                    val response = postCall(body)
                    assertEquals(HttpStatusCode.OK, response.status, platform)
                    return json.decodeFromString(response.bodyAsText())
                }

                if (platform == "android" || platform == "harmony") {
                    register(v1 = false)
                    val legacy = invoke(request)
                    assertEquals("pending", legacy.status)
                    val item = mailbox.pollCalls(target, 0).single()
                    assertEquals(legacy.callId, item.callId)
                    assertEquals(caller.deviceId, item.requesterDeviceId)
                    assertNull(item.invocationId)
                    mailbox.submitResult(target, item.callId, app.amber.cloud.gateway.DeviceCallResultRequest("ok"))
                    assertEquals("peer_direct_unsupported", invoke(envelope).error?.code)
                    register(v1 = true, advertised = false)
                    assertEquals("device_unsupported", invoke(envelope).error?.code)
                    register(v1 = true, enabled = false)
                    assertEquals("device_denied", invoke(envelope).error?.code)
                }
                register(v1 = true)
                val forbidden = if (platform == "harmony") listOf("screen.snapshot", "device_wake", "miniapp_list")
                    else listOf("mac_run_task")
                for (tool in forbidden) {
                    val rejected = postCall(envelope.replace("block_run", tool))
                    assertEquals(HttpStatusCode.BadRequest, rejected.status, "$platform/$tool")
                    assertEquals("invalid_tool", json.parseToJsonElement(rejected.bodyAsText()).jsonObject["error"]?.jsonPrimitive?.content)
                }

                val accepted = invoke(envelope)
                assertEquals("pending", accepted.status, platform)
                assertEquals(accepted.callId, invoke(envelope).callId)
                val item = mailbox.pollCalls(target, 0).single()
                assertEquals(accepted.callId, item.callId)
                assertEquals("block_run", item.tool)
                assertEquals(JsonPrimitive(1), item.args["depth"])
                assertEquals(caller.deviceId, item.requesterDeviceId)
                assertEquals(invocation, item.invocationId)
                assertEquals(deadline, item.deadlineAt)
            }
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun miniAppRedeliveryOnlyAcceptsIosTargets() = testApplication {
        val dir = tempDir("peer-miniapps")
        val state = CloudGatewayState(dir)
        val ios = pair(state, "ios", "iPhone")
        val android = pair(state, "android", "Phone")
        application { configureCloudGateway(state) }
        try {
            val mailbox = state.deviceToolMailbox
            val tools = listOf("miniapp_list", "miniapp_read", "miniapp_data_write")
            val devices = state.loadDevicesStrict()
            for ((index,device) in devices.withIndex()) {
                mailbox.updateCapabilities(device, DeviceCapabilitiesRequest(protocol="device-tool/1",
                    platform=device.platform, tools=tools, consent=mapOf("miniApps" to true),
                    peerDirect=PeerDirectIdentityInfo(1, spkiPin(index)))).getOrThrow()
                mailbox.pollCalls(device,0)
            }
            val target = devices.single { it.id == ios.deviceId }
            for (tool in tools) {
                val body = """{"invocationId":"${java.util.UUID.randomUUID()}","deadlineAt":${mailbox.clockMs()+20000},
                    "peerRequest":{"tool":"$tool","arguments":{},"waitSeconds":0}}"""
                val rejected = client.post("/v2/devices/${android.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(body)
                }
                assertEquals(HttpStatusCode.BadRequest, rejected.status)
                val accepted = client.post("/v2/devices/${ios.deviceId}/calls") {
                    bearerAuth(android.token)
                    contentType(ContentType.Application.Json)
                    setBody(body)
                }
                val response = json.decodeFromString<ClientDeviceCallResponse>(accepted.bodyAsText())
                assertEquals("pending", response.status, response.error.toString())
                val item = mailbox.pollCalls(target,0).single()
                assertEquals(android.deviceId,item.requesterDeviceId)
                assertEquals(tool,item.tool)
                mailbox.submitResult(target,item.callId,app.amber.cloud.gateway.DeviceCallResultRequest("ok",JsonObject(emptyMap())))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test
    fun `redelivery POST validates shape, enforces v1 and deadline bounds, deduplicates before rate-limit, and delivers consistent fields across queued, SSE, and long-poll`() = testApplication {
        val dir = tempDir("peer-direct-redelivery")
        val nowSec = AtomicLong(1_800_000_000L)
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec.get().toDouble() })
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val android = pair(state, "android", "Xiaomi 15")
        val pinIos = spkiPin(10)
        val pinAndroid = spkiPin(11)

        val queuedCallbacks = mutableListOf<DeviceCallPollItem>()
        val originalOnCallQueued = state.deviceToolMailbox.onCallQueued
        state.deviceToolMailbox.onCallQueued = { devId, item, convId ->
            queuedCallbacks.add(item)
            originalOnCallQueued?.invoke(devId, item, convId)
        }

        application { configureCloudGateway(state) }

        try {
            // Register iOS with v1 and Android WITHOUT v1 initially
            assertEquals(
                HttpStatusCode.OK,
                client.put("/v2/devices/self/capabilities") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"ios","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinIos"}}""")
                }.status,
            )
            assertEquals(
                HttpStatusCode.OK,
                client.put("/v2/devices/self/capabilities") {
                    bearerAuth(android.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"device-tool/1","appVersion":"1.9","platform":"android","tools":["device_status","android_virtual_screen_run"],"consent":{"deviceStatus":true,"virtualScreen":true}}""")
                }.status,
            )
            state.deviceToolMailbox.registerSseConnection(android.deviceId)

            val nowMs = nowSec.get() * 1_000L
            val inv1 = "11111111-1111-4111-8111-111111111111"

            // 1. Mixed request shape (top-level tool + invocationId) -> 400
            val mixedResp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tool":"device_status","invocationId":"$inv1","deadlineAt":${nowMs + 20_000},"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals(HttpStatusCode.BadRequest, mixedResp.status)

            // 2. Forged requesterDeviceId in top-level or peerRequest -> 400
            val forgedTopResp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":${nowMs + 20_000},"requesterDeviceId":"spoof","peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals(HttpStatusCode.BadRequest, forgedTopResp.status)

            val forgedInnerResp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":${nowMs + 20_000},"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0,"requesterDeviceId":"spoof"}}""")
            }
            assertEquals(HttpStatusCode.BadRequest, forgedInnerResp.status)

            for (invalid in listOf(
                """{"tool":"device_status","arguments":{}}""",
                """{"tool":"device_status","arguments":null,"waitSeconds":0}""",
                """{"tool":"screen.record","arguments":{},"waitSeconds":0}""",
                """{"tool":"local_calendar_list","arguments":{},"waitSeconds":0}""",
            )) {
                val invalidResponse = client.post("/v2/devices/${android.deviceId}/calls") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"invocationId":"$inv1","deadlineAt":${nowMs + 20_000},"peerRequest":$invalid}""")
                }
                assertEquals(HttpStatusCode.BadRequest, invalidResponse.status)
            }

            // 3. Target without v1 rejects redelivery
            val noV1Resp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":${nowMs + 20_000},"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals(HttpStatusCode.OK, noV1Resp.status)
            val noV1Decoded = json.decodeFromString<ClientDeviceCallResponse>(noV1Resp.bodyAsText())
            assertEquals("failed", noV1Decoded.status)
            assertEquals("peer_direct_unsupported", noV1Decoded.error?.code)

            // Now Android reports v1
            assertEquals(
                HttpStatusCode.OK,
                client.put("/v2/devices/self/capabilities") {
                    bearerAuth(android.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"android","tools":["device_status","android_virtual_screen_run"],"consent":{"deviceStatus":true,"virtualScreen":true},"peerDirect":{"v":1,"spkiSha256":"$pinAndroid"}}""")
                }.status,
            )

            // 4. Expired deadlineAt and oversized deadlineAt (> tool cap) are rejected
            val expiredResp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":$nowMs,"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals("device_timeout", json.decodeFromString<ClientDeviceCallResponse>(expiredResp.bodyAsText()).error?.code)

            val oversizedResp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":${nowMs + 30_001},"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals("invalid_deadline_at", json.decodeFromString<ClientDeviceCallResponse>(oversizedResp.bodyAsText()).error?.code)

            // 5. Valid redelivery POST creates call, publishes once, and double POST with same K (reordered args) reuses callId without re-publishing or charging rate limit
            val deadline1 = nowMs + 25_000L
            val firstPost = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":$deadline1,"peerRequest":{"tool":"android_virtual_screen_run","arguments":{"b":2,"a":1},"waitSeconds":0,"conversationId":"c1"}}""")
            }
            assertEquals(HttpStatusCode.OK, firstPost.status)
            val firstResp = json.decodeFromString<ClientDeviceCallResponse>(firstPost.bodyAsText())
            assertEquals("pending", firstResp.status)
            assertTrue(firstResp.callId.isNotEmpty())
            assertEquals(1, queuedCallbacks.size)
            assertEquals(inv1, queuedCallbacks[0].invocationId)
            assertEquals(ios.deviceId, queuedCallbacks[0].requesterDeviceId)
            assertEquals(deadline1, queuedCallbacks[0].deadlineAt)

            // Fill second concurrency slot to MAX_CONCURRENT_PER_DEVICE (2) so a non-deduped call would be rate_limited
            val inv2 = "22222222-2222-4222-8222-222222222222"
            val secondSlotPost = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv2","deadlineAt":${nowMs + 25_000},"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals("pending", json.decodeFromString<ClientDeviceCallResponse>(secondSlotPost.bodyAsText()).status)

            // Duplicate POST for inv1 with reordered JSON keys in arguments succeeds even while concurrency is full, reuses callId, does NOT re-publish
            val dupPost = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":$deadline1,"peerRequest":{"tool":"android_virtual_screen_run","arguments":{"a":1,"b":2},"waitSeconds":0,"conversationId":"c1"}}""")
            }
            assertEquals(HttpStatusCode.OK, dupPost.status)
            val dupResp = json.decodeFromString<ClientDeviceCallResponse>(dupPost.bodyAsText())
            assertEquals(firstResp.callId, dupResp.callId)
            assertEquals("pending", dupResp.status)
            assertEquals(2, queuedCallbacks.size) // Still only inv1 + inv2

            // Conflicting args or deadlineAt for inv1 -> invocation_conflict
            val conflictArgs = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":$deadline1,"peerRequest":{"tool":"android_virtual_screen_run","arguments":{"a":999,"b":2},"waitSeconds":0}}""")
            }
            assertEquals("invocation_conflict", json.decodeFromString<ClientDeviceCallResponse>(conflictArgs.bodyAsText()).error?.code)

            val conflictDeadline = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$inv1","deadlineAt":${deadline1 - 1000},"peerRequest":{"tool":"android_virtual_screen_run","arguments":{"a":1,"b":2},"waitSeconds":0}}""")
            }
            assertEquals("invocation_conflict", json.decodeFromString<ClientDeviceCallResponse>(conflictDeadline.bodyAsText()).error?.code)

            // 6. Verify SSE delivery via resolveSseEvent carries identical invocationId, requesterDeviceId, deadlineAt
            val androidPaired = state.loadDevicesStrict().first { it.id == android.deviceId }
            val sseDelivered = state.deviceToolMailbox.deliverSseCall(android.deviceId, firstResp.callId)
            assertNotNull(sseDelivered)
            assertEquals(firstResp.callId, sseDelivered.callId)
            assertEquals(inv1, sseDelivered.invocationId)
            assertEquals(ios.deviceId, sseDelivered.requesterDeviceId)
            assertEquals(deadline1, sseDelivered.deadlineAt)

            // Verify resolveSseEvent resolves EVENT_DEVICE_CALL_QUEUED with full fields while eventBus stored only callId
            val replay = state.eventBus.replayAfter(androidPaired, 0L) as app.amber.cloud.gateway.EventReplayResult.Events
            val queuedBusEvent = replay.events.first { it.envelope.type == CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED && it.envelope.eventId == "device_call_queued:${firstResp.callId}" }.envelope
            assertEquals(setOf("callId"), queuedBusEvent.payload.jsonObject.keys)
            val resolvedSse = state.resolveSseEvent(queuedBusEvent, androidPaired)
            assertNotNull(resolvedSse)
            val resolvedItem = json.decodeFromString<DeviceCallPollItem>(resolvedSse.payload.toString())
            assertEquals(sseDelivered, resolvedItem)

            // 7. Verify long-poll GET /v2/devices/self/calls delivers inv2 with matching invocationId and requesterDeviceId
            val pollResp = client.get("/v2/devices/self/calls?wait=0") { bearerAuth(android.token) }
            assertEquals(HttpStatusCode.OK, pollResp.status)
            val polledItems = json.decodeFromString<List<DeviceCallPollItem>>(pollResp.bodyAsText())
            val polledInv2 = polledItems.firstOrNull { it.invocationId == inv2 }
            assertNotNull(polledInv2)
            assertEquals(ios.deviceId, polledInv2.requesterDeviceId)
            assertEquals(nowMs + 25_000, polledInv2.deadlineAt)

            // 8. Verify legacy server rejection contract: redelivery payload has no top-level tool key
            val redeliveryRaw = """{"invocationId":"$inv1","deadlineAt":$deadline1,"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}"""
            val parsedObj = json.parseToJsonElement(redeliveryRaw).jsonObject
            assertFalse("tool" in parsedObj, "Redelivery shape must NOT carry top-level tool so legacy servers reject it")
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun `redelivery across standby wakeup re-checks original deadline and preserves D instead of extending to fresh 60s`() = testApplication {
        val dir = tempDir("peer-direct-wakeup")
        val nowSec = AtomicLong(1_800_000_000L)
        val state = CloudGatewayState(
            dir,
            pushSender = PushSender { Result.success(Unit) },
            clockEpochSeconds = { nowSec.get().toDouble() },
        )
        val ios = pair(state, "ios", "iPhone 18 Pro")
        val android = pair(state, "android", "Xiaomi 15")
        val pinAndroid = spkiPin(21)

        application { configureCloudGateway(state) }

        try {
            assertEquals(
                HttpStatusCode.OK,
                client.put("/v2/devices/self/capabilities") {
                    bearerAuth(android.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"protocol":"device-tool/1","appVersion":"2.0","platform":"android","tools":["device_status"],"consent":{"deviceStatus":true},"peerDirect":{"v":1,"spkiSha256":"$pinAndroid"}}""")
                }.status,
            )
            // Standby wakeup hook advances clock by 2 seconds and brings android live
            state.deviceToolMailbox.onWakeStandbyDevice = { devId, _ ->
                nowSec.addAndGet(2)
                state.deviceToolMailbox.registerSseConnection(devId)
                true
            }

            val startMs = nowSec.get() * 1_000L
            val originalDeadline = startMs + 10_000L
            val invWake = "33333333-3333-4333-8333-333333333333"
            val resp = client.post("/v2/devices/${android.deviceId}/calls") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody("""{"invocationId":"$invWake","deadlineAt":$originalDeadline,"peerRequest":{"tool":"device_status","arguments":{},"waitSeconds":0}}""")
            }
            assertEquals(HttpStatusCode.OK, resp.status)
            val callResp = json.decodeFromString<ClientDeviceCallResponse>(resp.bodyAsText())
            assertEquals("pending", callResp.status)
            val delivered = state.deviceToolMailbox.deliverSseCall(android.deviceId, callResp.callId)
            assertNotNull(delivered)
            assertEquals(originalDeadline, delivered.deadlineAt)
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }
}

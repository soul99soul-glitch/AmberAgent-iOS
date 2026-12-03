package app.amber.cloud.gateway

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import app.amber.cloud.proactive.readBoundedBody
import io.ktor.server.request.receiveChannel
import kotlinx.coroutines.CancellationException
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put

/**
 * P3 device self-service endpoints:
 * - `PUT /v2/devices/self/capabilities`
 * - `GET /v2/devices/self/calls?wait=0..25`
 * - `POST /v2/devices/self/calls/{callId}/result`
 *
 * Device identity is derived exclusively from the Bearer token.
 */
internal fun Application.configureDeviceToolRoutes(
    state: CloudGatewayState,
    mailbox: DeviceToolMailbox,
    onCapabilitiesAccepted: (DeviceCapabilitiesSnapshot) -> Unit = {},
) {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }

    suspend fun ApplicationCall.respondError(code: Int, error: String) {
        respondText(
            json.encodeToString(buildJsonObject { put("error", error) }),
            ContentType.Application.Json,
            HttpStatusCode.fromValue(code),
        )
    }

    suspend fun ApplicationCall.authenticateDevice(): PairedDevice? {
        val token = request.header(HttpHeaders.Authorization)
            ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }
            ?.substringAfter(' ')
            ?.trim()
        return when (val auth = state.authenticateBearer(token)) {
            is CloudGatewayState.AuthResult.Authenticated -> auth.device
            is CloudGatewayState.AuthResult.Unauthorized -> {
                respondError(401, "unauthorized")
                null
            }
            is CloudGatewayState.AuthResult.CorruptedStore -> {
                respondError(500, auth.error)
                null
            }
        }
    }

    routing {
        get("/v2/devices/capabilities") {
            call.authenticateDevice() ?: return@get
            val pairedIds = runCatching { state.loadDevicesStrict().map { it.id }.toSet() }
                .getOrElse { return@get call.respondError(500, "device_store_unavailable") }
            val snapshots = mailbox.listCapabilities().filter { it.deviceId in pairedIds }.map {
                it.copy(accountBinding = null, mailModelDestination = null, lastReadAtMs = null, lastErrorCategory = null)
            }
            call.respondText(
                json.encodeToString(snapshots),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        put("/v2/devices/self/capabilities") {
            val device = call.authenticateDevice() ?: return@put
            val raw = try {
                call.receiveChannel().readBoundedBody(16_384)?.decodeToString()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@put call.respondError(400, "invalid_capabilities_payload")
            } ?: return@put call.respondError(400, "capabilities_payload_too_large")
            val request = runCatching { json.decodeFromString<DeviceCapabilitiesRequest>(raw) }.getOrElse {
                return@put call.respondError(400, "invalid_capabilities_payload")
            }
            val result = mailbox.updateCapabilities(device, request)
            result.fold(
                onSuccess = { snapshot ->
                    onCapabilitiesAccepted(snapshot)
                    state.recordAudit(
                        "device-capabilities-put",
                        mapOf(
                            "device" to device.id,
                            "platform" to snapshot.platform,
                            "toolCount" to snapshot.tools.size.toString(),
                        ),
                    )
                    call.respondText(
                        json.encodeToString(snapshot),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                },
                onFailure = { err ->
                    call.respondError(400, err.message ?: "invalid_capabilities_payload")
                },
            )
        }

        get("/v2/devices/self/calls") {
            val device = call.authenticateDevice() ?: return@get
            val waitRaw = call.request.queryParameters["wait"]
            val waitSeconds = if (waitRaw == null) {
                0
            } else {
                waitRaw.toIntOrNull()?.takeIf { it in 0..DeviceToolMailbox.MAX_LONG_POLL_SECONDS }
                    ?: return@get call.respondError(400, "invalid_wait")
            }
            val calls = mailbox.pollCalls(device, waitSeconds)
            call.respondText(
                json.encodeToString(calls),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/devices/self/calls/{callId}/result") {
            val device = call.authenticateDevice() ?: return@post
            val callId = call.parameters["callId"].orEmpty().trim()
            val bodyText = try {
                call.receiveChannel().readBoundedBody(DeviceToolMailbox.MAX_RESULT_PAYLOAD_BYTES)?.decodeToString()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_result_payload")
            } ?: return@post call.respondError(400, "result_payload_too_large")
            val req = runCatching { json.decodeFromString<DeviceCallResultRequest>(bodyText) }.getOrElse {
                return@post call.respondError(400, "invalid_result_payload")
            }
            when (val outcome = mailbox.submitResult(device, callId, req)) {
                is DeviceCallSubmitOutcome.Accepted -> {
                    state.recordAudit(
                        "device-call-result",
                        mapOf(
                            "device" to device.id,
                            "callId" to callId,
                            "status" to outcome.status,
                            "replayed" to outcome.replayed.toString(),
                        ),
                    )
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("ok", true)
                                put("replayed", outcome.replayed)
                                put("status", outcome.status)
                            }
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                DeviceCallSubmitOutcome.Cancelled -> call.respondError(409, "call_cancelled")
                DeviceCallSubmitOutcome.Expired -> call.respondError(410, "call_expired")
                DeviceCallSubmitOutcome.NotFound -> call.respondError(404, "call_not_found")
                is DeviceCallSubmitOutcome.Invalid -> call.respondError(400, outcome.reason)
            }
        }

        // #7 Remote Screen Peek: invoke Wave 1 `android_virtual_screen_screenshot` on a live paired Android device.
        post("/v2/devices/screen-peek") {
            val requester = call.authenticateDevice() ?: return@post
            val raw = try {
                call.receiveChannel().readBoundedBody(4_096)?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            } ?: return@post call.respondError(400, "invalid_screen_peek_request")
            val body = if (raw.isEmpty()) JsonObject(emptyMap()) else
                runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
                    ?: return@post call.respondError(400, "invalid_screen_peek_request")
            if (body.keys.any { it != "deviceId" && it != "maxEdgePx" }) {
                return@post call.respondError(400, "invalid_screen_peek_request")
            }
            val requestedDeviceId = body["deviceId"]?.let {
                (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content?.trim()
                    ?.takeIf { id -> id.isNotEmpty() && id.length <= 128 && id.none(Char::isISOControl) }
                    ?: return@post call.respondError(400, "invalid_device_id")
            }
            val maxEdgePx = body["maxEdgePx"]?.let {
                (it as? JsonPrimitive)?.takeUnless { value -> value.isString }?.intOrNull?.takeIf { edge -> edge in 256..2048 }
                    ?: return@post call.respondError(400, "invalid_max_edge_px")
            } ?: 1280

            val paired = runCatching { state.loadDevicesStrict().associateBy { it.id } }
                .getOrElse { return@post call.respondError(500, "device_store_unavailable") }
            val target = mailbox.listCapabilities()
                .filter { it.deviceId in paired && it.platform == "android" && it.live }
                .filter { "android_virtual_screen_screenshot" in it.tools && it.consent["virtualScreen"] == true }
                .firstOrNull { requestedDeviceId == null || it.deviceId == requestedDeviceId }

            if (target == null) {
                call.respondText(
                    json.encodeToString(
                        buildJsonObject {
                            put("status", "offline")
                            put("message", "当前没有在线且已授权虚拟屏截图的 Android 设备")
                        },
                    ),
                    ContentType.Application.Json,
                    HttpStatusCode.OK,
                )
                return@post
            }

            val invokeArgs = buildJsonObject {
                // Android's legacy uploader broadcasts. The server publishes the bounded inline image to this requester.
                put("uploadToRelay", false)
                put("maxEdgePx", maxEdgePx)
            }
            when (val outcome = mailbox.invoke(deviceId = target.deviceId, tool = "android_virtual_screen_screenshot", args = invokeArgs, timeoutMs = 20_000L)) {
                is DeviceInvokeOutcome.Completed -> {
                    state.recordAudit("remote-screen-peek", mapOf("requester" to requester.id, "target" to target.deviceId, "status" to outcome.status))
                    val resultObj = outcome.result as? JsonObject
                    if (outcome.status != "ok") {
                        val errMsg = (resultObj?.get("message") as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
                            ?: (resultObj?.get("error") as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
                            ?: "远端截图未成功"
                        call.respondText(
                            json.encodeToString(
                                buildJsonObject {
                                    put("status", "error")
                                    put("deviceId", target.deviceId)
                                    put("deviceName", target.deviceName)
                                    put("message", errMsg)
                                },
                            ),
                            ContentType.Application.Json,
                            HttpStatusCode.OK,
                        )
                        return@post
                    }
                    val mimeType = (resultObj?.get("mimeType") as? JsonPrimitive)
                        ?.takeIf { it.isString && it.content in setOf("image/jpeg", "image/png", "image/webp") }?.content
                    val dataBase64 = (resultObj?.get("dataBase64") as? JsonPrimitive)
                        ?.takeIf { it.isString }?.content
                    val sender = state.findDeviceById(target.deviceId)
                    val relay = if (mimeType != null && dataBase64 != null && sender != null &&
                        state.findDeviceById(requester.id) != null) {
                        state.relayStore.create(sender, RelayItemCreateRequest(
                            kind = "image", mimeType = mimeType, targetDeviceId = requester.id, dataBase64 = dataBase64,
                        )) as? RelayCreateOutcome.Created
                    } else null
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("status", if (relay == null) "error" else "ok")
                                put("deviceId", target.deviceId)
                                put("deviceName", target.deviceName)
                                if (relay != null) {
                                    put("mimeType", relay.metadata.mimeType)
                                    put("relayId", relay.metadata.id)
                                } else put("message", "无法传送私密截图，请重试")
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                is DeviceInvokeOutcome.Error -> {
                    val status = if (outcome.code == "device_offline") "offline" else "error"
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("status", status)
                                put("code", outcome.code)
                                put("deviceId", target.deviceId)
                                put("deviceName", target.deviceName)
                                put("message", outcome.message)
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
            }
        }
    }
}

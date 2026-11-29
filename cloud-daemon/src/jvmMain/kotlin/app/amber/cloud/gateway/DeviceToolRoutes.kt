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
import kotlinx.serialization.json.buildJsonObject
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
    }
}

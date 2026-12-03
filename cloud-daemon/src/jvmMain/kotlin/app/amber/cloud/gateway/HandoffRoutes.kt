package app.amber.cloud.gateway

import app.amber.cloud.proactive.readBoundedBody
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.request.receiveChannel
import io.ktor.server.response.respondText
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Cross-device conversation handoff endpoints:
 * - `POST /v2/handoff`
 * - `GET /v2/handoff/latest?since=<ms>`
 * - `DELETE /v2/handoff/{id}`
 */
internal fun Application.configureHandoffRoutes(
    state: CloudGatewayState,
    handoffStore: HandoffStore,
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
        post("/v2/handoff") {
            val device = call.authenticateDevice() ?: return@post
            val raw = try {
                call.receiveChannel().readBoundedBody(HandoffStore.MAX_HTTP_BODY_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_handoff_payload")
            } ?: return@post call.respondError(413, "handoff_payload_too_large")

            val req = try {
                json.decodeFromString<HandoffCreateRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_handoff_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_handoff_payload")
            }

            when (val outcome = handoffStore.create(device, req)) {
                is HandoffCreateOutcome.Created -> {
                    state.recordAudit(
                        "handoff-create",
                        mapOf(
                            "device" to device.id,
                            "handoffId" to outcome.item.id,
                            "host" to outcome.item.host,
                            "kind" to outcome.item.kind,
                        ),
                    )
                    call.respondText(
                        json.encodeToString(HandoffItem.serializer(), outcome.item),
                        ContentType.Application.Json,
                        HttpStatusCode.Created,
                    )
                }
                is HandoffCreateOutcome.Invalid -> call.respondError(outcome.statusCode, outcome.error)
            }
        }

        get("/v2/handoff/latest") {
            val device = call.authenticateDevice() ?: return@get
            val sinceRaw = call.request.queryParameters["since"]
            val sinceMs = if (sinceRaw == null || sinceRaw.isBlank()) {
                0L
            } else {
                sinceRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_since")
            }
            val list = handoffStore.listLatestForTarget(device = device, sinceMs = sinceMs)
            call.respondText(
                json.encodeToString(HandoffListResponse.serializer(), list),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        delete("/v2/handoff/{id}") {
            val device = call.authenticateDevice() ?: return@delete
            val id = call.parameters["id"].orEmpty().trim()
            if (id.isEmpty() || id.length > 128 || !handoffStore.delete(id, device)) {
                return@delete call.respondError(404, "handoff_not_found")
            }
            state.recordAudit("handoff-delete", mapOf("device" to device.id, "handoffId" to id))
            call.respondText(
                json.encodeToString(HandoffDeleteResponse.serializer(), HandoffDeleteResponse(deleted = true, id = id)),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

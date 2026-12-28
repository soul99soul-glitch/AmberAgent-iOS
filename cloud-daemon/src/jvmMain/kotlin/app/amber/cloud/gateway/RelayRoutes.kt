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
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Amber Drop short-lived cross-device relay endpoints (`/v2/relay/items`).
 */
internal fun Application.configureRelayRoutes(
    state: CloudGatewayState,
    relayStore: RelayStore,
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
        post("/v2/relay/items") {
            val device = call.authenticateDevice() ?: return@post
            val raw = try {
                call.receiveChannel().readBoundedBody(RelayStore.MAX_HTTP_BODY_BYTES)?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_relay_payload")
            } ?: return@post call.respondError(413, "relay_payload_too_large")

            val request = runCatching { json.decodeFromString<RelayItemCreateRequest>(raw) }.getOrElse {
                return@post call.respondError(400, "invalid_relay_payload")
            }
            val outcome = state.withPairedDevice(device) {
                val created = relayStore.create(device, request)
                if (created is RelayCreateOutcome.Created) {
                    val meta = created.metadata
                    state.recordAudit(
                        "relay-item-create",
                        mapOf(
                            "device" to device.id,
                            "itemId" to meta.id,
                            "kind" to meta.kind,
                            "byteSize" to meta.byteSize.toString(),
                        ),
                    )
                    if (meta.isTaskAttachment) return@withPairedDevice created
                    state.eventBus.publish(
                        type = CrossDeviceEventBus.EVENT_RELAY_CREATED,
                        payload = buildJsonObject {
                            put("id", meta.id)
                            put("sourceDeviceId", meta.sourceDeviceId)
                            meta.targetPlatform?.let { put("targetPlatform", it) }
                        },
                        targetDeviceId = meta.targetDeviceId,
                        eventId = "relay_created:${meta.id}",
                    )
                    state.deviceEventBus.publish(
                        type = DeviceEventTypes.RELAY_CREATED,
                        sourceDevice = device,
                        targetDeviceId = meta.targetDeviceId,
                        targetPlatform = meta.targetPlatform,
                        entityId = meta.id,
                    )
                }
                created
            } ?: return@post call.respondError(401, "unauthorized")

            when (outcome) {
                is RelayCreateOutcome.Created -> {
                    val meta = outcome.metadata
                    if (!meta.isTaskAttachment) state.sendToPairedDevices(
                        failureAudit = "relay-push-failed",
                        urgent = false,
                        filterDevice = { target ->
                            when {
                                meta.targetDeviceId != null -> target.id == meta.targetDeviceId && target.id != device.id
                                meta.targetPlatform != null -> target.platform.equals(meta.targetPlatform, ignoreCase = true) && target.id != device.id
                                else -> target.id != device.id
                            }
                        },
                    ) { target ->
                        state.buildRelayPushPayload(target, meta)
                    }
                    call.respondText(
                        json.encodeToString(meta),
                        ContentType.Application.Json,
                        HttpStatusCode.Created,
                    )
                }
                is RelayCreateOutcome.Invalid -> {
                    call.respondError(outcome.statusCode, outcome.error)
                }
            }
        }

        get("/v2/relay/items") {
            val device = call.authenticateDevice() ?: return@get
            val sinceRaw = call.request.queryParameters["since"]
            val sinceMs = if (sinceRaw == null || sinceRaw.isBlank()) {
                0L
            } else {
                sinceRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_since")
            }
            val targetSelfRaw = call.request.queryParameters["targetSelf"]?.trim()?.lowercase()
            val targetSelf = targetSelfRaw == "true" || targetSelfRaw == "1"
            val list = relayStore.list(device = device, sinceMs = sinceMs, targetSelf = targetSelf)
            call.respondText(
                json.encodeToString(list),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        get("/v2/relay/items/{id}") {
            val device = call.authenticateDevice() ?: return@get
            val id = call.parameters["id"].orEmpty().trim()
            if (id.isEmpty() || id.length > 128) {
                return@get call.respondError(404, "relay_item_not_found")
            }
            val item = relayStore.get(id, device)
                ?: return@get call.respondError(404, "relay_item_not_found")
            call.respondText(
                json.encodeToString(item),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        delete("/v2/relay/items/{id}") {
            val device = call.authenticateDevice() ?: return@delete
            val id = call.parameters["id"].orEmpty().trim()
            val deleted = if (id.isEmpty() || id.length > 128) null else relayStore.deleteAndReturn(id, device)
            if (deleted == null) {
                return@delete call.respondError(404, "relay_item_not_found")
            }
            state.recordAudit("relay-item-delete", mapOf("device" to device.id, "itemId" to id))
            val deletedPayload = buildJsonObject {
                put("id", deleted.id)
                put("sourceDeviceId", deleted.sourceDeviceId)
                deleted.targetPlatform?.let { put("targetPlatform", it) }
            }
            if (deleted.targetDeviceId != null) {
                state.eventBus.publish(
                    type = CrossDeviceEventBus.EVENT_RELAY_DELETED,
                    payload = deletedPayload,
                    targetDeviceId = deleted.sourceDeviceId,
                    eventId = "relay_deleted:${deleted.id}:${deleted.sourceDeviceId}",
                )
                if (deleted.targetDeviceId != deleted.sourceDeviceId) {
                    state.eventBus.publish(
                        type = CrossDeviceEventBus.EVENT_RELAY_DELETED,
                        payload = deletedPayload,
                        targetDeviceId = deleted.targetDeviceId,
                        eventId = "relay_deleted:${deleted.id}:${deleted.targetDeviceId}",
                    )
                }
            } else {
                state.eventBus.publish(
                    type = CrossDeviceEventBus.EVENT_RELAY_DELETED,
                    payload = deletedPayload,
                    targetDeviceId = null,
                    eventId = "relay_deleted:${deleted.id}",
                )
            }
            call.respondText(
                json.encodeToString(RelayItemDeleteResponse(deleted = true, id = id)),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

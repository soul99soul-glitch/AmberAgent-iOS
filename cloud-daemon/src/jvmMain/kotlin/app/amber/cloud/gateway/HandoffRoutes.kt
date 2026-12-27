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
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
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
    val appScope = this
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    val handoffRequestJson = Json(json) { coerceInputValues = true }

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
                handoffRequestJson.decodeFromString<HandoffCreateRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_handoff_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_handoff_payload")
            }

            val outcome = state.withPairedDevice(device) {
                val created = handoffStore.create(device, req) { item ->
                    item.roundtripId == null || state.crossDeviceTasks.handoff(
                        item, item.targetDeviceId?.let(state::findDeviceById)?.name ?: "目标设备",
                    )
                }
                if (created is HandoffCreateOutcome.Created) {
                    val createdItem = created.item
                    state.recordAudit(
                        "handoff-create",
                        mapOf(
                            "device" to device.id,
                            "handoffId" to createdItem.id,
                            "host" to createdItem.host,
                            "kind" to createdItem.kind,
                        ),
                    )
                    state.eventBus.publish(
                        type = CrossDeviceEventBus.EVENT_HANDOFF_CREATED,
                        payload = buildJsonObject {
                            put("id", createdItem.id)
                            put("sourceDeviceId", createdItem.sourceDeviceId)
                            createdItem.targetPlatform?.let { put("targetPlatform", it) }
                        },
                        targetDeviceId = createdItem.targetDeviceId,
                        conversationId = createdItem.targetConversationId ?: createdItem.sourceConversationId,
                        eventId = "handoff_created:${createdItem.id}",
                    )
                    state.deviceEventBus.publish(
                        type = DeviceEventTypes.HANDOFF_CREATED,
                        sourceDevice = device,
                        targetDeviceId = createdItem.targetDeviceId,
                        targetPlatform = createdItem.targetPlatform,
                        entityId = createdItem.id,
                    )
                }
                created
            } ?: return@post call.respondError(401, "unauthorized")

            when (outcome) {
                is HandoffCreateOutcome.Created -> {
                    val createdItem = outcome.item
                    if (state.pushConfigured) {
                        appScope.launch(Dispatchers.IO) {
                            try {
                                state.sendHandoffWakeupPush(createdItem)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                state.recordAudit("handoff-wakeup-push-failed", mapOf("handoffId" to createdItem.id))
                            }
                        }
                    }
                    state.sendToPairedDevices(
                        failureAudit = "handoff-push-failed",
                        urgent = true,
                        filterDevice = { target ->
                            when {
                                createdItem.targetDeviceId != null -> target.id == createdItem.targetDeviceId && target.id != device.id
                                createdItem.targetPlatform != null -> target.platform.equals(createdItem.targetPlatform, ignoreCase = true) && target.id != device.id
                                else -> target.id != device.id
                            }
                        },
                    ) { target ->
                        if (state.hasForegroundHandoffStream(target.id)) null
                        else state.buildHandoffPushPayload(target, createdItem)
                    }
                    call.respondText(
                        json.encodeToString(HandoffItem.serializer(), createdItem),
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
            val deleted = if (id.isEmpty() || id.length > 128) null else handoffStore.deleteAndReturn(id, device)
            if (deleted == null) {
                return@delete call.respondError(404, "handoff_not_found")
            }
            if (deleted.kind == HandoffStore.KIND_RETURN_RESULT && deleted.roundtripId != null) {
                state.macMergeStore.acknowledgeReturn(deleted.roundtripId, deleted.id)
            }
            state.recordAudit("handoff-delete", mapOf("device" to device.id, "handoffId" to id))
            val deletedPayload = buildJsonObject {
                put("id", deleted.id)
                put("sourceDeviceId", deleted.sourceDeviceId)
                deleted.targetPlatform?.let { put("targetPlatform", it) }
            }
            if (deleted.targetDeviceId != null) {
                state.eventBus.publish(
                    type = CrossDeviceEventBus.EVENT_HANDOFF_DELETED,
                    payload = deletedPayload,
                    targetDeviceId = deleted.sourceDeviceId,
                    eventId = "handoff_deleted:${deleted.id}:${deleted.sourceDeviceId}",
                )
                if (deleted.targetDeviceId != deleted.sourceDeviceId) {
                    state.eventBus.publish(
                        type = CrossDeviceEventBus.EVENT_HANDOFF_DELETED,
                        payload = deletedPayload,
                        targetDeviceId = deleted.targetDeviceId,
                        eventId = "handoff_deleted:${deleted.id}:${deleted.targetDeviceId}",
                    )
                }
            } else {
                state.eventBus.publish(
                    type = CrossDeviceEventBus.EVENT_HANDOFF_DELETED,
                    payload = deletedPayload,
                    targetDeviceId = null,
                    eventId = "handoff_deleted:${deleted.id}",
                )
            }
            call.respondText(
                json.encodeToString(HandoffDeleteResponse.serializer(), HandoffDeleteResponse(deleted = true, id = id)),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

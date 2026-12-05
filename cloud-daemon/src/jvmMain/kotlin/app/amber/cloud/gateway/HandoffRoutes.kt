package app.amber.cloud.gateway

import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject

private val handoffRequestJson = Json(gatewayJson) { coerceInputValues = true }

/** Cross-device conversation handoff endpoints (`POST/GET/DELETE /v2/handoff`). */
internal fun Application.configureHandoffRoutes(state: CloudGatewayState, handoffStore: HandoffStore) {
    val appScope = this
    routing {
        post("/v2/handoff") {
            val device = call.authenticateGatewayDevice(state) ?: return@post
            val raw = call.readBoundedGatewayUtf8(
                HandoffStore.MAX_HTTP_BODY_BYTES, "invalid_handoff_payload", "handoff_payload_too_large"
            ) ?: return@post
            val req = try {
                handoffRequestJson.decodeFromString<HandoffCreateRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondGatewayError(400, "invalid_handoff_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondGatewayError(400, "invalid_handoff_payload")
            }
            when (val outcome = handoffStore.create(device, req)) {
                is HandoffCreateOutcome.Created -> {
                    val item = outcome.item
                    state.recordAudit(
                        "handoff-create",
                        mapOf("device" to device.id, "handoffId" to item.id, "host" to item.host),
                    )
                    state.deviceEventBus.publish(
                        type = DeviceEventTypes.HANDOFF_CREATED,
                        sourceDevice = device,
                        targetDeviceId = item.targetDeviceId,
                        targetPlatform = item.targetPlatform,
                        entityId = item.id,
                        payload = gatewayJson.encodeToJsonElement(HandoffItem.serializer(), item).jsonObject,
                    )
                    if (state.pushConfigured) {
                        appScope.launch(Dispatchers.IO) {
                            try {
                                state.sendHandoffWakeupPush(item)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                state.recordAudit("handoff-wakeup-push-failed", mapOf("handoffId" to item.id))
                            }
                        }
                    }
                    call.respondGatewayJson(HandoffItem.serializer(), item, HttpStatusCode.Created)
                }
                is HandoffCreateOutcome.Invalid -> call.respondGatewayError(outcome.statusCode, outcome.error)
            }
        }

        get("/v2/handoff/latest") {
            val device = call.authenticateGatewayDevice(state) ?: return@get
            val sinceMs = call.parseNonNegativeLongQuery("since") ?: return@get
            call.respondGatewayJson(HandoffListResponse.serializer(), handoffStore.listLatestForTarget(device, sinceMs))
        }

        delete("/v2/handoff/{id}") {
            val device = call.authenticateGatewayDevice(state) ?: return@delete
            val id = call.parameters["id"].orEmpty().trim()
            if (id.isEmpty() || id.length > 128 || !handoffStore.delete(id, device)) {
                return@delete call.respondGatewayError(404, "handoff_not_found")
            }
            state.recordAudit("handoff-delete", mapOf("device" to device.id, "handoffId" to id))
            call.respondGatewayJson(HandoffDeleteResponse.serializer(), HandoffDeleteResponse(deleted = true, id = id))
        }
    }
}

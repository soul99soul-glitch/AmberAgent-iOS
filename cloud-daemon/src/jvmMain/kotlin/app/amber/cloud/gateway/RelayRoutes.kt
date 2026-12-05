package app.amber.cloud.gateway

import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.jsonObject

/** Amber Drop short-lived cross-device relay endpoints (`/v2/relay/items`). */
internal fun Application.configureRelayRoutes(state: CloudGatewayState, relayStore: RelayStore) {
    routing {
        post("/v2/relay/items") {
            val device = call.authenticateGatewayDevice(state) ?: return@post
            val raw = call.readBoundedGatewayUtf8(
                RelayStore.MAX_HTTP_BODY_BYTES, "invalid_relay_payload", "relay_payload_too_large"
            ) ?: return@post
            val request = runCatching { gatewayJson.decodeFromString<RelayItemCreateRequest>(raw) }.getOrElse {
                return@post call.respondGatewayError(400, "invalid_relay_payload")
            }
            when (val outcome = relayStore.create(device, request)) {
                is RelayCreateOutcome.Created -> {
                    val meta = outcome.metadata
                    state.recordAudit(
                        "relay-item-create",
                        mapOf(
                            "device" to device.id,
                            "itemId" to meta.id,
                            "kind" to meta.kind,
                            "byteSize" to meta.byteSize.toString(),
                        ),
                    )
                    state.deviceEventBus.publish(
                        type = DeviceEventTypes.RELAY_CREATED,
                        sourceDevice = device,
                        targetDeviceId = meta.targetDeviceId,
                        targetPlatform = meta.targetPlatform,
                        entityId = meta.id,
                        payload = gatewayJson.encodeToJsonElement(
                            RelayItemMetadata.serializer(),
                            meta.copy(filename = meta.filename?.let(::redactContinuityText)),
                        ).jsonObject,
                    )
                    call.respondGatewayJson(gatewayJson.encodeToString(meta), HttpStatusCode.Created)
                }
                is RelayCreateOutcome.Invalid -> call.respondGatewayError(outcome.statusCode, outcome.error)
            }
        }

        get("/v2/relay/items") {
            val device = call.authenticateGatewayDevice(state) ?: return@get
            val sinceMs = call.parseNonNegativeLongQuery("since") ?: return@get
            val targetSelfRaw = call.request.queryParameters["targetSelf"]?.trim()?.lowercase()
            val targetSelf = targetSelfRaw == "true" || targetSelfRaw == "1"
            call.respondGatewayJson(gatewayJson.encodeToString(relayStore.list(device, sinceMs, targetSelf)))
        }

        get("/v2/relay/items/{id}") {
            val device = call.authenticateGatewayDevice(state) ?: return@get
            val id = call.parameters["id"].orEmpty().trim()
            val item = if (id.isNotEmpty() && id.length <= 128) relayStore.get(id, device) else null
            if (item == null) return@get call.respondGatewayError(404, "relay_item_not_found")
            call.respondGatewayJson(gatewayJson.encodeToString(item))
        }

        delete("/v2/relay/items/{id}") {
            val device = call.authenticateGatewayDevice(state) ?: return@delete
            val id = call.parameters["id"].orEmpty().trim()
            if (id.isEmpty() || id.length > 128 || !relayStore.delete(id, device)) {
                return@delete call.respondGatewayError(404, "relay_item_not_found")
            }
            state.recordAudit("relay-item-delete", mapOf("device" to device.id, "itemId" to id))
            call.respondGatewayJson(gatewayJson.encodeToString(RelayItemDeleteResponse(deleted = true, id = id)))
        }
    }
}

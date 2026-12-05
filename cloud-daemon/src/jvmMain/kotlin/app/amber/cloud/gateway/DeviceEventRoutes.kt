package app.amber.cloud.gateway

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.request.header
import io.ktor.server.response.header
import io.ktor.server.response.respondTextWriter
import io.ktor.server.routing.get
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.serialization.SerializationException
import kotlin.time.TimeSource

/**
 * Device-scoped real-time event stream & passive session checkpoint routes:
 * - `GET /v2/devices/self/events` (JSON long-poll default; SSE when `Accept: text/event-stream` or `format=sse`)
 * - `PUT /v2/devices/self/checkpoint`
 * - `GET /v2/devices/checkpoints`
 */
internal fun Application.configureDeviceEventRoutes(
    state: CloudGatewayState,
    eventBus: DeviceEventBus,
    checkpointStore: DeviceSessionCheckpointStore,
) {
    routing {
        get("/v2/devices/self/events") {
            val device = call.authenticateGatewayDevice(state) ?: return@get
            val sinceSeq = call.parseNonNegativeLongQuery("sinceSeq", invalidError = "invalid_sinceSeq") ?: return@get
            val sinceStreamId = call.request.queryParameters["streamId"]
            val waitRaw = call.request.queryParameters["wait"]
            val waitSeconds = if (waitRaw.isNullOrBlank()) {
                DeviceEventBus.DEFAULT_WAIT_SECONDS
            } else {
                waitRaw.toIntOrNull()?.takeIf { it in 0..DeviceEventBus.MAX_WAIT_SECONDS }
                    ?: return@get call.respondGatewayError(400, "invalid_wait")
            }
            val accept = call.request.header(HttpHeaders.Accept).orEmpty().lowercase()
            val format = call.request.queryParameters["format"]?.trim()?.lowercase()
            val wantsSse = accept.contains("text/event-stream") || format == "sse"

            if (!wantsSse) {
                val response = eventBus.pollEvents(device, sinceSeq, waitSeconds, sinceStreamId)
                call.authenticateGatewayDevice(state) ?: return@get
                call.response.header(HttpHeaders.CacheControl, "no-store")
                call.respondGatewayJson(DeviceEventsResponse.serializer(), response)
                return@get
            }

            call.response.header(HttpHeaders.CacheControl, "no-store")
            call.response.header(HttpHeaders.Connection, "keep-alive")
            call.respondTextWriter(
                contentType = ContentType.Text.EventStream,
                status = HttpStatusCode.OK,
            ) {
                var cursor = sinceSeq
                var streamId = sinceStreamId
                val maxWindowMs = waitSeconds * 1_000L
                val startedAt = TimeSource.Monotonic.markNow()
                while (true) {
                    val remainingMs = (maxWindowMs - startedAt.elapsedNow().inWholeMilliseconds).coerceAtLeast(0L)
                    val stepWaitMs = minOf(DeviceEventBus.SSE_PING_INTERVAL_MS, remainingMs)
                    val batch = eventBus.awaitNextEvents(device, cursor, stepWaitMs, streamId)
                    if (state.findDeviceById(device.id)?.tokenHash != device.tokenHash) break
                    cursor = batch.latestSeq
                    streamId = batch.streamId
                    if (batch.events.isNotEmpty()) {
                        for (event in batch.events) {
                            val data = gatewayJson.encodeToString(DeviceEvent.serializer(), event)
                            write("id: ${event.seq}\n")
                            write("event: ${event.type}\n")
                            write("data: $data\n\n")
                        }
                        flush()
                    } else {
                        write(": ping\n\n")
                        flush()
                    }
                    if (startedAt.elapsedNow().inWholeMilliseconds >= maxWindowMs) {
                        break
                    }
                }
            }
        }

        put("/v2/devices/self/checkpoint") {
            val device = call.authenticateGatewayDevice(state) ?: return@put
            val raw = call.readBoundedGatewayUtf8(
                DeviceSessionCheckpointStore.MAX_HTTP_BODY_BYTES,
                "invalid_checkpoint_payload",
                "checkpoint_payload_too_large",
            ) ?: return@put
            val req = try {
                gatewayJson.decodeFromString<DeviceSessionCheckpointPutRequest>(raw)
            } catch (_: SerializationException) {
                return@put call.respondGatewayError(400, "invalid_checkpoint_payload")
            } catch (_: IllegalArgumentException) {
                return@put call.respondGatewayError(400, "invalid_checkpoint_payload")
            }
            when (val outcome = state.storeSessionCheckpoint(device, req)) {
                is CheckpointPutOutcome.Stored ->
                    call.respondGatewayJson(DeviceSessionCheckpoint.serializer(), outcome.checkpoint, HttpStatusCode.OK)
                is CheckpointPutOutcome.Invalid -> call.respondGatewayError(outcome.statusCode, outcome.error)
            }
        }

        get("/v2/devices/checkpoints") {
            val device = call.authenticateGatewayDevice(state) ?: return@get
            val response = checkpointStore.listForDevice(device)
            call.response.header(HttpHeaders.CacheControl, "no-store")
            call.respondGatewayJson(DeviceSessionCheckpointsResponse.serializer(), response)
        }
    }
}

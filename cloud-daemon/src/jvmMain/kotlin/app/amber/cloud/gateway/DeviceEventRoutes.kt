package app.amber.cloud.gateway

import app.amber.cloud.proactive.readBoundedBody
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.request.receiveChannel
import io.ktor.server.response.header
import io.ktor.server.response.respondText
import io.ktor.server.response.respondTextWriter
import io.ktor.server.routing.get
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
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
                respondError(500, "paired_devices_unavailable")
                null
            }
        }
    }

    routing {
        get("/v2/devices/self/events") {
            val device = call.authenticateDevice() ?: return@get
            val accept = call.request.header(HttpHeaders.Accept).orEmpty().lowercase()
            val format = call.request.queryParameters["format"]?.trim()?.lowercase()
            val wantsSse = accept.contains("text/event-stream") || format == "sse"
            val sinceRaw = call.request.queryParameters["sinceSeq"]?.takeIf { it.isNotBlank() }
                ?: if (wantsSse) call.request.header("Last-Event-ID")?.trim() else null
            val sinceSeq = if (sinceRaw.isNullOrBlank()) {
                0L
            } else {
                sinceRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_sinceSeq")
            }
            val sinceStreamId = call.request.queryParameters["streamId"]
            val waitRaw = call.request.queryParameters["wait"]
            val waitSeconds = if (waitRaw.isNullOrBlank()) {
                DeviceEventBus.DEFAULT_WAIT_SECONDS
            } else {
                waitRaw.toIntOrNull()?.takeIf { it in 0..DeviceEventBus.MAX_WAIT_SECONDS }
                    ?: return@get call.respondError(400, "invalid_wait")
            }
            if (!wantsSse) {
                val response = eventBus.pollEvents(device, sinceSeq, waitSeconds, sinceStreamId)
                val current = call.authenticateDevice() ?: return@get
                val visible = response.copy(events = response.events.mapNotNull { state.resolveDeviceEvent(it, current) })
                call.response.header(HttpHeaders.CacheControl, "no-store")
                call.respondText(
                    json.encodeToString(DeviceEventsResponse.serializer(), visible),
                    ContentType.Application.Json,
                    HttpStatusCode.OK,
                )
                return@get
            }

            val foreground = call.request.queryParameters["deviceState"] != "background"
            call.response.header(HttpHeaders.CacheControl, "no-store, no-transform")
            call.response.header(HttpHeaders.Connection, "keep-alive")
            call.response.header("X-Accel-Buffering", "no")
            call.respondTextWriter(
                contentType = ContentType.Text.EventStream,
                status = HttpStatusCode.OK,
            ) {
                val writeEvents: suspend () -> Unit = {
                    var cursor = sinceSeq
                    var streamId = sinceStreamId
                    val maxWindowMs = waitSeconds * 1_000L
                    val startedAt = TimeSource.Monotonic.markNow()
                    while (true) {
                        val remainingMs = (maxWindowMs - startedAt.elapsedNow().inWholeMilliseconds).coerceAtLeast(0L)
                        val stepWaitMs = minOf(DeviceEventBus.SSE_PING_INTERVAL_MS, remainingMs)
                        val batch = eventBus.awaitNextEvents(device, cursor, stepWaitMs, streamId)
                        val current = state.findDeviceById(device.id)?.takeIf { it.tokenHash == device.tokenHash } ?: break
                        cursor = batch.latestSeq
                        streamId = batch.streamId
                        if (batch.needsSnapshot) {
                            val reset = json.encodeToString(buildJsonObject {
                                put("needsSnapshot", true)
                                put("latestSeq", cursor)
                                streamId?.let { put("streamId", it) }
                            })
                            write("event: stream.reset\ndata: $reset\n\n")
                        }
                        val events = batch.events.mapNotNull { state.resolveDeviceEvent(it, current) }
                        if (events.isNotEmpty()) {
                            for (event in events) {
                                val data = json.encodeToString(DeviceEvent.serializer(), event)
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
                if (foreground) eventBus.withForegroundStream(device.id, writeEvents) else writeEvents()
            }
        }

        put("/v2/devices/self/checkpoint") {
            val device = call.authenticateDevice() ?: return@put
            val raw = try {
                call.receiveChannel().readBoundedBody(DeviceSessionCheckpointStore.MAX_HTTP_BODY_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@put call.respondError(400, "invalid_checkpoint_payload")
            } ?: return@put call.respondError(413, "checkpoint_payload_too_large")
            val req = try {
                json.decodeFromString<DeviceSessionCheckpointPutRequest>(raw)
            } catch (_: SerializationException) {
                return@put call.respondError(400, "invalid_checkpoint_payload")
            } catch (_: IllegalArgumentException) {
                return@put call.respondError(400, "invalid_checkpoint_payload")
            }
            when (val outcome = state.storeSessionCheckpoint(device, req)) {
                is CheckpointPutOutcome.Stored -> call.respondText(
                    json.encodeToString(DeviceSessionCheckpoint.serializer(), outcome.checkpoint),
                    ContentType.Application.Json,
                    HttpStatusCode.OK,
                )
                is CheckpointPutOutcome.Invalid -> call.respondError(outcome.statusCode, outcome.error)
            }
        }

        get("/v2/devices/checkpoints") {
            val device = call.authenticateDevice() ?: return@get
            val response = checkpointStore.listForDevice(device)
            call.response.header(HttpHeaders.CacheControl, "no-store")
            call.respondText(
                json.encodeToString(DeviceSessionCheckpointsResponse.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

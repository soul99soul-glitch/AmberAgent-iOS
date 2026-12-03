package app.amber.cloud.gateway

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.withCharset
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.response.header
import io.ktor.server.response.respondBytesWriter
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.utils.io.writeStringUtf8
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Phase 2 real-time Server-Sent Events endpoint (§2.2):
 * - `GET /v2/events/stream?after=<eventSeq>&topics=<csv>&deviceState=<active|background>`
 */
internal fun Application.configureCrossDeviceEventsRoutes(
    state: CloudGatewayState,
    eventBus: CrossDeviceEventBus = state.eventBus,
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
        get("/v2/events/stream") {
            val device = call.authenticateDevice() ?: return@get

            val afterParam = call.request.queryParameters["after"]?.trim()?.takeIf { it.isNotEmpty() }
            val lastEventIdHeader = call.request.header("Last-Event-ID")?.trim()?.takeIf { it.isNotEmpty() }
            val cursorRaw = afterParam ?: lastEventIdHeader
            val requestedAfter: Long? = if (cursorRaw == null) {
                null
            } else {
                cursorRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_after")
            }

            val deviceState = call.request.queryParameters["deviceState"]?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                ?: "active"
            if (deviceState != "active" && deviceState != "background") {
                return@get call.respondError(400, "invalid_device_state")
            }

            val topics = call.request.queryParameters["topics"]
                ?.split(',')
                ?.map { it.trim() }
                ?.filter { it.isNotEmpty() }
                ?.toSet()
                .orEmpty()

            call.response.header(HttpHeaders.CacheControl, "no-cache, no-transform")
            call.response.header(HttpHeaders.Connection, "keep-alive")
            call.response.header("X-Accel-Buffering", "no")

            call.respondBytesWriter(
                contentType = ContentType.Text.EventStream.withCharset(Charsets.UTF_8),
                status = HttpStatusCode.OK,
            ) {
                val isForeground = deviceState == "active"
                state.deviceToolMailbox.registerSseConnection(device.id)
                if (isForeground) {
                    eventBus.registerForegroundSse(device.id)
                }
                val liveQueue = Channel<StoredCrossDeviceEvent>(capacity = 256)
                try {
                    coroutineScope {
                        val collector = launch {
                            eventBus.liveEvents.collect { event ->
                                liveQueue.trySend(event)
                            }
                        }
                        try {
                            var lastSentSeq: Long
                            if (requestedAfter == null) {
                                lastSentSeq = eventBus.latestEventSeq()
                            } else {
                                when (val replay = eventBus.replayAfter(device, requestedAfter, topics)) {
                                    is EventReplayResult.Reset -> {
                                        writeStringUtf8(eventBus.formatStreamResetFrame(replay.reason, replay.latestEventSeq))
                                        flush()
                                        lastSentSeq = replay.latestEventSeq
                                    }
                                    is EventReplayResult.Events -> {
                                        lastSentSeq = requestedAfter
                                        for (event in replay.events) {
                                            writeStringUtf8(eventBus.formatSseFrame(event.envelope))
                                            lastSentSeq = maxOf(lastSentSeq, event.envelope.eventSeq)
                                        }
                                        flush()
                                    }
                                }
                            }
                            // Flush HTTP headers promptly even when there are no replayed events yet.
                            flush()

                            while (true) {
                                val next = withTimeoutOrNull(eventBus.heartbeatIntervalMs) {
                                    liveQueue.receive()
                                }
                                if (next == null) {
                                    writeStringUtf8(": ping ${eventBus.clockMs()}\n\n")
                                    flush()
                                    continue
                                }
                                if (next.envelope.eventSeq <= lastSentSeq) continue
                                if (!eventBus.isVisibleTo(next, device)) continue
                                if (!eventBus.matchesTopics(next.envelope.type, topics)) continue
                                writeStringUtf8(eventBus.formatSseFrame(next.envelope))
                                flush()
                                lastSentSeq = next.envelope.eventSeq
                            }
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (_: Exception) {
                            // Client closed the SSE connection.
                        } finally {
                            collector.cancel()
                        }
                    }
                } finally {
                    liveQueue.close()
                    if (isForeground) {
                        eventBus.unregisterForegroundSse(device.id)
                    }
                    state.deviceToolMailbox.unregisterSseConnection(device.id)
                }
            }
        }
    }
}

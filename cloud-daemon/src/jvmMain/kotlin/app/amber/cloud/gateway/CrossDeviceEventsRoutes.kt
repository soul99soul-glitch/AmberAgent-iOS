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
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.time.TimeSource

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
            val wantsReports = call.wantsReports()
            val wantsStatusSync = CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED in topics
            // Approval receipt names can differ on the wire for old mobile inboxes.
            val replayTopics = if (wantsStatusSync || CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED in topics) {
                topics + CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED + CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED
            } else topics

            call.response.header(HttpHeaders.CacheControl, "no-cache, no-transform")
            call.response.header(HttpHeaders.Connection, "keep-alive")
            call.response.header("X-Accel-Buffering", "no")

            call.respondBytesWriter(
                contentType = ContentType.Text.EventStream.withCharset(Charsets.UTF_8),
                status = HttpStatusCode.OK,
            ) {
                var cursor = requestedAfter ?: eventBus.latestEventSeq()
                val isForeground = deviceState == "active"
                state.deviceToolMailbox.registerSseConnection(device.id)
                if (isForeground) {
                    eventBus.registerForegroundSse(device.id)
                }
                val changes = Channel<Unit>(Channel.CONFLATED)
                try {
                    coroutineScope {
                        val collector = launch(start = CoroutineStart.UNDISPATCHED) {
                            eventBus.changes.collect { changes.trySend(Unit) }
                        }
                        try {
                            flush()
                            var lastWrite = TimeSource.Monotonic.markNow()
                            while (state.findDeviceById(device.id)?.tokenHash == device.tokenHash) {
                                when (val replay = eventBus.replayAfter(device, cursor, replayTopics)) {
                                    is EventReplayResult.Reset -> {
                                        writeStringUtf8(eventBus.formatStreamResetFrame(replay.reason, replay.latestEventSeq))
                                        flush()
                                        lastWrite = TimeSource.Monotonic.markNow()
                                        cursor = replay.latestEventSeq
                                    }
                                    is EventReplayResult.Events -> {
                                        for (event in replay.events) {
                                            val frame = state.resolveSseEvent(event.envelope, device, wantsStatusSync, wantsReports) ?: continue
                                            if (!eventBus.matchesTopics(frame.type, topics)) continue
                                            writeStringUtf8(eventBus.formatSseFrame(frame))
                                            flush()
                                            lastWrite = TimeSource.Monotonic.markNow()
                                        }
                                        cursor = replay.latestSeq
                                    }
                                }
                                val untilPingMs = eventBus.heartbeatIntervalMs - lastWrite.elapsedNow().inWholeMilliseconds
                                if (untilPingMs <= 0) {
                                    writeStringUtf8(": ping ${eventBus.clockMs()}\n\n")
                                    flush()
                                    lastWrite = TimeSource.Monotonic.markNow()
                                }
                                withTimeoutOrNull(
                                    (eventBus.heartbeatIntervalMs - lastWrite.elapsedNow().inWholeMilliseconds).coerceAtLeast(1L),
                                ) { changes.receive() }
                            }
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (_: java.io.IOException) {
                            // Client closed the SSE connection.
                        } finally {
                            collector.cancel()
                        }
                    }
                } finally {
                    changes.close()
                    if (isForeground) {
                        eventBus.unregisterForegroundSse(device.id)
                    }
                    state.deviceToolMailbox.unregisterSseConnection(device.id)
                }
            }
        }
    }
}

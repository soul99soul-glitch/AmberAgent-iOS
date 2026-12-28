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
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.encodeToJsonElement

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

            val fields = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
                ?: return@post call.respondError(400, "invalid_handoff_payload")
            val returning = (fields["kind"] as? JsonPrimitive)?.content?.trim()?.lowercase() == HandoffStore.KIND_RETURN_RESULT
            val roundtrip = (fields["roundtripId"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            if (call.rejectUnsupported(state, device.id, if (returning) "return" else "start", fields, roundtrip)) return@post
            val req = runCatching { handoffRequestJson.decodeFromJsonElement<HandoffCreateRequest>(fields) }.getOrNull()
                ?: return@post call.respondError(400, "invalid_handoff_payload")
            val reports = state.macMergeStore.reports
            val negotiated = call.wantsReports()
            if (!returning && "deliveryMode" in fields && (!negotiated || "taskId" !in fields)) {
                return@post call.respondError(409, "delivery_not_negotiated")
            }
            val report = if (negotiated && !returning && "taskId" in fields) {
                val start = runCatching { gatewayJson.decodeFromJsonElement<ReportStart>(fields) }.getOrNull()
                    ?: return@post call.respondError(400, "invalid_delivery")
                if (!start.valid(device.id, req.targetDeviceId, req.sourceConversationId ?: req.conversationId) ||
                    start.taskId != req.roundtripId || state.findDeviceById(start.executor) == null) {
                    return@post call.respondError(400, "invalid_delivery")
                }
                start.copy(aliases = ReportAliases(roundtripId = req.roundtripId, workItemId = req.workItemId,
                    requestId = start.aliases.requestId))
            } else null
            var replay: JsonObject? = null
            var detailOnly = false
            val outcome = try {
                state.withPairedDevice(device) {
                    val previous = req.roundtripId?.trim()?.let { reports.read(it) }
                    if ("deliveryId" in fields && fields["deliveryId"] != previous?.deliveryId?.let(::JsonPrimitive)) {
                        throw ReportConflict()
                    }
                    if (returning && previous == null && "taskId" in fields) {
                        throw ReportConflict()
                    }
                    val eventId = if (returning && previous?.negotiated == true && (negotiated || "deliveryMode" in fields))
                        previous.returnEvent(fields, device.id) else null
                    if (previous?.negotiated == true) {
                        val start = previous.start
                        if (returning) {
                            if (start.aliases.roundtripId != req.roundtripId || device.id != start.executor || req.targetDeviceId != start.owner ||
                                req.targetConversationId != start.origin.conversationId) throw ReportConflict()
                            val stored = reports.result(previous) as? JsonObject
                            if (stored == null && previous.resultRef != null) throw ReportConflict()
                            if (stored != null) replay = if (!negotiated) stored else
                                reports.decorate(stored, start.taskId, device.id, "raw_result")
                        } else {
                            if (report != start.copy(aliases = start.aliases.copy(handoffId = null))) throw ReportConflict()
                            val packet = start.aliases.handoffId ?: throw ReportConflict()
                            // Reuse the live packet if available. After transport ACK, retain only a
                            // decodable receipt without re-enqueuing the original prompt.
                            val original = state.findDeviceById(start.executor)?.let { handoffStore.getForTarget(packet, it) }
                            val receipt = original ?: HandoffItem(
                                id = packet, host = req.host, summary = "", roundtripId = start.taskId,
                                sourceConversationId = start.origin.conversationId, sourceDeviceId = device.id,
                                sourceDeviceName = device.name, sourcePlatform = device.platform,
                                targetDeviceId = start.executor, createdAtMs = previous.createdAtMs,
                                expiresAtMs = previous.createdAtMs + HandoffStore.TTL_SECONDS * 1_000L,
                            )
                            replay = reports.decorate(json.encodeToJsonElement(receipt).jsonObject, start.taskId, device.id, "execute")
                        }
                        if (replay != null) return@withPairedDevice null
                    } else if (report != null && (previous != null ||
                        !call.acceptsStart(state, report, device, state.findDeviceById(report.executor)))) throw ReportConflict()
                    detailOnly = returning && previous?.detailOnly == true
                    val created = handoffStore.create(device, req, enqueue = !detailOnly) { item ->
                        item.roundtripId == null || state.crossDeviceTasks.handoff(
                            item, item.targetDeviceId?.let(state::findDeviceById)?.name ?: "目标设备",
                            report?.copy(aliases = report.aliases.copy(handoffId = item.id)), eventId,
                        )
                    }
                    if (created is HandoffCreateOutcome.Created && !detailOnly) {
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
                    }
            } catch (_: ReportConflict) {
                return@post call.respondError(409, "delivery_conflict")
            }
            replay?.let {
                DeliveryCounts.add("duplicate_suppressed")
                return@post call.respondGatewayJson(it.toString(), HttpStatusCode.Created)
            }

            when (outcome) {
                null -> return@post call.respondError(401, "unauthorized")
                is HandoffCreateOutcome.Created -> {
                    val createdItem = outcome.item
                    if (!detailOnly && state.pushConfigured) {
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
                    if (!detailOnly) state.sendToPairedDevices(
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
                        if (!call.wantsReports()) json.encodeToString(HandoffItem.serializer(), createdItem)
                        else reports.decorate(json.encodeToJsonElement(createdItem).jsonObject,
                            createdItem.roundtripId, device.id, if (returning) "raw_result" else "execute").toString(),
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
                if (!call.wantsReports()) json.encodeToString(HandoffListResponse.serializer(), list)
                else JsonObject(json.encodeToJsonElement(list).jsonObject + ("items" to JsonArray(list.items.map {
                    state.macMergeStore.reports.decorate(json.encodeToJsonElement(it).jsonObject, it.roundtripId,
                        device.id, if (it.kind == HandoffStore.KIND_RETURN_RESULT) "raw_result" else "execute")
                }))).toString(),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        delete("/v2/handoff/{id}") {
            val device = call.authenticateDevice() ?: return@delete
            val id = call.parameters["id"].orEmpty().trim()
            val deleted = if (id.isEmpty() || id.length > 128) null else handoffStore.deleteAndReturn(id, device) { item ->
                item.roundtripId?.let { task ->
                    if (item.kind == HandoffStore.KIND_CONTINUE) state.macMergeStore.acknowledgeRequest(task, item.id)
                    if (item.kind == HandoffStore.KIND_RETURN_RESULT) state.macMergeStore.acknowledgeReturn(task, item.id)
                }
            }
            if (deleted == null) {
                return@delete call.respondError(404, "handoff_not_found")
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

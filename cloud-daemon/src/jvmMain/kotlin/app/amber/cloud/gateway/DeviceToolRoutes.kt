package app.amber.cloud.gateway

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.runtime.ToolRiskPolicy
import io.ktor.server.request.receiveChannel
import kotlinx.coroutines.CancellationException
import io.ktor.server.response.respondText
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.patch
import io.ktor.server.routing.post
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put

@Serializable
private data class DeviceRenameRequest(
    val name: String? = null,
)

private val UUID_V4_REGEX = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
private val SAFE_INT_REGEX = Regex("^[1-9][0-9]{0,15}$")
private const val MAX_JSON_SAFE_INT = 9_007_199_254_740_991L
// Allow the three-key redelivery envelope around a full 64 KiB request. Legacy bodies keep their original limit.
private const val MAX_REDELIVERY_ENVELOPE_BYTES = 256
private val SHARED_PEER_TOOLS = setOf(
    "device_status", "device_clipboard_read", "device_clipboard_write", "device_media_search",
    "device_media_latest", "device_media_read", ToolRiskPolicy.BLOCK_RUN,
)
private val PEER_TOOLS_BY_PLATFORM = mapOf(
    "android" to SHARED_PEER_TOOLS + setOf(
        "device_wake", "android_virtual_screen_run", DeviceToolMailbox.LEGACY_SCREEN_SNAPSHOT_TOOL, DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL,
    ),
    "harmony" to SHARED_PEER_TOOLS,
    "ios" to SHARED_PEER_TOOLS + ToolRiskPolicy.P3_MINIAPP_TOOLS + setOf(
        "local_calendar_list", "local_reminders_list", DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL,
    ),
    "macos" to setOf(ToolRiskPolicy.BLOCK_RUN),
)
private val ALLOWED_PEER_REQUEST_KEYS = setOf("tool", "arguments", "waitSeconds", "conversationId")

// No free-form prompt, conversation, credentials, attachments or prefetched material.
@Serializable
data class AutonomyCall(val workKey: String, val callId: String, val tool: String, val url: String? = null) {
    val arguments get() = buildJsonObject { url?.let { put("url", it) } }

    fun valid() = workKey.matches(Regex("[0-9a-f]{64}")) && UUID_V4_REGEX.matches(callId) &&
        when (tool) {
            "device_status" -> url == null
            DeviceToolMailbox.VIDEO_WATCH_TOOL -> url != null &&
                Regex("""https://(youtu\.be/[a-zA-Z0-9_-]{11}|www\.bilibili\.com/video/BV[a-zA-Z0-9]{10})""").matches(url)
            else -> false
        }
}

/**
 * P3 device self-service & cross-device call endpoints:
 * - `GET /v2/devices/capabilities`
 * - `PUT /v2/devices/self/capabilities`
 * - `PATCH /v2/devices/{deviceId}` / `DELETE /v2/devices/{deviceId}`
 * - `GET /v2/devices/self/calls?wait=0..25`
 * - `POST /v2/devices/self/calls/{callId}/result`
 * - `POST /v2/devices/{targetDeviceId}/calls`
 * - `GET /v2/devices/calls/{callId}`
 * - `POST /v2/devices/{targetDeviceId}/autonomy-calls`
 * - `POST /v2/devices/calls/{callId}/cancel` (initiator of silent RPC only)
 * - `POST /v2/devices/screen-peek`
 *
 * Device identity is derived exclusively from the Bearer token.
 */
internal fun Application.configureDeviceToolRoutes(
    state: CloudGatewayState,
    mailbox: DeviceToolMailbox,
    onCapabilitiesAccepted: (DeviceCapabilitiesSnapshot) -> Unit = {},
) {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    val clientCallJson = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = true
    }

    suspend fun ApplicationCall.respondError(code: Int, error: String) {
        respondText(
            json.encodeToString(buildJsonObject { put("error", error) }),
            ContentType.Application.Json,
            HttpStatusCode.fromValue(code),
        )
    }

    suspend fun ApplicationCall.authenticateDevice(recordFeatures: Boolean = false, storeError: String? = null): PairedDevice? {
        val token = request.header(HttpHeaders.Authorization)
            ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }
            ?.substringAfter(' ')
            ?.trim()
        return when (val auth = state.authenticateBearer(token, if (recordFeatures) advertisedFeatures() else null)) {
            is CloudGatewayState.AuthResult.Authenticated -> auth.device
            is CloudGatewayState.AuthResult.Unauthorized -> {
                respondError(401, "unauthorized")
                null
            }
            is CloudGatewayState.AuthResult.CorruptedStore -> {
                respondError(500, storeError ?: auth.error)
                null
            }
        }
    }

    suspend fun ApplicationCall.reportProgress(id: String, isCall: Boolean) {
        val device = authenticateDevice() ?: return
        if (device.nodeRole == "viewer") return respondError(403, "executor_device_required")
        val update = try {
            val bytes = receiveChannel().readBoundedBody(32 * 1024) ?: return respondError(413, "progress_too_large")
            json.decodeFromString<TaskProgress>(bytes.decodeToString(throwOnInvalidSequence = true))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return respondError(400, "invalid_progress")
        }
        if (!update.valid()) return respondError(400, "invalid_progress")
        val snapshot = state.crossDeviceTasks.progress(device, id, isCall, update)
            ?: return respondError(404, "task_not_found")
        respondText(taskJson.encodeToString(snapshot), ContentType.Application.Json)
    }

    routing {
        post("/v2/devices/calls/{callId}/progress") {
            call.reportProgress(call.parameters["callId"].orEmpty(), true)
        }
        post("/v2/handoffs/{roundtripId}/progress") {
            call.reportProgress(call.parameters["roundtripId"].orEmpty(), false)
        }
        get("/v2/handoffs/{roundtripId}/status") {
            val device = call.authenticateDevice() ?: return@get
            val payload = state.crossDeviceTasks.payload(device, call.parameters["roundtripId"].orEmpty(),
                call = false, reports = call.wantsReports())
                ?: return@get call.respondError(404, "task_not_found")
            call.respondText(payload.toString(), ContentType.Application.Json)
        }
        get("/v2/cross-device/tasks/active") {
            val device = call.authenticateDevice() ?: return@get
            val tasks = state.crossDeviceTasks.list(device)
            call.respondText(buildJsonObject {
                put("items", if (!call.wantsReports()) taskJson.encodeToJsonElement(tasks) else JsonArray(tasks.map {
                    state.macMergeStore.reports.decorate(taskJson.encodeToJsonElement(it).jsonObject, it.taskId, device.id, "progress")
                }))
                put("serverTimeMs", mailbox.clockMs())
            }.toString(), ContentType.Application.Json)
        }

        get("/v2/devices/capabilities") {
            call.authenticateDevice(recordFeatures = true) ?: return@get
            if (state.collabDeliveryEnabled) call.response.headers.append(REPORT_FEATURE_HEADER,
                if (call.wantsReports()) COLLAB_FEATURES.joinToString(",") else COLLAB_DELIVERY)
            val includeAllPeerDirect = call.request.queryParameters["peerDirect"] == "1"
            val pairedList = runCatching { state.loadDevicesStrict() }
                .getOrElse { return@get call.respondError(500, "device_store_unavailable") }
            val pairedById = pairedList.associateBy { it.id }
            val snapshots = if (includeAllPeerDirect || call.wantsReports() || pairedList.any { it.features.isNotEmpty() }) {
                if (includeAllPeerDirect) call.response.headers.append("X-Amber-Peer-Direct", "1")
                val byDeviceId = mailbox.listCapabilities().associateBy { it.deviceId }
                pairedList.filter { includeAllPeerDirect || call.wantsReports() || it.features.isNotEmpty() || it.id in byDeviceId }.map { paired ->
                    val snap = byDeviceId[paired.id]
                    if (snap != null) {
                        snap.copy(
                            deviceName = paired.name,
                            platform = paired.platform,
                            accountBinding = null,
                            mailModelDestination = null,
                            lastReadAtMs = null,
                            lastErrorCategory = null,
                            peerDirect = paired.peerDirect.takeIf { includeAllPeerDirect },
                            pushReachable = state.isDevicePushReachable(paired),
                        )
                    } else {
                        DeviceCapabilitiesSnapshot(
                            deviceId = paired.id,
                            deviceName = paired.name,
                            platform = paired.platform,
                            protocol = DeviceToolMailbox.PROTOCOL_VERSION,
                            appVersion = "",
                            tools = emptyList(),
                            consent = emptyMap(),
                            peerDirect = paired.peerDirect.takeIf { includeAllPeerDirect },
                            live = false,
                            pushReachable = state.isDevicePushReachable(paired),
                            updatedAtMs = 0L,
                        )
                    }
                }
            } else {
                mailbox.listCapabilities().mapNotNull { snap ->
                    val paired = pairedById[snap.deviceId] ?: return@mapNotNull null
                    snap.copy(
                        accountBinding = null,
                        mailModelDestination = null,
                        lastReadAtMs = null,
                        lastErrorCategory = null,
                        pushReachable = state.isDevicePushReachable(paired),
                    )
                }
            }
            call.respondText(
                json.encodeToString(snapshots.map { it.copy(features = pairedById.getValue(it.deviceId).features) }),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        put("/v2/devices/self/capabilities") {
            val device = call.authenticateDevice() ?: return@put
            val raw = try {
                call.receiveChannel().readBoundedBody(32_768)?.decodeToString()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@put call.respondError(400, "invalid_capabilities_payload")
            } ?: return@put call.respondError(400, "capabilities_payload_too_large")
            val rawObject = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
                ?: return@put call.respondError(400, "invalid_capabilities_payload")
            val rawPeerDirect = rawObject["peerDirect"]
            if (rawPeerDirect != null && rawPeerDirect != JsonNull) {
                val pdObj = rawPeerDirect as? JsonObject
                    ?: return@put call.respondError(400, "invalid_peer_direct")
                if (pdObj.keys != setOf("v", "spkiSha256")) {
                    return@put call.respondError(400, "invalid_peer_direct")
                }
                val versionEl = pdObj["v"] as? JsonPrimitive
                val spkiEl = pdObj["spkiSha256"] as? JsonPrimitive
                if (versionEl == null || versionEl.isString || versionEl.content != "1" ||
                    spkiEl == null || !spkiEl.isString || !PeerDirectIdentityInfo.isValidSpkiSha256(spkiEl.content)
                ) {
                    return@put call.respondError(400, "invalid_peer_direct")
                }
            }
            val request = runCatching { json.decodeFromString<DeviceCapabilitiesRequest>(raw) }.getOrElse {
                return@put call.respondError(400, "invalid_capabilities_payload")
            }
            when (val outcome = state.applyDeviceCapabilities(device,
                request.copy(features = request.features ?: call.advertisedFeatures()), mailbox)) {
                is CloudGatewayState.CapabilitiesApplyOutcome.Accepted -> {
                    val snapshot = outcome.snapshot
                    onCapabilitiesAccepted(snapshot)
                    state.publishDevicePresence(snapshot)
                    state.recordAudit(
                        "device-capabilities-put",
                        mapOf(
                            "device" to device.id,
                            "platform" to snapshot.platform,
                            "toolCount" to snapshot.tools.size.toString(),
                        ),
                    )
                    call.respondText(
                        json.encodeToString(snapshot),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                is CloudGatewayState.CapabilitiesApplyOutcome.Invalid -> {
                    call.respondError(400, outcome.error)
                }
                is CloudGatewayState.CapabilitiesApplyOutcome.Conflict -> {
                    call.respondError(409, outcome.error)
                }
                CloudGatewayState.CapabilitiesApplyOutcome.Unauthorized -> {
                    call.respondError(401, "unauthorized")
                }
                CloudGatewayState.CapabilitiesApplyOutcome.StoreUnavailable -> {
                    call.respondError(500, "device_store_unavailable")
                }
            }
        }

        patch("/v2/devices/{deviceId}") {
            val actor = call.authenticateDevice() ?: return@patch
            val targetDeviceId = call.parameters["deviceId"].orEmpty().trim()
            val raw = try {
                call.receiveChannel().readBoundedBody(4_096)?.decodeToString()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@patch call.respondError(400, "invalid_device_name")
            } ?: return@patch call.respondError(400, "invalid_device_name")
            val request = runCatching { json.decodeFromString<DeviceRenameRequest>(raw) }.getOrElse {
                return@patch call.respondError(400, "invalid_device_name")
            }
            when (val outcome = state.renameDevice(actor, targetDeviceId, request.name, mailbox)) {
                is CloudGatewayState.RenameDeviceOutcome.Renamed -> {
                    outcome.snapshot?.let { snapshot ->
                        state.publishDevicePresence(snapshot)
                    }
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("ok", true)
                                put("deviceId", outcome.device.id)
                                put("name", outcome.device.name)
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                CloudGatewayState.RenameDeviceOutcome.InvalidName -> {
                    call.respondError(400, "invalid_device_name")
                }
                CloudGatewayState.RenameDeviceOutcome.Unauthorized -> {
                    call.respondError(401, "unauthorized")
                }
                CloudGatewayState.RenameDeviceOutcome.NotFound -> {
                    call.respondError(404, "device_not_found")
                }
                CloudGatewayState.RenameDeviceOutcome.StoreUnavailable -> {
                    call.respondError(500, "device_store_unavailable")
                }
            }
        }

        delete("/v2/devices/{deviceId}") {
            val actor = call.authenticateDevice(storeError = "device_store_unavailable") ?: return@delete
            val id = call.parameters["deviceId"].orEmpty().trim()
            when (state.removeDevice(actor, id)) {
                CloudGatewayState.RemoveDeviceOutcome.Removed -> call.respondText(
                    buildJsonObject {
                        put("ok", true)
                        put("deviceId", id)
                        put("removed", true)
                    }.toString(),
                    ContentType.Application.Json,
                    HttpStatusCode.OK,
                )
                CloudGatewayState.RemoveDeviceOutcome.InvalidId -> call.respondError(400, "invalid_device_id")
                CloudGatewayState.RemoveDeviceOutcome.CannotRemoveSelf -> call.respondError(400, "cannot_remove_self")
                CloudGatewayState.RemoveDeviceOutcome.Unauthorized -> call.respondError(401, "unauthorized")
                CloudGatewayState.RemoveDeviceOutcome.NotFound -> call.respondError(404, "device_not_found")
                CloudGatewayState.RemoveDeviceOutcome.StoreUnavailable -> call.respondError(500, "device_store_unavailable")
            }
        }

        get("/v2/devices/self/calls") {
            val device = call.authenticateDevice() ?: return@get
            val waitRaw = call.request.queryParameters["wait"]
            val waitSeconds = if (waitRaw == null) {
                0
            } else {
                waitRaw.toIntOrNull()?.takeIf { it in 0..DeviceToolMailbox.MAX_LONG_POLL_SECONDS }
                    ?: return@get call.respondError(400, "invalid_wait")
            }
            val calls = mailbox.pollCalls(device, waitSeconds)
            call.respondText(
                if (!call.wantsReports()) json.encodeToString(calls) else JsonArray(calls.map {
                    state.macMergeStore.reports.decorate(json.encodeToJsonElement(it).jsonObject, it.callId, device.id, "execute")
                }).toString(),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/devices/self/calls/{callId}/result") {
            val device = call.authenticateDevice() ?: return@post
            val callId = call.parameters["callId"].orEmpty().trim()
            val bodyText = try {
                call.receiveChannel().readBoundedBody(DeviceToolMailbox.MAX_RESULT_PAYLOAD_BYTES)?.decodeToString()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_result_payload")
            } ?: return@post call.respondError(400, "result_payload_too_large")
            val fields = runCatching { json.parseToJsonElement(bodyText) as? JsonObject }.getOrNull()
                ?: return@post call.respondError(400, "invalid_result_payload")
            if (call.rejectUnsupported(state, device.id, "result", fields, callId)) return@post
            val req = runCatching { json.decodeFromJsonElement<DeviceCallResultRequest>(fields) }.getOrNull()
                ?: return@post call.respondError(400, "invalid_result_payload")
            val eventId = try {
                if (req.status == "accepted" || !call.wantsReports()) null else
                    state.macMergeStore.reports.read(callId)?.takeIf { it.negotiated }?.returnEvent(fields, device.id)
            } catch (_: ReportConflict) {
                return@post call.respondError(409, "delivery_conflict")
            }
            when (val outcome = mailbox.submitResult(device, callId, req, eventId)) {
                is DeviceCallSubmitOutcome.Accepted -> {
                    state.recordAudit(
                        "device-call-result",
                        mapOf(
                            "device" to device.id,
                            "callId" to callId,
                            "status" to outcome.status,
                            "replayed" to outcome.replayed.toString(),
                        ),
                    )
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("ok", true)
                                put("replayed", outcome.replayed)
                                put("status", outcome.status)
                            }
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                DeviceCallSubmitOutcome.Cancelled -> call.respondError(409, "call_cancelled")
                DeviceCallSubmitOutcome.Expired -> call.respondError(410, "call_expired")
                DeviceCallSubmitOutcome.NotFound -> call.respondError(404, "call_not_found")
                is DeviceCallSubmitOutcome.Invalid -> call.respondError(400, outcome.reason)
            }
        }

        // Dedicated route so an older server cannot ignore an unfamiliar claim field and execute anyway.
        post("/v2/devices/{targetDeviceId}/autonomy-calls") {
            val requester = call.authenticateDevice() ?: return@post
            val target = call.parameters["targetDeviceId"].orEmpty()
            val bytes = call.receiveChannel().readBoundedBody(1024)
                ?: return@post call.respondError(413, "call_payload_too_large")
            val request = runCatching { Json.decodeFromString<AutonomyCall>(bytes.decodeToString(throwOnInvalidSequence = true)) }
                .getOrNull()?.takeIf { it.valid() } ?: return@post call.respondError(400, "invalid_autonomy_call")
            val paired = runCatching { state.loadDevicesStrict() }
                .getOrElse { return@post call.respondError(500, "device_store_unavailable") }
            if (target == requester.id || requester.nodeRole == "viewer" || paired.none { it.id == target && it.nodeRole != "viewer" }) {
                return@post call.respondError(403, "executor_device_required")
            }
            val response = mailbox.invokeFromClient(requester, target, request.tool, request.arguments, 0,
                pairedDevices = paired, autonomy = request)
            if (response.callId.isEmpty()) {
                return@post call.respondError(409, response.error?.code ?: "not_admitted")
            }
            state.recordAudit("autonomy-call", mapOf("requester" to requester.id, "target" to target,
                "tool" to request.tool, "callId" to response.callId))
            call.respondText(clientCallJson.encodeToString(response), ContentType.Application.Json)
        }

        // §2.1 Client-initiated cross-device tool call.
        post("/v2/devices/{targetDeviceId}/calls") {
            val requester = call.authenticateDevice() ?: return@post
            val targetDeviceId = call.parameters["targetDeviceId"].orEmpty().trim()
            if (targetDeviceId.isEmpty() || targetDeviceId.length > 128 || targetDeviceId.any(Char::isISOControl)) {
                return@post call.respondError(400, "invalid_device_id")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(DeviceToolMailbox.MAX_CLIENT_CALL_BODY_BYTES + MAX_REDELIVERY_ENVELOPE_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_call_request")
            } ?: return@post call.respondError(413, "call_payload_too_large")

            val body = runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
                ?: return@post call.respondError(400, "invalid_call_request")

            if (call.rejectUnsupported(state, requester.id, "start", body)) return@post
            val hasRedeliveryKeys = "invocationId" in body || "deadlineAt" in body || "peerRequest" in body
            val hasTopLevelTool = "tool" in body
            if (hasRedeliveryKeys && hasTopLevelTool) {
                return@post call.respondError(400, "invalid_call_request")
            }

            val invocationId: String?
            val deadlineAtMs: Long?
            val requestObject: JsonObject
            if (hasRedeliveryKeys) {
                if (body.keys != setOf("invocationId", "deadlineAt", "peerRequest")) {
                    return@post call.respondError(400, "invalid_call_request")
                }
                val invEl = body["invocationId"] as? JsonPrimitive
                val parsedInvId = invEl?.takeIf { it.isString }?.content
                if (parsedInvId == null || !UUID_V4_REGEX.matches(parsedInvId)) {
                    return@post call.respondError(400, "invalid_invocation_id")
                }
                val deadlineEl = body["deadlineAt"] as? JsonPrimitive
                val parsedDeadline = deadlineEl
                    ?.takeUnless { it.isString }
                    ?.content
                    ?.takeIf { SAFE_INT_REGEX.matches(it) }
                    ?.toLongOrNull()
                    ?.takeIf { it in 1L..MAX_JSON_SAFE_INT }
                    ?: return@post call.respondError(400, "invalid_deadline_at")
                val peerReqObj = body["peerRequest"] as? JsonObject
                    ?: return@post call.respondError(400, "invalid_call_request")
                if (peerReqObj.toString().toByteArray(Charsets.UTF_8).size > DeviceToolMailbox.MAX_CLIENT_CALL_BODY_BYTES) {
                    return@post call.respondError(413, "call_payload_too_large")
                }
                if (peerReqObj.keys.any { it !in ALLOWED_PEER_REQUEST_KEYS } ||
                    peerReqObj["arguments"] !is JsonObject || (peerReqObj["waitSeconds"] ?: JsonNull) == JsonNull ||
                    peerReqObj["conversationId"] == JsonPrimitive("")
                ) {
                    return@post call.respondError(400, "invalid_call_request")
                }
                invocationId = parsedInvId
                deadlineAtMs = parsedDeadline
                requestObject = peerReqObj
            } else {
                if (raw.toByteArray(Charsets.UTF_8).size > DeviceToolMailbox.MAX_CLIENT_CALL_BODY_BYTES) {
                    return@post call.respondError(413, "call_payload_too_large")
                }
                invocationId = null
                deadlineAtMs = null
                requestObject = body
            }

            val tool = (requestObject["tool"] as? JsonPrimitive)
                ?.takeIf { it.isString }
                ?.content
                ?.trim()
                ?.takeIf { it.isNotEmpty() && it.length <= 128 && it.none(Char::isISOControl) }
                ?: return@post call.respondError(400, "invalid_tool")

            val arguments = when (val argEl = requestObject["arguments"]) {
                null, JsonNull -> JsonObject(emptyMap())
                is JsonObject -> argEl
                else -> return@post call.respondError(400, "invalid_arguments")
            }

            val waitSeconds = when (val waitEl = requestObject["waitSeconds"]) {
                null, JsonNull -> 0
                is JsonPrimitive -> waitEl.takeUnless { it.isString }?.intOrNull
                    ?.takeIf { it in 0..DeviceToolMailbox.MAX_LONG_POLL_SECONDS }
                    ?: return@post call.respondError(400, "invalid_wait_seconds")
                else -> return@post call.respondError(400, "invalid_wait_seconds")
            }

            val conversationId = when (val convEl = requestObject["conversationId"]) {
                null, JsonNull -> null
                is JsonPrimitive -> {
                    val id = convEl.takeIf { it.isString }?.content?.trim()
                        ?: return@post call.respondError(400, "invalid_conversation_id")
                    if (id.length > 128 || id.any(Char::isISOControl)) {
                        return@post call.respondError(400, "invalid_conversation_id")
                    }
                    id.takeIf { it.isNotEmpty() }
                }
                else -> return@post call.respondError(400, "invalid_conversation_id")
            }

            val pairedDevices = runCatching { state.loadDevicesStrict() }
                .getOrElse { return@post call.respondError(500, "device_store_unavailable") }

            if (hasRedeliveryKeys) {
                val target = pairedDevices.firstOrNull { it.id == targetDeviceId }
                if (target != null && tool !in PEER_TOOLS_BY_PLATFORM[target.platform.lowercase()].orEmpty()) {
                    return@post call.respondError(400, "invalid_tool")
                }
            }
            if ("deliveryMode" in requestObject && (!call.wantsReports() || "taskId" !in requestObject)) {
                return@post call.respondError(409, "delivery_not_negotiated")
            }
            val report = if (call.wantsReports() && "taskId" in requestObject) {
                val start = runCatching { gatewayJson.decodeFromJsonElement<ReportStart>(requestObject) }.getOrNull()
                    ?: return@post call.respondError(400, "invalid_delivery")
                if (tool != "mac_run_task" || !start.valid(requester.id, targetDeviceId, conversationId) ||
                    start.taskId.length > 128 || '/' in start.taskId || hasRedeliveryKeys) {
                    return@post call.respondError(400, "invalid_delivery")
                }
                val previous = state.macMergeStore.reports.read(start.taskId)
                if ("deliveryId" in requestObject && requestObject["deliveryId"] != previous?.deliveryId?.let(::JsonPrimitive)) {
                    return@post call.respondError(409, "delivery_conflict")
                }
                if (previous == null && !call.acceptsStart(state, start, requester, pairedDevices.find { it.id == targetDeviceId })) {
                    return@post call.respondError(409, "delivery_disabled")
                }
                start.copy(aliases = ReportAliases(callId = start.taskId, requestId = start.aliases.requestId))
            } else null
            val response = try {
                mailbox.invokeFromClient(
                    requester = requester,
                    targetDeviceId = targetDeviceId,
                    tool = tool,
                    arguments = arguments,
                    waitSeconds = waitSeconds,
                    conversationId = conversationId,
                    pairedDevices = pairedDevices,
                    invocationId = invocationId,
                    deadlineAtMs = deadlineAtMs,
                    report = report,
                )
            } catch (_: ReportConflict) {
                return@post call.respondError(409, "delivery_conflict")
            }
            if (response.callId.isNotEmpty()) {
                state.recordAudit(
                    "device-client-call",
                    mapOf(
                        "requester" to requester.id,
                        "target" to targetDeviceId,
                        "tool" to tool,
                        "callId" to response.callId,
                        "status" to response.status,
                    ),
                )
            }
            val payload = if (response.originToolOnly == true) null else
                state.crossDeviceTasks.payload(requester, response.callId, call = true, reports = call.wantsReports())
            val reply = payload ?: run {
                val row = report?.takeIf { it.taskId == response.callId }?.let { state.macMergeStore.reports.read(it.taskId) }
                val safe = if (row?.detailOnly == true) response.copy(result = null, error = null) else response
                val item = clientCallJson.encodeToJsonElement(safe).jsonObject
                if (row == null) item else JsonObject(row.envelope() + item)
            }
            call.respondText(reply.toString(), ContentType.Application.Json, HttpStatusCode.OK)
        }

        // §2.1 Initiator-only poll for a previously started client device call.
        get("/v2/devices/calls/{callId}") {
            val requester = call.authenticateDevice() ?: return@get
            val callId = call.parameters["callId"].orEmpty().trim()
            val response = mailbox.getClientCall(requester, callId)
                ?: return@get call.respondError(404, "call_not_found")
            call.respondText(
                (if (response.originToolOnly == true) null else
                    state.crossDeviceTasks.payload(requester, response.callId, call = true, reports = call.wantsReports()))?.toString()
                    ?: clientCallJson.encodeToString(ClientDeviceCallResponse.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/devices/calls/{callId}/cancel") {
            val requester = call.authenticateDevice() ?: return@post
            val callId = call.parameters["callId"].orEmpty().trim()
            val response = mailbox.cancelClientSilentCall(requester, callId)
                ?: return@post call.respondError(404, "call_not_found")
            call.respondText(clientCallJson.encodeToString(response), ContentType.Application.Json, HttpStatusCode.OK)
        }

        // §2.2 Remote Screen Peek: invoke `screen.snapshot` (or legacy Android virtual screen) on any live capable device.
        post("/v2/devices/screen-peek") {
            val requester = call.authenticateDevice() ?: return@post
            val raw = try {
                call.receiveChannel().readBoundedBody(4_096)?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            } ?: return@post call.respondError(400, "invalid_screen_peek_request")
            val body = if (raw.isEmpty()) JsonObject(emptyMap()) else
                runCatching { json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
                    ?: return@post call.respondError(400, "invalid_screen_peek_request")
            if (body.keys.any { it != "deviceId" && it != "maxEdgePx" && it != "uploadToRelay" }) {
                return@post call.respondError(400, "invalid_screen_peek_request")
            }
            val requestedDeviceId = body["deviceId"]?.let {
                (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content?.trim()
                    ?.takeIf { id -> id.isNotEmpty() && id.length <= 128 && id.none(Char::isISOControl) }
                    ?: return@post call.respondError(400, "invalid_device_id")
            }
            val maxEdgePx = body["maxEdgePx"]?.let {
                (it as? JsonPrimitive)?.takeUnless { value -> value.isString }?.intOrNull?.takeIf { edge -> edge in 256..2048 }
                    ?: return@post call.respondError(400, "invalid_max_edge_px")
            } ?: 1280
            val uploadToRelay = body["uploadToRelay"]?.let {
                (it as? JsonPrimitive)?.takeUnless { value -> value.isString }?.booleanOrNull
                    ?: return@post call.respondError(400, "invalid_upload_to_relay")
            } ?: false

            val paired = runCatching { state.loadDevicesStrict().associateBy { it.id } }
                .getOrElse { return@post call.respondError(500, "device_store_unavailable") }
            val legacyTool = DeviceToolMailbox.LEGACY_SCREEN_SNAPSHOT_TOOL
            val screenTool = DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL
            val candidates = mailbox.listCapabilities()
                .filter { it.deviceId in paired && it.live && (requestedDeviceId == null || it.deviceId == requestedDeviceId) }
            val legacyTarget = candidates.firstOrNull {
                it.platform == "android" && legacyTool in it.tools && it.consent["virtualScreen"] == true &&
                    ("uploadToRelay" !in body || screenTool !in it.tools)
            }
            val screenTargets = candidates.filter {
                screenTool in it.tools && DeviceToolMailbox.isToolConsentSatisfied(screenTool, it.consent)
            }
            val screenTarget = screenTargets.firstOrNull { it.deviceId != requester.id } ?: screenTargets.firstOrNull()
            // Existing clients omitted the flag and selected the first authorized Android virtual screen.
            val useLegacyTool = legacyTarget != null && ("uploadToRelay" !in body || screenTarget == null)
            val target = if (useLegacyTool) legacyTarget else screenTarget

            if (target == null) {
                val deniedCandidates = candidates.filter {
                    (screenTool in it.tools && !DeviceToolMailbox.isToolConsentSatisfied(screenTool, it.consent)) ||
                        (it.platform == "android" && legacyTool in it.tools && it.consent["virtualScreen"] != true)
                }
                val deniedTarget = deniedCandidates.firstOrNull { it.deviceId != requester.id } ?: deniedCandidates.firstOrNull()
                if (deniedTarget != null) {
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("status", "device_denied")
                                put("code", "device_denied")
                                put("deviceId", deniedTarget.deviceId)
                                put("deviceName", deniedTarget.deviceName)
                                put("message", "目标设备未开启看屏授权开关")
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                    return@post
                }
                call.respondText(
                    json.encodeToString(
                        buildJsonObject {
                            put("status", "offline")
                            put("message", "当前没有在线且支持看屏的设备")
                        },
                    ),
                    ContentType.Application.Json,
                    HttpStatusCode.OK,
                )
                return@post
            }

            val invokeTool = if (useLegacyTool) legacyTool else screenTool
            // Legacy Android uploads to a broadcast relay. Keep that executor on the private inline path.
            val uploadOnTarget = uploadToRelay && !useLegacyTool
            val invokeArgs = buildJsonObject {
                put("uploadToRelay", uploadOnTarget)
                put("maxEdgePx", maxEdgePx)
                if (uploadOnTarget) {
                    put("targetDeviceId", requester.id)
                }
            }
            when (val outcome = mailbox.invoke(deviceId = target.deviceId, tool = invokeTool, args = invokeArgs, timeoutMs = 20_000L)) {
                is DeviceInvokeOutcome.Completed -> {
                    state.recordAudit("remote-screen-peek", mapOf("requester" to requester.id, "target" to target.deviceId, "status" to outcome.status))
                    val resultObj = outcome.result as? JsonObject
                    if (outcome.status != "ok") {
                        val errMsg = (resultObj?.get("message") as? JsonPrimitive)?.takeIf { it.isString }?.content
                            ?: (resultObj?.get("error") as? JsonPrimitive)?.takeIf { it.isString }?.content
                            ?: "远端截图未成功"
                        call.respondText(
                            json.encodeToString(
                                buildJsonObject {
                                    put("status", "error")
                                    put("deviceId", target.deviceId)
                                    put("deviceName", target.deviceName)
                                    put("message", errMsg)
                                },
                            ),
                            ContentType.Application.Json,
                            HttpStatusCode.OK,
                        )
                        return@post
                    }
                    val returnedRelayId = (resultObj?.get("relayId") as? JsonPrimitive)
                        ?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 }
                    val allowedImageMimes = setOf("image/jpeg", "image/png", "image/webp")
                    val existingRelay = returnedRelayId?.let { state.relayStore.getMetadata(it, requester) }
                        ?.takeIf {
                            it.sourceDeviceId == target.deviceId && it.targetDeviceId == requester.id &&
                                it.kind == "image" && it.mimeType in allowedImageMimes
                        }
                    if (existingRelay != null) {
                        call.respondText(
                            json.encodeToString(
                                buildJsonObject {
                                    put("status", "ok")
                                    put("deviceId", target.deviceId)
                                    put("deviceName", target.deviceName)
                                    put("mimeType", existingRelay.mimeType)
                                    put("relayId", existingRelay.id)
                                },
                            ),
                            ContentType.Application.Json,
                            HttpStatusCode.OK,
                        )
                        return@post
                    }

                    val mimeType = (resultObj?.get("mimeType") as? JsonPrimitive)
                        ?.takeIf { it.isString && it.content in allowedImageMimes }?.content
                    val dataBase64 = (resultObj?.get("dataBase64") as? JsonPrimitive)
                        ?.takeIf { it.isString }?.content
                    val sender = state.findDeviceById(target.deviceId)
                    val relay = if (mimeType != null && dataBase64 != null && sender != null &&
                        state.findDeviceById(requester.id) != null) {
                        state.relayStore.create(sender, RelayItemCreateRequest(
                            kind = "image", mimeType = mimeType, targetDeviceId = requester.id, dataBase64 = dataBase64,
                        )) as? RelayCreateOutcome.Created
                    } else null
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("status", if (relay == null) "error" else "ok")
                                put("deviceId", target.deviceId)
                                put("deviceName", target.deviceName)
                                if (relay != null) {
                                    put("mimeType", relay.metadata.mimeType)
                                    put("relayId", relay.metadata.id)
                                } else put("message", "无法传送私密截图，请重试")
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
                is DeviceInvokeOutcome.Error -> {
                    val status = when (outcome.code) {
                        "device_offline" -> "offline"
                        "device_denied" -> "device_denied"
                        else -> "error"
                    }
                    call.respondText(
                        json.encodeToString(
                            buildJsonObject {
                                put("status", status)
                                put("code", outcome.code)
                                put("deviceId", target.deviceId)
                                put("deviceName", target.deviceName)
                                put("message", outcome.message)
                            },
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
            }
        }
    }
}

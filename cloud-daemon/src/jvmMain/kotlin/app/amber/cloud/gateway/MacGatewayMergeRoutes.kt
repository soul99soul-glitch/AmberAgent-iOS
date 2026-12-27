package app.amber.cloud.gateway

import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.security.CredentialRedactor
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.request.receiveChannel
import io.ktor.server.response.respondText
import io.ktor.server.routing.post
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.security.SecureRandom
import java.util.ArrayDeque
import java.util.Base64

@Serializable
data class LanTicketIssueRequest(
    val scope: String = "",
    val sizeBytes: Long? = null,
    val mimeType: String? = null,
    val filename: String? = null,
)

@Serializable
data class LanTicketIssueResponse(
    val ticketId: String,
    val secret: String,
    val expiresAtMs: Long,
    val lanAccel: LanAccelConfig,
)

/**
 * Phase 2 Section C (Mac Gateway Merge) endpoints:
 * - `POST /v2/devices/self/approvals`
 * - `PUT /v2/devices/self/tasks-snapshot`
 * - `POST /v2/devices/self/external-sessions`
 * - `POST /v2/devices/{targetDeviceId}/lan-ticket`
 */
internal fun Application.configureMacGatewayMergeRoutes(
    state: CloudGatewayState,
) {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    val secureRandom = SecureRandom()
    val lanRateLock = Any()
    val lanRateWindowByRequester = LinkedHashMap<String, ArrayDeque<Long>>()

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
        post("/v2/devices/self/approvals") {
            val device = call.authenticateDevice() ?: return@post
            if (device.nodeRole == "viewer") {
                return@post call.respondError(403, "executor_device_required")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(MacGatewayMergeStore.MAX_APPROVAL_BODY_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_approval_payload")
            } ?: return@post call.respondError(413, "approval_payload_too_large")

            val req = try {
                json.decodeFromString<DeviceApprovalReportRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_approval_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_approval_payload")
            }

            val result = state.withPairedDevice(device) {
                state.crossDeviceTasks.reportApproval(device, req)
            } ?: return@post call.respondError(401, "unauthorized")
            result.fold(
                onSuccess = { stored ->
                    val pendingItem = stored.toPendingApprovalItem()
                    state.recordAudit(
                        "device-approval-report",
                        mapOf(
                            "device" to device.id,
                            "approvalId" to stored.id,
                            "riskLevel" to stored.riskLevel,
                            "kind" to stored.kind,
                        ),
                    )
                    if (stored.status == MacGatewayMergeStore.STATUS_PENDING) {
                        state.publishApprovalCreated(pendingItem)
                        state.sendToPairedDevices(
                            failureAudit = "approval-push-failed",
                            urgent = true,
                            filterDevice = { it.id != device.id },
                        ) { target ->
                            state.buildUnifiedApprovalPushPayload(target, pendingItem)
                        }
                    }
                    call.respondText(
                        json.encodeToString(
                            DeviceApprovalReportResponse.serializer(),
                            DeviceApprovalReportResponse(
                                id = stored.id,
                                status = stored.status,
                                createdAtMs = stored.createdAtMs,
                            ),
                        ),
                        ContentType.Application.Json,
                        HttpStatusCode.Created,
                    )
                },
                onFailure = { err ->
                    val statusCode = when (err.message) {
                        "approval_id_conflict" -> 409
                        "task_not_found" -> 404
                        else -> 400
                    }
                    call.respondError(statusCode, err.message ?: "invalid_approval_payload")
                },
            )
        }

        put("/v2/devices/self/tasks-snapshot") {
            val device = call.authenticateDevice() ?: return@put
            if (device.platform != "macos" || device.nodeRole == "viewer") {
                return@put call.respondError(403, "executor_device_required")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(MacGatewayMergeStore.MAX_TASKS_SNAPSHOT_BODY_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@put call.respondError(400, "invalid_tasks_snapshot_payload")
            } ?: return@put call.respondError(413, "tasks_snapshot_payload_too_large")

            val req = try {
                json.decodeFromString<DeviceTasksSnapshotRequest>(raw)
            } catch (_: SerializationException) {
                return@put call.respondError(400, "invalid_tasks_snapshot_payload")
            } catch (_: IllegalArgumentException) {
                return@put call.respondError(400, "invalid_tasks_snapshot_payload")
            }

            val nowMs = (state.clockEpochSeconds() * 1_000.0).toLong()
            val updatedAtMs = state.macMergeStore.saveTasksSnapshot(device, req, nowMs)
            state.recordAudit(
                "device-tasks-snapshot",
                mapOf(
                    "device" to device.id,
                    "schedules" to req.schedules.size.toString(),
                    "runs" to req.runs.size.toString(),
                ),
            )
            call.respondText(
                json.encodeToString(
                    DeviceTasksSnapshotResponse.serializer(),
                    DeviceTasksSnapshotResponse(accepted = true, updatedAtMs = updatedAtMs),
                ),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/devices/self/external-sessions") {
            val device = call.authenticateDevice() ?: return@post
            if (device.platform != "macos" || device.nodeRole == "viewer") {
                return@post call.respondError(403, "executor_device_required")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(MacGatewayMergeStore.MAX_EXTERNAL_SESSIONS_BODY_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_external_sessions_payload")
            } ?: return@post call.respondError(413, "external_sessions_payload_too_large")

            val req = try {
                json.decodeFromString<DeviceExternalSessionsRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_external_sessions_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_external_sessions_payload")
            }

            val nowMs = (state.clockEpochSeconds() * 1_000.0).toLong()
            val count = state.macMergeStore.replaceExternalSessions(device, req.sessions, nowMs)
            state.recordAudit(
                "device-external-sessions",
                mapOf("device" to device.id, "count" to count.toString()),
            )
            call.respondText(
                json.encodeToString(
                    DeviceExternalSessionsResponse.serializer(),
                    DeviceExternalSessionsResponse(accepted = true, count = count),
                ),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/devices/{targetDeviceId}/lan-ticket") {
            val requester = call.authenticateDevice() ?: return@post
            val targetDeviceId = call.parameters["targetDeviceId"].orEmpty().trim()
            if (targetDeviceId.isEmpty() || targetDeviceId.length > 128 || targetDeviceId.any(Char::isISOControl)) {
                return@post call.respondError(400, "invalid_device_id")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(4_096)?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_lan_ticket_request")
            } ?: return@post call.respondError(413, "lan_ticket_payload_too_large")

            val req = try {
                json.decodeFromString<LanTicketIssueRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_lan_ticket_request")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_lan_ticket_request")
            }

            val scope = req.scope.trim().lowercase()
            if (scope !in ALLOWED_LAN_TICKET_SCOPES) {
                return@post call.respondError(400, "invalid_lan_ticket_scope")
            }
            val sizeBytes = req.sizeBytes
            if (sizeBytes != null && (sizeBytes < 0L || sizeBytes > MAX_LAN_TRANSFER_BYTES)) {
                return@post call.respondError(400, "invalid_size_bytes")
            }
            val mimeType = req.mimeType?.trim()?.takeIf { it.isNotEmpty() }
            if (mimeType != null && !RelayStore.isValidMimeType(mimeType)) {
                return@post call.respondError(400, "invalid_mime_type")
            }
            val filename = req.filename?.let { CredentialRedactor.redact(it) }
                ?.replace('\r', ' ')
                ?.replace('\n', ' ')
                ?.trim()
                ?.take(200)
                ?.takeIf { it.isNotEmpty() }

            val nowMs = (state.clockEpochSeconds() * 1_000.0).toLong()
            val allowed = synchronized(lanRateLock) {
                lanRateWindowByRequester.values.removeAll { window ->
                    window.isEmpty() || nowMs - window.last() >= LAN_TICKET_RATE_WINDOW_MS
                }
                val window = lanRateWindowByRequester.getOrPut(requester.id) { ArrayDeque() }
                while (window.isNotEmpty() && nowMs - window.first() >= LAN_TICKET_RATE_WINDOW_MS) {
                    window.removeFirst()
                }
                if (window.size >= MAX_LAN_TICKETS_PER_MINUTE) {
                    false
                } else {
                    window.addLast(nowMs)
                    true
                }
            }
            if (!allowed) {
                return@post call.respondError(429, "rate_limited")
            }

            val pairedDevices = runCatching { state.loadDevicesStrict() }
                .getOrElse { return@post call.respondError(500, "device_store_unavailable") }
            if (pairedDevices.none { it.id == targetDeviceId }) {
                return@post call.respondError(404, "device_not_found")
            }
            val caps = state.deviceToolMailbox.capabilitiesOf(targetDeviceId)
                ?: return@post call.respondError(409, "device_offline")
            if (!state.deviceToolMailbox.hasSseConnection(targetDeviceId)) {
                return@post call.respondError(409, "device_offline")
            }
            val lanAccel = caps.lanAccel?.takeIf {
                it.enabled && it.addresses.isNotEmpty() && it.port in 1..65535 && it.spkiFingerprint.isNotBlank()
            } ?: return@post call.respondError(409, "lan_accel_unavailable")

            if (scope == "screen_peek") {
                val hasScreenTool = DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL in caps.tools &&
                    DeviceToolMailbox.isToolConsentSatisfied(DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL, caps.consent)
                if (!hasScreenTool) {
                    return@post call.respondError(403, "device_denied")
                }
            }

            val ticketIdBytes = ByteArray(12).also { secureRandom.nextBytes(it) }
            val ticketId = "lan_" + ticketIdBytes.joinToString("") { "%02x".format(it) }
            val secretBytes = ByteArray(32).also { secureRandom.nextBytes(it) }
            val secret = Base64.getUrlEncoder().withoutPadding().encodeToString(secretBytes)
            val secretHash = CloudGatewayState.sha256Hex(secret)
            val expiresAtMs = nowMs + LAN_TICKET_TTL_MS

            // Synchronously notify target device via SSE before returning the ticket to the requester.
            state.eventBus.publish(
                type = CrossDeviceEventBus.EVENT_LAN_TICKET_ISSUED,
                payload = buildJsonObject {
                    put("ticketId", ticketId)
                    put("secretHash", secretHash)
                    put("requesterDeviceId", requester.id)
                    put("scope", scope)
                    put("expiresAtMs", expiresAtMs)
                    filename?.let { put("filename", it) }
                    mimeType?.let { put("mimeType", it) }
                    sizeBytes?.let { put("sizeBytes", it) }
                },
                targetDeviceId = targetDeviceId,
                eventId = "lan_ticket_issued:$ticketId",
                occurredAtMs = nowMs,
            )

            state.recordAudit(
                "lan-ticket-issue",
                mapOf(
                    "requester" to requester.id,
                    "target" to targetDeviceId,
                    "scope" to scope,
                    "ticketId" to ticketId,
                ),
            )

            call.respondText(
                json.encodeToString(
                    LanTicketIssueResponse.serializer(),
                    LanTicketIssueResponse(
                        ticketId = ticketId,
                        secret = secret,
                        expiresAtMs = expiresAtMs,
                        lanAccel = lanAccel,
                    ),
                ),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

private val ALLOWED_LAN_TICKET_SCOPES = setOf("file_upload", "file_download", "screen_peek")
private const val LAN_TICKET_TTL_MS = 60_000L
private const val LAN_TICKET_RATE_WINDOW_MS = 60_000L
private const val MAX_LAN_TICKETS_PER_MINUTE = 20
private const val MAX_LAN_TRANSFER_BYTES = 512L * 1024L * 1024L

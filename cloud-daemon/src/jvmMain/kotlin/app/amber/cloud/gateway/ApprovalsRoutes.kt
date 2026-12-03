package app.amber.cloud.gateway

import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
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
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

@Serializable
data class PendingApprovalItem(
    val id: String,
    val kind: String,
    val sessionId: String? = null,
    val conversationId: String? = null,
    val workItemId: String? = null,
    val toolCallId: String,
    val toolName: String,
    val detail: String,
    val highRisk: Boolean,
    val riskLevel: String,
    val requiresLocalApproval: Boolean,
    val sourceDeviceId: String? = null,
    val sourcePlatform: String? = null,
    val question: String? = null,
    val options: List<String>? = null,
    val createdAtMs: Long,
    val expiresAtMs: Long? = null,
)

@Serializable
data class PendingApprovalsResponse(
    val items: List<PendingApprovalItem>,
    val serverTimeMs: Long,
)

@Serializable
data class ApprovalResolveRequest(
    val decision: String = "",
    val answer: String? = null,
    val reason: String? = null,
    val actorDeviceId: String? = null,
    val actorPlatform: String? = null,
    val trustedForeground: Boolean? = null,
    val biometricVerified: Boolean? = null,
)

@Serializable
data class ApprovalResolveResponse(
    val resolved: Boolean,
    val id: String,
    val status: String,
)

/**
 * Approve Anywhere cross-device pending approval inbox endpoints:
 * - `GET /v2/approvals/pending`
 * - `POST /v2/approvals/{id}/resolve`
 */
internal fun Application.configureApprovalsRoutes(
    state: CloudGatewayState,
    agentApi: AgentCentricApi? = null,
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
        get("/v2/approvals/pending") {
            call.authenticateDevice() ?: return@get
            val response = state.listPendingApprovals()
            call.respondText(
                json.encodeToString(PendingApprovalsResponse.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/approvals/{id}/resolve") {
            val device = call.authenticateDevice() ?: return@post
            val id = call.parameters["id"].orEmpty().trim()
            if (id.isEmpty() || id.length > 256) {
                return@post call.respondError(400, "invalid_approval_id")
            }
            val raw = try {
                call.receiveChannel().readBoundedBody(32_768)?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_resolve_request")
            } ?: return@post call.respondError(413, "resolve_payload_too_large")

            val req = try {
                json.decodeFromString<ApprovalResolveRequest>(raw)
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_resolve_request")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_resolve_request")
            }

            val surfaceHeader = call.request.header("X-Amber-Surface")?.trim()?.lowercase()
            val isUntrustedSurface = surfaceHeader in UNTRUSTED_SURFACES
            val foregroundHeader = call.request.header("X-Amber-Trusted-Foreground")?.equals("true", ignoreCase = true) == true
            val foregroundBody = req.trustedForeground == true
            val biometricHeader = call.request.header("X-Amber-Biometric-Verified")?.lowercase()
            val biometricBody = req.biometricVerified
            val biometricVerified = (biometricHeader == "true" || biometricBody == true) &&
                biometricHeader != "false" && biometricBody != false
            val trustedForeground = device.trustedApprovalSurface &&
                !isUntrustedSurface &&
                biometricVerified &&
                (foregroundHeader || foregroundBody)
            val trustedNativeSurface = device.trustedApprovalSurface && !isUntrustedSurface

            val outcome = state.resolveUnifiedApproval(
                id = id,
                decision = req.decision,
                answer = req.answer,
                reason = req.reason,
                actorDeviceId = device.id,
                actorPlatform = req.actorPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: device.platform,
                trustedForegroundSource = trustedForeground,
                trustedNativeSurface = trustedNativeSurface,
            )

            if (outcome.error != null) {
                if (outcome.requiresLocalApproval != null || outcome.riskLevel != null) {
                    val payload = buildJsonObject {
                        put("error", outcome.error)
                        outcome.requiresLocalApproval?.let { put("requiresLocalApproval", it) }
                        outcome.riskLevel?.let { put("riskLevel", it) }
                        outcome.targetDevice?.let { put("targetDevice", it) }
                        outcome.targetSummary?.let { put("targetSummary", it) }
                        outcome.diffPreview?.let { put("diffPreview", it) }
                    }
                    call.respondText(
                        json.encodeToString(JsonObject.serializer(), payload),
                        ContentType.Application.Json,
                        HttpStatusCode.fromValue(outcome.httpStatus),
                    )
                } else {
                    call.respondError(outcome.httpStatus, outcome.error)
                }
                return@post
            }

            // Emit a lightweight dialogue timeline update so other devices automatically clear resolved cards.
            if (agentApi != null && outcome.status != "already_resolved") {
                val nowMs = (state.clockEpochSeconds() * 1_000.0).toLong()
                val label = when (outcome.status) {
                    "approved" -> "已在其他设备批准操作"
                    "denied" -> "已在其他设备拒绝操作"
                    "answered" -> "已在其他设备回复确认"
                    else -> "已处理待确认事项"
                }
                val safeDetail = outcome.toolName?.takeIf { it.isNotBlank() }?.let { "（${CredentialRedactor.redact(it)}）" }.orEmpty()
                runCatching {
                    agentApi.kernel.orchestrationStore.dialogue.append(
                        DialogueEvent(
                            id = "approval-resolved:${outcome.approvalId}",
                            kind = DialogueEventKinds.PROCESS_EVENT,
                            role = "system",
                            text = "$label$safeDetail",
                            topicId = outcome.topicId ?: outcome.workItemId
                                ?.let(agentApi.kernel.orchestrationStore::getWorkItem)
                                ?.let(agentApi.kernel.nativeDialogue::topic) ?: outcome.conversationId ?: "primary",
                            workItemId = outcome.workItemId,
                            outcome = "approval_${outcome.status}",
                            conversationId = outcome.conversationId,
                            actor = device.id,
                            approvalId = outcome.approvalId,
                            toolCallId = outcome.toolCallId,
                            createdAtMs = nowMs,
                            updatedAtMs = nowMs,
                        ),
                    )
                }
            }

            call.respondText(
                json.encodeToString(
                    ApprovalResolveResponse.serializer(),
                    ApprovalResolveResponse(
                        resolved = true,
                        id = outcome.id,
                        status = outcome.status,
                    ),
                ),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

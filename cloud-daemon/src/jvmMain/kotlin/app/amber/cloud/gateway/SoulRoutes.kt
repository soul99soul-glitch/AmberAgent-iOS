package app.amber.cloud.gateway

import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.cloud.soul.CloudSoulStore
import app.amber.cloud.soul.SoulPutRequestDto
import app.amber.cloud.soul.SoulRevisionConflictException
import app.amber.cloud.soul.SoulStateDto
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.routing.get
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException

@Serializable
private data class SoulConflictResponseDto(
    val error: String = "soul_revision_conflict",
    val current: SoulStateDto,
)

/** C-SOUL-V1 endpoints (`GET /v2/soul`, `PUT /v2/soul`, plus `/v2/dialogue/timeline` alias). */
internal fun Application.configureSoulRoutes(
    state: CloudGatewayState,
    soulStore: CloudSoulStore,
    agentApi: AgentCentricApi? = null,
) {
    routing {
        get("/v2/soul") {
            call.authenticateGatewayDevice(state) ?: return@get
            call.respondGatewayJson(SoulStateDto.serializer(), soulStore.get())
        }

        put("/v2/soul") {
            val device = call.authenticateGatewayDevice(state) ?: return@put
            try {
                val raw = call.readBoundedGatewayUtf8(
                    MAX_SOUL_AND_TASK_BODY_CHARS * 3, "invalid_soul_payload", "soul_payload_too_large",
                ) ?: return@put
                require(raw.length <= MAX_SOUL_AND_TASK_BODY_CHARS) { "请求体过大" }
                val req = if (raw.isBlank()) SoulPutRequestDto() else gatewayJson.decodeFromString(raw)
                val resolvedReq = if (req.source.isNullOrBlank()) {
                    req.copy(source = "device:${device.platform.ifBlank { "app" }}")
                } else req
                val updated = soulStore.put(resolvedReq)
                state.recordAudit(
                    "soul-update",
                    mapOf(
                        "device" to device.id,
                        "revision" to updated.revision.toString(),
                        "isDefault" to updated.isDefault.toString(),
                        "source" to updated.source,
                    ),
                )
                call.respondGatewayJson(SoulStateDto.serializer(), updated)
            } catch (conflict: SoulRevisionConflictException) {
                call.respondGatewayJson(
                    SoulConflictResponseDto.serializer(),
                    SoulConflictResponseDto(current = conflict.current),
                    HttpStatusCode.Conflict,
                )
            } catch (_: PlaceholderCredentialException) {
                call.respondGatewayError(400, "placeholder_credential_rejected")
            } catch (_: SerializationException) {
                call.respondGatewayError(400, "invalid_soul_payload")
            } catch (_: IllegalArgumentException) {
                call.respondGatewayError(400, "invalid_soul_payload")
            }
        }

        if (agentApi != null) {
            get("/v2/dialogue/timeline") {
                call.authenticateGatewayDevice(state) ?: return@get
                val rawLimit = call.request.queryParameters["limit"]
                val limit = rawLimit?.toIntOrNull() ?: if (rawLimit == null) 50 else return@get call.respondGatewayError(400, "无效 limit")
                try {
                    call.respondGatewayJson(TimelinePage.serializer(), agentApi.timeline(call.request.queryParameters["before"], limit))
                } catch (_: IllegalArgumentException) {
                    call.respondGatewayError(400, "无效游标或 limit")
                }
            }
        }
    }
}

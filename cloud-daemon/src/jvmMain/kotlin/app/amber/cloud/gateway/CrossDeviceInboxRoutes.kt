package app.amber.cloud.gateway

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.encodeToJsonElement

@Serializable
data class CrossDeviceInboxResponse(
    val now: Long,
    val approvals: List<PendingApprovalItem>,
    val handoffs: List<HandoffItem>,
    val relayItems: List<RelayItemMetadata>,
    val callReceipts: List<ClientDeviceCallResponse>,
)

/**
 * Unified foreground-polling cross-device event inbox (§2.4):
 * - `GET /v2/cross-device/inbox?since=<epochMs>`
 */
internal fun Application.configureCrossDeviceInboxRoutes(
    state: CloudGatewayState,
) {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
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
        get("/v2/cross-device/inbox") {
            val device = call.authenticateDevice() ?: return@get
            val sinceRaw = call.request.queryParameters["since"]
            val sinceMs = if (sinceRaw == null || sinceRaw.isBlank()) {
                0L
            } else {
                sinceRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_since")
            }

            val nowMs = (state.clockEpochSeconds() * 1_000.0).toLong()
            // The stores are read separately. An event written after its store was read can share nowMs.
            // Replay that boundary millisecond so callers can deduplicate by the stable event IDs.
            val afterMs = (sinceMs - 1).coerceAtLeast(0)
            val approvals = state.listPendingApprovals(nowMs = nowMs, excludeOwner = device.id).items
            val handoffs = state.handoffStore.listLatestForTarget(device = device, sinceMs = afterMs).items
            val relayItems = state.relayStore.list(device = device, sinceMs = afterMs, targetSelf = true).items
            val callReceipts = state.deviceToolMailbox.listClientCallReceipts(requester = device, sinceMs = afterMs)

            val response = CrossDeviceInboxResponse(
                now = nowMs,
                approvals = approvals,
                handoffs = handoffs,
                relayItems = relayItems,
                callReceipts = callReceipts,
            )
            call.respondText(
                if (!call.wantsReports()) json.encodeToString(CrossDeviceInboxResponse.serializer(), response)
                else JsonObject(json.encodeToJsonElement(response).jsonObject + mapOf(
                    "handoffs" to JsonArray(handoffs.map {
                        state.macMergeStore.reports.decorate(json.encodeToJsonElement(it).jsonObject,
                            it.roundtripId,device.id,if (it.kind == HandoffStore.KIND_RETURN_RESULT) "raw_result" else "execute")
                    }),
                    "callReceipts" to JsonArray(callReceipts.map {
                        state.macMergeStore.reports.decorate(json.encodeToJsonElement(it).jsonObject,it.callId,device.id,"raw_result")
                    })
                )).toString(),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

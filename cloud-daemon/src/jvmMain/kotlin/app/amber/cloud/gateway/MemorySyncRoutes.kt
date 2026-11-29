package app.amber.cloud.gateway

import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.MemoryBatchRequestDto
import app.amber.cloud.runtime.MemoryBatchResponseDto
import app.amber.cloud.runtime.MemoryChangesResponseDto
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
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * C-MEM-V1 owner-authenticated memory sync endpoints:
 * - `GET /v2/memory/changes?since=<rev>&limit=1..200`
 * - `POST /v2/memory/batch` (max 50 ops, max 128 KiB)
 */
internal fun Application.configureMemorySyncRoutes(
    state: CloudGatewayState,
    memoryStore: CloudMemoryStore,
) {
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }

    suspend fun ApplicationCall.respondError(status: Int, message: String) = respondText(
        text = json.encodeToString(buildJsonObject { put("error", message) }),
        contentType = ContentType.Application.Json,
        status = HttpStatusCode.fromValue(status),
    )

    suspend fun ApplicationCall.authenticate(): PairedDevice? {
        val header = request.header(HttpHeaders.Authorization)
        val token = header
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
                respondError(500, "device_registry_unavailable")
                null
            }
        }
    }

    routing {
        get("/v2/memory/changes") {
            call.authenticate() ?: return@get
            val rawSince = call.request.queryParameters["since"]
            val since = if (rawSince == null) {
                0L
            } else {
                rawSince.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_since")
            }
            val rawLimit = call.request.queryParameters["limit"]
            val limit = if (rawLimit == null) {
                CloudMemoryStore.MAX_CHANGES_LIMIT
            } else {
                rawLimit.toIntOrNull()?.takeIf { it in 1..CloudMemoryStore.MAX_CHANGES_LIMIT }
                    ?: return@get call.respondError(400, "invalid_limit")
            }
            val response = memoryStore.getSyncChanges(since = since, limit = limit)
            call.respondText(
                json.encodeToString(MemoryChangesResponseDto.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/memory/batch") {
            val device = call.authenticate() ?: return@post
            val bytes = try {
                call.receiveChannel().readBoundedBody(CloudMemoryStore.MAX_BATCH_BYTES)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_memory_batch")
            } ?: return@post call.respondError(400, "batch_too_large")
            val raw = bytes.decodeToString()
            val req = try {
                if (raw.isBlank()) {
                    MemoryBatchRequestDto(emptyList())
                } else {
                    json.decodeFromString<MemoryBatchRequestDto>(raw)
                }
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_memory_batch")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_memory_batch")
            }
            if (req.ops.size > CloudMemoryStore.MAX_BATCH_OPS) {
                return@post call.respondError(400, "batch_too_many_ops")
            }

            val response = memoryStore.applySyncBatch(
                ops = req.ops,
                originDeviceId = device.id,
            )
            state.recordAudit(
                "memory-sync-batch",
                mapOf(
                    "device" to device.id,
                    "ops" to req.ops.size.toString(),
                    "applied" to response.results.count { it.status == "applied" }.toString(),
                    "memoryRev" to response.memoryRev.toString(),
                ),
            )
            call.respondText(
                json.encodeToString(MemoryBatchResponseDto.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }
    }
}

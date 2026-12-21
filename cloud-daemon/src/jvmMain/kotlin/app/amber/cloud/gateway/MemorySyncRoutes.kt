package app.amber.cloud.gateway

import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.MemoryBatchRequestDto
import app.amber.cloud.runtime.MemoryBatchResponseDto
import app.amber.cloud.runtime.MemoryChangesResponseDto
import io.ktor.server.application.Application
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** C-MEM-V1 owner-authenticated memory sync endpoints (`GET /v2/memory/changes`, `POST /v2/memory/batch`). */
internal fun Application.configureMemorySyncRoutes(state: CloudGatewayState, memoryStore: CloudMemoryStore) {
    routing {
        get("/v2/memory/changes") {
            call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@get
            val since = call.parseNonNegativeLongQuery("since", blankAsDefault = false) ?: return@get
            val rawLimit = call.request.queryParameters["limit"]
            val limit = if (rawLimit == null) {
                CloudMemoryStore.MAX_CHANGES_LIMIT
            } else {
                rawLimit.toIntOrNull()?.takeIf { it in 1..CloudMemoryStore.MAX_CHANGES_LIMIT }
                    ?: return@get call.respondGatewayError(400, "invalid_limit")
            }
            call.respondGatewayJson(MemoryChangesResponseDto.serializer(), memoryStore.getSyncChanges(since, limit))
        }

        post("/v2/memory/batch") {
            val device = call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@post
            val raw = call.readBoundedGatewayUtf8(
                CloudMemoryStore.MAX_BATCH_BYTES, "invalid_memory_batch", "batch_too_large",
                tooLargeCode = 400, throwOnInvalidSequence = false,
            ) ?: return@post
            val req = try {
                if (raw.isBlank()) MemoryBatchRequestDto(emptyList()) else gatewayJson.decodeFromString(raw)
            } catch (_: SerializationException) {
                return@post call.respondGatewayError(400, "invalid_memory_batch")
            } catch (_: IllegalArgumentException) {
                return@post call.respondGatewayError(400, "invalid_memory_batch")
            }
            if (req.ops.size > CloudMemoryStore.MAX_BATCH_OPS) {
                return@post call.respondGatewayError(400, "batch_too_many_ops")
            }
            val response = memoryStore.applySyncBatch(ops = req.ops, originDeviceId = device.id, originDeviceName = device.name)
            if (response.revisionChanged) {
                state.publishSync("memory.sync", device, buildJsonObject {
                    put("memoryRev", response.memoryRev)
                    put("originDeviceId", device.id)
                })
            }
            state.recordAudit(
                "memory-sync-batch",
                mapOf(
                    "device" to device.id,
                    "ops" to req.ops.size.toString(),
                    "applied" to response.results.count { it.status == "applied" }.toString(),
                    "memoryRev" to response.memoryRev.toString(),
                ),
            )
            call.respondGatewayJson(MemoryBatchResponseDto.serializer(), response)
        }
    }
}

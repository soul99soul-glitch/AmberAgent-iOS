package app.amber.cloud.gateway

import io.ktor.server.application.Application
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.serialization.SerializationException

/** Unified PersonalTodo incremental sync endpoints (`GET /v2/todos`, `POST /v2/todos/batch`). */
internal fun Application.configureTodoSyncRoutes(state: CloudGatewayState, todoStore: TodoSyncStore) {
    routing {
        get("/v2/todos") {
            call.authenticateGatewayDevice(state) ?: return@get
            val sinceMs = call.parseNonNegativeLongQuery("since") ?: return@get
            call.respondGatewayJson(TodoListResponseDto.serializer(), todoStore.listSince(sinceMs))
        }

        post("/v2/todos/batch") {
            val device = call.authenticateGatewayDevice(state) ?: return@post
            val raw = call.readBoundedGatewayUtf8(
                TodoSyncStore.MAX_BATCH_BYTES, "invalid_todo_batch", "todo_batch_too_large"
            ) ?: return@post
            val req = try {
                if (raw.isBlank()) TodoBatchRequestDto(emptyList()) else gatewayJson.decodeFromString(raw)
            } catch (_: SerializationException) {
                return@post call.respondGatewayError(400, "invalid_todo_batch")
            } catch (_: IllegalArgumentException) {
                return@post call.respondGatewayError(400, "invalid_todo_batch")
            }
            when (val outcome = todoStore.mergeBatch(device, req.items)) {
                is TodoSyncStore.BatchOutcome.Invalid -> call.respondGatewayError(outcome.status, outcome.error)
                is TodoSyncStore.BatchOutcome.Merged -> {
                    state.recordAudit(
                        "todo-sync-batch",
                        mapOf(
                            "device" to device.id,
                            "incoming" to req.items.size.toString(),
                            "merged" to outcome.response.mergedCount.toString(),
                        ),
                    )
                    call.respondGatewayJson(TodoBatchResponseDto.serializer(), outcome.response)
                }
            }
        }
    }
}

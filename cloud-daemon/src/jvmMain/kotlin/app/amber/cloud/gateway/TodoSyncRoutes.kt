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
 * Unified PersonalTodo incremental sync endpoints:
 * - `GET /v2/todos?since=<ms>`
 * - `POST /v2/todos/batch`
 */
internal fun Application.configureTodoSyncRoutes(
    state: CloudGatewayState,
    todoStore: TodoSyncStore,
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
        get("/v2/todos") {
            call.authenticateDevice() ?: return@get
            val sinceRaw = call.request.queryParameters["since"]
            val sinceMs = if (sinceRaw == null || sinceRaw.isBlank()) {
                0L
            } else {
                sinceRaw.toLongOrNull()?.takeIf { it >= 0L }
                    ?: return@get call.respondError(400, "invalid_since")
            }
            val response = todoStore.listSince(sinceMs)
            call.respondText(
                json.encodeToString(TodoListResponseDto.serializer(), response),
                ContentType.Application.Json,
                HttpStatusCode.OK,
            )
        }

        post("/v2/todos/batch") {
            val device = call.authenticateDevice() ?: return@post
            val raw = try {
                call.receiveChannel().readBoundedBody(TodoSyncStore.MAX_BATCH_BYTES)
                    ?.decodeToString(throwOnInvalidSequence = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                return@post call.respondError(400, "invalid_todo_batch")
            } ?: return@post call.respondError(413, "todo_batch_too_large")

            val req = try {
                if (raw.isBlank()) {
                    TodoBatchRequestDto(emptyList())
                } else {
                    json.decodeFromString<TodoBatchRequestDto>(raw)
                }
            } catch (_: SerializationException) {
                return@post call.respondError(400, "invalid_todo_batch")
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_todo_batch")
            }

            when (val outcome = todoStore.mergeBatch(device, req.items)) {
                is TodoSyncStore.BatchOutcome.Invalid -> call.respondError(outcome.status, outcome.error)
                is TodoSyncStore.BatchOutcome.Merged -> {
                    state.recordAudit(
                        "todo-sync-batch",
                        mapOf(
                            "device" to device.id,
                            "incoming" to req.items.size.toString(),
                            "merged" to outcome.response.mergedCount.toString(),
                        ),
                    )
                    call.respondText(
                        json.encodeToString(TodoBatchResponseDto.serializer(), outcome.response),
                        ContentType.Application.Json,
                        HttpStatusCode.OK,
                    )
                }
            }
        }
    }
}

package app.amber.cloud.gateway

import io.ktor.server.application.*
import io.ktor.server.routing.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*

@Serializable
private data class ViewCommand(val taskId: String, val unread: Boolean? = null, val archived: Boolean? = null)

@Serializable
private data class CursorCommand(val cursor: Long, val streamKey: String = "tasks")

private val streamPattern = Regex("[a-zA-Z0-9_.-]{1,64}")

internal fun Application.configureCollabCenterRoutes(state: CloudGatewayState) {
    val reports = state.macMergeStore.reports
    fun now() = state.deviceToolMailbox.clockMs()

    suspend fun ApplicationCall.reply(item: JsonObject?) {
        if (item == null) respondGatewayError(404, "task_not_found") else respondGatewayJson(item.toString())
    }

    routing {
        route("/v2/cross-device") {
            get("/participants") {
                call.authenticateGatewayDevice(state, recordFeatures = true) ?: return@get
                val devices = state.loadDevicesStrict()
                call.reply(buildJsonObject {
                    put("features", gatewayJson.encodeToJsonElement(if (state.collabDeliveryEnabled) COLLAB_FEATURES else emptyList()))
                    put("items", buildJsonArray {
                        for (device in devices) add(buildJsonObject {
                            put("deviceId", device.id)
                            put("deviceName", device.name)
                            put("platform", device.platform)
                            put("features", gatewayJson.encodeToJsonElement(device.features))
                        })
                    })
                })
            }
            get("/tasks/detail") {
                val actor = call.authenticateGatewayDevice(state) ?: return@get
                val task = call.request.queryParameters["taskId"] ?: return@get call.respondGatewayError(400, "missing_task")
                call.reply(reports.detail(actor.id, task))
            }
            post("/tasks/view") {
                val actor = call.authenticateGatewayDevice(state) ?: return@post
                val body = call.readBoundedGatewayUtf8(2048, "invalid_view", "view_too_large") ?: return@post
                val cmd = runCatching { gatewayJson.decodeFromString<ViewCommand>(body) }.getOrNull()
                if (cmd == null || cmd.unread == null && cmd.archived == null)
                    return@post call.respondGatewayError(400, "invalid_view")
                call.reply(reports.updateView(actor.id, cmd.taskId, cmd.unread, cmd.archived, now()))
            }
            for (path in listOf("/center", "/sync")) {
                get(path) {
                    val actor = call.authenticateGatewayDevice(state) ?: return@get
                    val params = call.request.queryParameters
                    val stream = if (path == "/sync") params["streamKey"] ?: "tasks" else null
                    val after = params["after"]?.toLongOrNull()
                    val limit = (params["limit"] ?: "50").toIntOrNull()
                    if (limit == null || limit !in 1..200 || params["after"] != null && (after == null || after < 0) ||
                        stream != null && !streamPattern.matches(stream)) return@get call.respondGatewayError(400, "invalid_page")
                    call.reply(reports.page(actor.id, stream, after, limit))
                }
            }
            post("/sync/cursor") {
                val actor = call.authenticateGatewayDevice(state) ?: return@post
                val body = call.readBoundedGatewayUtf8(2048, "invalid_cursor", "cursor_too_large") ?: return@post
                val cmd = runCatching { gatewayJson.decodeFromString<CursorCommand>(body) }.getOrNull()
                if (cmd == null || cmd.cursor < 0 || !streamPattern.matches(cmd.streamKey))
                    return@post call.respondGatewayError(400, "invalid_cursor")
                try {
                    val saved = reports.advanceCursor(actor.id, cmd.streamKey, cmd.cursor, now())
                    call.reply(buildJsonObject { put("streamKey", cmd.streamKey); put("cursor", saved) })
                } catch (_: ReportConflict) {
                    call.respondGatewayError(409, "cursor_conflict")
                }
            }
        }
    }
}

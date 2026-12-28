package app.amber.cloud.gateway

import io.ktor.server.application.*
import io.ktor.server.request.header
import io.ktor.server.routing.*
import kotlinx.serialization.json.*

internal const val REPORT_FEATURE_HEADER = "X-Amber-Features"
internal val COLLAB_FEATURES = listOf(COLLAB_DELIVERY, "summary", "collab_center_v1")
private val featureName = Regex("[a-zA-Z0-9_.-]{1,64}")
internal fun normalizedFeatures(features: List<String>) =
    features.map(String::trim).filter(featureName::matches).distinct().take(64)

internal fun ApplicationCall.advertisedFeatures() = request.header(REPORT_FEATURE_HEADER)?.split(',')

internal fun ApplicationCall.acceptsStart(
    state: CloudGatewayState, start: ReportStart, actor: PairedDevice, target: PairedDevice?,
): Boolean {
    if (!state.collabDeliveryEnabled || target == null) return false
    if (start.deliveryMode == "raw") return true
    val required = if (start.deliveryMode == "summary") "summary" else "collab_center_v1"
    val ownerFeatures = actor.features + normalizedFeatures(advertisedFeatures().orEmpty())
    return required in ownerFeatures && required in target.features && COLLAB_DELIVERY in target.features
}

internal fun ApplicationCall.wantsReports() =
    request.header(REPORT_FEATURE_HEADER)?.split(',')?.any { it.trim() == COLLAB_DELIVERY } == true

internal suspend fun ApplicationCall.rejectUnsupported(
    state: CloudGatewayState, actor: String, operation: String, fields: JsonObject, fallbackId: String? = null,
): Boolean {
    fun supported(value: JsonElement) = state.collabDeliveryEnabled && value is JsonPrimitive &&
        value.isString && value.content in COLLAB_FEATURES
    val version = fields["requiredVersion"]
    val feature = fields["requiredFeature"]
    val features = fields["requiredFeatures"]
    val reason = when {
        version != null && version != JsonNull && version != JsonPrimitive(1) -> "unsupported_delivery_version"
        feature != null && feature != JsonNull && !supported(feature) -> "unsupported_delivery_feature"
        features != null && features != JsonNull && (features !is JsonArray || !features.all(::supported)) ->
            "unsupported_delivery_feature"
        else -> null
    }
    val task = (fallbackId ?: (fields["taskId"] as? JsonPrimitive)?.takeIf { it.isString }?.content)
        ?.trim()?.takeIf { it.length in 1..256 && it.none(Char::isISOControl) }
    val error = if (task == null) reason else state.macMergeStore.reports.rejection(actor, operation, task, reason)
    if (error == null) return false
    if (task == null) state.recordAudit("delivery-rejected", mapOf("device" to actor, "reason" to error))
    respondGatewayError(409, error)
    return true
}

/** Only the authenticated executor can seal a registered result. No payload can change its binding. */
internal fun ReportRecord.returnEvent(fields: JsonObject, actor: String): String? {
    val expected = envelope()
    if (actor != start.executor || listOf("realm", "taskId", "resultVersion", "owner", "executor", "scope",
            "deliveryMode", "deliveryId").any { it in fields && fields[it] != expected[it] } ||
        "origin" in fields && fields["origin"] != expected["origin"] ||
        "messageKind" in fields && fields["messageKind"] != JsonPrimitive("raw_result")) throw ReportConflict()
    val event = fields["eventId"] ?: return null
    if (event !is JsonPrimitive || !event.isString || event.content.isBlank() ||
        event.content.length > 256 || event.content.any(Char::isISOControl)) throw ReportConflict()
    return event.content
}

internal fun ReportDeliveryStore.decorate(
    item: JsonObject, taskId: String?, actor: String, kind: String,
): JsonObject {
    val row = taskId?.let { read(it) } ?: return item
    if (!row.negotiated || actor != row.start.owner && actor != row.start.executor) return item
    val envelope = if (actor == row.start.owner) row.envelope(kind) else buildJsonObject {
        // Executor sees only task identity, never the owner's claim or prepared answer.
        gatewayJson.encodeToJsonElement(row.start).jsonObject.forEach { (key, value) -> put(key, value) }
        put("deliveryId", row.deliveryId)
        put("messageKind", kind)
        if (kind == "raw_result") row.resultEventId?.let { put("eventId", it) }
    }
    // Progress has its own business ID. A replay cursor never becomes the result ID.
    if (kind == "progress") {
        val revision = item["revision"]?.jsonPrimitive?.longOrNull ?: return item
        return JsonObject(envelope + item + ("eventId" to JsonPrimitive("progress:${row.deliveryId}:$revision")))
    }
    return JsonObject(envelope + item)
}

internal fun ReportDeliveryStore.decorateDialogue(item: JsonObject, actor: String): JsonObject {
    val work = item["workItemId"]?.jsonPrimitive?.contentOrNull ?: return item
    if (item["id"]?.jsonPrimitive?.contentOrNull != "result:$work") return item
    val row = nativeResult("result:$work") ?: return item
    if (row.start.owner != actor || row.start.origin.anchorMessageId == null ||
        row.start.origin.anchorMessageId != item["causedByInputId"]?.jsonPrimitive?.contentOrNull) return item
    return decorate(item, row.start.taskId, actor, "raw_result")
}

internal fun Application.configureReportDeliveryRoutes(state: CloudGatewayState) {
    val store = state.macMergeStore.reports
    routing {
        get("/v2/cross-device/delivery") {
            val actor = call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@get
            val params = call.request.queryParameters
            val task = params["taskId"] ?: params["workItemId"]?.let { store.resolve("work_item_id", it) }
            val id = params["deliveryId"]
            val version = params["resultVersion"]?.let { value ->
                value.toIntOrNull()?.takeIf { it > 0 } ?: return@get call.respondGatewayError(400, "invalid_result_version")
            }
            val record = when {
                id != null -> store.readById(id)
                task != null -> store.read(task, version ?: 1)
                else -> null
            }
            if (record == null || record.start.owner != actor.id || task != null && record.start.taskId != task ||
                params["workItemId"]?.let { store.resolve("work_item_id", it) != record.start.taskId } == true ||
                version != null && record.start.resultVersion != version) {
                return@get call.respondGatewayError(404, "delivery_not_found")
            }
            call.respondGatewayJson(buildJsonObject {
                record.envelope().forEach { (key, value) -> put(key, value) }
                params["workItemId"]?.let { work ->
                    put("aliases", gatewayJson.encodeToJsonElement(record.start.aliases.copy(workItemId = work)))
                }
                if (!record.detailOnly || record.start.deliveryMode == "summary" && record.committedAtMs == null) {
                    store.result(record)?.let { put("result", it) }
                }
            }.toString())
        }
        post("/v2/cross-device/delivery/{action}") {
            val actor = call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@post
            val action = call.parameters["action"].orEmpty()
            val raw = call.readBoundedGatewayUtf8(8192, "invalid_delivery", "delivery_too_large") ?: return@post
            try {
                val fields = gatewayJson.parseToJsonElement(raw) as? JsonObject
                    ?: return@post call.respondGatewayError(400, "invalid_delivery")
                if (call.rejectUnsupported(state, actor.id, "delivery/$action", fields)) return@post
                val command = gatewayJson.decodeFromJsonElement<ReportCommand>(fields)
                val record = store.transition(actor.id, action, command) { state.deviceToolMailbox.clockMs() }
                call.respondGatewayJson(record.envelope().toString())
            } catch (_: ReportConflict) {
                call.respondGatewayError(409, "delivery_conflict")
            } catch (_: IllegalArgumentException) {
                call.respondGatewayError(400, "invalid_delivery")
            }
        }
    }
}

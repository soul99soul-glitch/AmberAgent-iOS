package app.amber.cloud.gateway

import io.ktor.server.application.Application
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Cross-device Health Sync HTTP endpoints:
 * - `POST /v2/health/sync`: paired source device incremental upsert (90d summaries + 30d details)
 * - `GET /v2/health/summary`: cross-device read of daily full-category health summaries
 * - `GET /v2/health/detail`: cross-device read of domain-specific health details
 * - `DELETE /v2/health/sync`: wipe calling device's synced health shards
 */
internal fun Application.configureHealthSyncRoutes(
    state: CloudGatewayState,
    healthStore: HealthSyncStore,
) {
    routing {
        post("/v2/health/sync") {
            val device = call.authenticateGatewayDevice(state) ?: return@post
            val raw = call.readBoundedGatewayUtf8(
                HealthSyncStore.MAX_SYNC_BODY_BYTES,
                "invalid_health_sync_payload",
                "health_sync_payload_too_large",
            ) ?: return@post
            val request = try {
                if (raw.isBlank()) HealthSyncRequestDto() else gatewayJson.decodeFromString(raw)
            } catch (_: SerializationException) {
                return@post call.respondGatewayError(400, "invalid_health_sync_payload")
            } catch (_: IllegalArgumentException) {
                return@post call.respondGatewayError(400, "invalid_health_sync_payload")
            }
            // The device may have been unpaired while the body was being received.
            val outcome = state.withPairedDevice(device) {
                healthStore.upsert(device, request)
            } ?: return@post call.respondGatewayError(401, "unauthorized")
            when (outcome) {
                is HealthSyncStore.UpsertOutcome.Invalid -> {
                    call.respondGatewayError(outcome.status, outcome.error)
                }
                is HealthSyncStore.UpsertOutcome.Accepted -> {
                    state.recordAudit(
                        "health-sync-upsert",
                        mapOf(
                            "device" to device.id,
                            "platform" to device.platform,
                            "summaries" to outcome.response.upsertedSummaries.toString(),
                            "details" to outcome.response.upsertedDetails.toString(),
                        ),
                    )
                    call.respondGatewayJson(HealthSyncResponseDto.serializer(), outcome.response)
                }
            }
        }

        get("/v2/health/summary") {
            call.authenticateGatewayDevice(state) ?: return@get
            val daysRaw = call.request.queryParameters["days"]?.trim()?.takeIf { it.isNotEmpty() }
            val days = if (daysRaw != null) {
                daysRaw.toIntOrNull()?.takeIf { it in 1..365 }
                    ?: return@get call.respondGatewayError(400, "invalid_days")
            } else {
                null
            }
            val startDate = call.request.queryParameters["startDate"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["start_date"]?.trim()?.takeIf { it.isNotEmpty() }
            val endDate = call.request.queryParameters["endDate"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["end_date"]?.trim()?.takeIf { it.isNotEmpty() }
            val deviceId = call.request.queryParameters["deviceId"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["device_id"]?.trim()?.takeIf { it.isNotEmpty() }
            val includeWorkoutsRaw = (call.request.queryParameters["includeWorkouts"]
                ?: call.request.queryParameters["include_workouts"])?.trim()?.lowercase()
            val includeWorkouts = when (includeWorkoutsRaw) {
                null, "", "true", "1" -> true
                "false", "0" -> false
                else -> return@get call.respondGatewayError(400, "invalid_include_workouts")
            }

            val pairedIds = runCatching { state.loadDevicesStrict().map { it.id }.toSet() }.getOrDefault(emptySet())
            when (
                val outcome = healthStore.querySummary(
                    pairedDeviceIds = pairedIds,
                    days = days,
                    startDate = startDate,
                    endDate = endDate,
                    requestedDeviceId = deviceId,
                    includeWorkouts = includeWorkouts,
                )
            ) {
                is HealthSyncStore.QueryOutcome.Invalid -> call.respondGatewayError(outcome.status, outcome.error)
                is HealthSyncStore.QueryOutcome.Ok -> {
                    call.respondGatewayJson(HealthSummaryQueryResponseDto.serializer(), outcome.data)
                }
            }
        }

        get("/v2/health/detail") {
            call.authenticateGatewayDevice(state) ?: return@get
            val domain = call.request.queryParameters["domain"]?.trim().orEmpty()
            if (domain.isEmpty()) {
                return@get call.respondGatewayError(400, "missing_health_domain")
            }
            val date = call.request.queryParameters["date"]?.trim()?.takeIf { it.isNotEmpty() }
            val startDate = call.request.queryParameters["startDate"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["start_date"]?.trim()?.takeIf { it.isNotEmpty() }
            val endDate = call.request.queryParameters["endDate"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["end_date"]?.trim()?.takeIf { it.isNotEmpty() }
            val workoutId = call.request.queryParameters["workoutId"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["workout_id"]?.trim()?.takeIf { it.isNotEmpty() }
            val deviceId = call.request.queryParameters["deviceId"]?.trim()?.takeIf { it.isNotEmpty() }
                ?: call.request.queryParameters["device_id"]?.trim()?.takeIf { it.isNotEmpty() }

            val pairedIds = runCatching { state.loadDevicesStrict().map { it.id }.toSet() }.getOrDefault(emptySet())
            when (
                val outcome = healthStore.queryDetail(
                    pairedDeviceIds = pairedIds,
                    domain = domain,
                    date = date,
                    startDate = startDate,
                    endDate = endDate,
                    workoutId = workoutId,
                    requestedDeviceId = deviceId,
                )
            ) {
                is HealthSyncStore.QueryOutcome.Invalid -> call.respondGatewayError(outcome.status, outcome.error)
                is HealthSyncStore.QueryOutcome.Ok -> {
                    call.respondGatewayJson(HealthDetailQueryResponseDto.serializer(), outcome.data)
                }
            }
        }

        delete("/v2/health/sync") {
            val device = call.authenticateGatewayDevice(state) ?: return@delete
            val deleted = healthStore.deleteDevice(device.id)
            state.recordAudit("health-sync-delete", mapOf("device" to device.id, "deleted" to deleted.toString()))
            val body = buildJsonObject {
                put("ok", true)
                put("deviceId", device.id)
                put("deleted", deleted)
            }
            call.respondGatewayJson(body.toString())
        }
    }
}

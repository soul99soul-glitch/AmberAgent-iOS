package app.amber.cloud

import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceCallResultRequest
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.HealthSyncStore
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.ExecutionScope
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import io.ktor.server.request.ApplicationReceivePipeline
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class HealthSyncStoreAndRoutesTest {
    private val json = Json { ignoreUnknownKeys = true }

    private fun closeKernel(kernel: CloudAgentKernel) = runBlocking {
        kernel.router.awaitIdle(includeWorkers = true)
        kernel.conversationTagger.closeAndJoin()
        kernel.supertagStore.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
    }

    private fun dummyModelClient() = CloudModelClient { _, _ ->
        app.amber.ai.ui.UIMessage.assistant("ok")
    }

    private fun syncPayloadJson(
        today: LocalDate,
        capturedAtMs: Long,
        steps: Int = 9420,
        remMinutes: Double = 98.0,
        workoutId: String = "w-run-1",
        spoofDeviceId: String = "spoofed-other-device",
        extraOldSummaryDate: LocalDate? = null,
        extraOldDetailDate: LocalDate? = null,
    ): String {
        val oldSummary = extraOldSummaryDate?.let {
            """,{"date":"$it","capturedAtEpochMs":$capturedAtMs,"activity":{"steps":100}}"""
        }.orEmpty()
        val oldDetail = extraOldDetailDate?.let {
            """,{"date":"$it","domain":"sleep_stages","capturedAtEpochMs":$capturedAtMs,"payload":{"segments":[]}}"""
        }.orEmpty()
        return """
            {
              "schemaVersion": 1,
              "sourceDevice": {
                "deviceId": "$spoofDeviceId",
                "deviceName": "iPhone 18 Pro",
                "platform": "ios",
                "appVersion": "1.2.0"
              },
              "capturedAtEpochMs": $capturedAtMs,
              "timezone": "UTC",
              "dailySummaries": [
                {
                  "date": "$today",
                  "capturedAtEpochMs": $capturedAtMs,
                  "timezone": "UTC",
                  "activity": {
                    "steps": $steps,
                    "distanceWalkingRunningKm": 6.84,
                    "flightsClimbed": 12,
                    "activeEnergyKcal": 462.5,
                    "basalEnergyKcal": 1580.0,
                    "exerciseMinutes": 42.0,
                    "standMinutes": 110.0,
                    "timeInDaylightMinutes": 35.0
                  },
                  "heartAndVitals": {
                    "heartRateAvgBpm": 72.4,
                    "restingHeartRateBpm": 56.0,
                    "hrvSdnnMs": 54.2,
                    "bloodOxygenPct": 98.4
                  },
                  "sleep": {
                    "totalAsleepMinutes": 452.0,
                    "remMinutes": $remMinutes,
                    "coreMinutes": 258.0,
                    "deepMinutes": 96.0
                  },
                  "bodyAndLifestyle": {
                    "bodyMassKg": 68.4,
                    "waterMl": 1850.0,
                    "proteinGrams": 112.0,
                    "mindfulMinutes": 10.0
                  },
                  "workouts": [
                    {
                      "id": "$workoutId",
                      "activity": "running",
                      "startedAtIso": "${today}T07:40:00Z",
                      "endedAtIso": "${today}T08:18:30Z",
                      "durationMinutes": 38.5,
                      "energyKcal": 365.0,
                      "distanceKm": 6.2,
                      "avgHeartRateBpm": 148.0,
                      "maxHeartRateBpm": 166.0,
                      "avgPaceSecPerKm": 372.6
                    }
                  ]
                }$oldSummary
              ],
              "details": [
                {
                  "date": "$today",
                  "domain": "sleep_stages",
                  "capturedAtEpochMs": $capturedAtMs,
                  "payload": {
                    "segments": [
                      { "stage": "rem", "startIso": "${today}T05:00:00Z", "endIso": "${today}T06:38:00Z", "durationMinutes": $remMinutes, "sourceName": "Apple Watch" }
                    ],
                    "totals": { "totalAsleepMinutes": 452.0, "remMinutes": $remMinutes }
                  }
                },
                {
                  "date": "$today",
                  "domain": "workouts_detail",
                  "capturedAtEpochMs": $capturedAtMs,
                  "payload": {
                    "workouts": [
                      { "id": "$workoutId", "activity": "running", "durationMinutes": 38.5, "avgHeartRateBpm": 148.0, "maxHeartRateBpm": 166.0 },
                      { "id": "w-walk-2", "activity": "walking", "durationMinutes": 20.0 }
                    ]
                  }
                }$oldDetail
              ]
            }
        """.trimIndent()
    }

    @Test
    fun unpairDuringRequestBodyReadCannotRecreateDeletedShards() = testApplication {
        val dir = Files.createTempDirectory("health-revoke").toFile()
        val state = CloudGatewayState(dataDir = dir)
        try {
            val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            application {
                configureCloudGateway(state)
                receivePipeline.intercept(ApplicationReceivePipeline.Before) {
                    assertTrue(state.unpairDevice(ios.deviceId))
                }
            }
            val response = client.post("/v2/health/sync") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(syncPayloadJson(LocalDate.now(ZoneOffset.UTC), System.currentTimeMillis()))
            }
            assertEquals(401, response.status.value)
            assertFalse(state.healthSyncStore.deviceDirectory(ios.deviceId).exists())
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun localMidnightAndInclusiveRetentionFollowSourceTimezone() = testApplication {
        val dir = Files.createTempDirectory("health-local-day").toFile()
        var now = Instant.parse("2026-12-15T16:05:00Z")
        val state = CloudGatewayState(dataDir = dir, clockEpochSeconds = { now.epochSecond.toDouble() })
        try {
            val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            application { configureCloudGateway(state) }
            val today = LocalDate.parse("2026-12-16")
            val response = client.post("/v2/health/sync") {
                bearerAuth(ios.token)
                contentType(ContentType.Application.Json)
                setBody(syncPayloadJson(today, now.toEpochMilli(), extraOldSummaryDate = today.minusDays(90),
                    extraOldDetailDate = today.minusDays(30)).replace("UTC", "Asia/Shanghai"))
            }
            assertEquals(200, response.status.value)
            suspend fun count(path: String, field: String): Int {
                val result = client.get("/v2/health/$path") { bearerAuth(ios.token) }
                return json.parseToJsonElement(result.bodyAsText()).jsonObject.getValue(field).jsonArray.size
            }
            assertEquals(1, count("summary?days=1", "days"))
            assertEquals(1, count("detail?domain=sleep_stages", "items"))
            assertEquals(1, count("summary?days=100", "days"))
            assertEquals(0, count("detail?domain=sleep_stages&date=${today.minusDays(30)}", "items"))
            now = now.plusSeconds(30L * 86400)
            assertEquals(0, count("detail?domain=sleep_stages&date=$today", "items"))
            assertEquals(2, state.healthSyncStore.purgeExpired())
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun `HTTP auth 0600 sharded storage LWW dedup retention cross-device read and unpair cascade`() = runBlocking {
        val dir = Files.createTempDirectory("health-sync-http").toFile()
        val fixedNowSec = Instant.parse("2026-12-15T12:00:00Z").epochSecond.toDouble()
        val fixedNowMs = (fixedNowSec * 1_000.0).toLong()
        val today = LocalDate.of(2026, 12, 15)

        val kernel = CloudAgentKernel(dir, dummyModelClient(), masterSecretOverride = "health-secret")
        try {
            val state = CloudGatewayState(
                dataDir = File(dir, "gw-fixed"),
                clockEpochSeconds = { fixedNowSec },
            )
            val ios = state.pairDevice(state.issuePairingTicket(), "ios", "iPhone 18 Pro") as CloudGatewayState.PairResult.Success
            val mac = state.pairDevice(state.issuePairingTicket(), "macos", "Mac Studio") as CloudGatewayState.PairResult.Success
            val android = state.pairDevice(state.issuePairingTicket(), "android", "Xiaomi 17") as CloudGatewayState.PairResult.Success

            testApplication {
                application { configureCloudGateway(state) }

                // 1. Unauthenticated requests rejected
                assertEquals(401, client.post("/v2/health/sync") { setBody("{}") }.status.value)
                assertEquals(401, client.get("/v2/health/summary").status.value)
                assertEquals(401, client.get("/v2/health/detail?domain=sleep_stages").status.value)
                assertEquals(401, client.delete("/v2/health/sync").status.value)

                // 2. Sync upsert from iOS binds authenticated deviceId and drops >90d summary / >30d detail
                val syncResp = client.post("/v2/health/sync") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(
                        syncPayloadJson(
                            today = today,
                            capturedAtMs = fixedNowMs,
                            extraOldSummaryDate = today.minusDays(95),
                            extraOldDetailDate = today.minusDays(35),
                        )
                    )
                }
                assertEquals(200, syncResp.status.value)
                val syncObj = json.parseToJsonElement(syncResp.bodyAsText()).jsonObject
                assertEquals(ios.deviceId, syncObj["deviceId"]!!.jsonPrimitive.content)
                assertEquals(1, syncObj["upsertedSummaries"]!!.jsonPrimitive.int)
                assertEquals(2, syncObj["upsertedDetails"]!!.jsonPrimitive.int)

                // 3. Verify 0600 file permissions & sharded layout isolated from device-context
                val devDir = state.healthSyncStore.deviceDirectory(ios.deviceId)
                val summaryFile = File(devDir, "summaries/$today.json")
                val detailFile = File(devDir, "details/$today/sleep_stages.json")
                assertTrue(summaryFile.isFile, "Expected sharded summary file")
                assertTrue(detailFile.isFile, "Expected sharded detail file")
                assertEquals(
                    PosixFilePermissions.fromString("rw-------"),
                    Files.getPosixFilePermissions(summaryFile.toPath()),
                )
                assertEquals(
                    PosixFilePermissions.fromString("rw-------"),
                    Files.getPosixFilePermissions(detailFile.toPath()),
                )
                assertFalse(File(dir, "gw-fixed/device-context").listFiles().orEmpty().any { it.name.contains("health") })

                // 4. Stale older capturedAtEpochMs does NOT overwrite newer shard (LWW dedup)
                val staleResp = client.post("/v2/health/sync") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(syncPayloadJson(today = today, capturedAtMs = fixedNowMs - 60_000, steps = 1111))
                }
                assertEquals(200, staleResp.status.value)
                val staleObj = json.parseToJsonElement(staleResp.bodyAsText()).jsonObject
                assertEquals(0, staleObj["upsertedSummaries"]!!.jsonPrimitive.int)
                assertEquals(1, staleObj["skippedStaleSummaries"]!!.jsonPrimitive.int)
                assertEquals(2, staleObj["skippedStaleDetails"]!!.jsonPrimitive.int)

                // 5. Cross-device read from macOS & Android sees iOS data
                val macSummary = client.get("/v2/health/summary?days=7") { bearerAuth(mac.token) }
                assertEquals(200, macSummary.status.value)
                val macSummaryObj = json.parseToJsonElement(macSummary.bodyAsText()).jsonObject
                val daysArr = macSummaryObj["days"]!!.jsonArray
                assertEquals(1, daysArr.size)
                assertEquals(9420, daysArr[0].jsonObject["activity"]!!.jsonObject["steps"]!!.jsonPrimitive.int)
                assertEquals(ios.deviceId, daysArr[0].jsonObject["deviceId"]!!.jsonPrimitive.content)

                // 6. includeWorkouts=false strips workouts; workoutId filters workouts_detail
                val noWorkoutSummary = client.get("/v2/health/summary?days=7&includeWorkouts=false") { bearerAuth(android.token) }
                assertEquals(200, noWorkoutSummary.status.value)
                val noWorkoutDay = json.parseToJsonElement(noWorkoutSummary.bodyAsText()).jsonObject["days"]!!.jsonArray[0].jsonObject
                assertFalse(noWorkoutDay.containsKey("workouts"))

                val filteredWorkout = client.get("/v2/health/detail?domain=workouts_detail&date=$today&workoutId=w-run-1") {
                    bearerAuth(android.token)
                }
                assertEquals(200, filteredWorkout.status.value)
                val workoutItems = json.parseToJsonElement(filteredWorkout.bodyAsText()).jsonObject["items"]!!.jsonArray
                assertEquals(1, workoutItems.size)
                val matchedWorkouts = workoutItems[0].jsonObject["payload"]!!.jsonObject["workouts"]!!.jsonArray
                assertEquals(1, matchedWorkouts.size)
                assertEquals("w-run-1", matchedWorkouts[0].jsonObject["id"]!!.jsonPrimitive.content)

                // 7. Invalid domain / date rejected with 400
                assertEquals(400, client.get("/v2/health/detail?domain=unknown_domain") { bearerAuth(mac.token) }.status.value)
                assertEquals(400, client.get("/v2/health/summary?startDate=not-a-date") { bearerAuth(mac.token) }.status.value)

                // 8. Unpairing iOS cascades deletion of its health sync shards
                assertTrue(state.unpairDevice(ios.deviceId))
                assertFalse(devDir.exists())
                val afterUnpair = client.get("/v2/health/summary?days=7") { bearerAuth(mac.token) }
                assertEquals(0, json.parseToJsonElement(afterUnpair.bodyAsText()).jsonObject["days"]!!.jsonArray.size)
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `Cloud Agent health tools read cache explain offline window honestly and passthrough to online iOS`() = runBlocking {
        val dir = Files.createTempDirectory("health-tools").toFile()
        val kernel = CloudAgentKernel(dir, dummyModelClient(), masterSecretOverride = "health-tool-secret")
        try {
            val ios = kernel.gatewayState.pairDevice(
                kernel.gatewayState.issuePairingTicket(),
                "ios",
                "iPhone 18 Pro",
            ) as CloudGatewayState.PairResult.Success
            val iosDevice = kernel.gatewayState.loadDevicesStrict().first { it.id == ios.deviceId }
            val today = Instant.ofEpochMilli((kernel.gatewayState.clockEpochSeconds() * 1_000.0).toLong())
                .atZone(ZoneOffset.UTC)
                .toLocalDate()
            val nowMs = System.currentTimeMillis()

            // Upsert today's summary & sleep detail into Cloud HealthSyncStore
            val req = json.decodeFromString(
                app.amber.cloud.gateway.HealthSyncRequestDto.serializer(),
                syncPayloadJson(today = today, capturedAtMs = nowMs),
            )
            val upsert = kernel.gatewayState.healthSyncStore.upsert(iosDevice, req)
            assertTrue(upsert is HealthSyncStore.UpsertOutcome.Accepted)

            // 1. Non-owner rejected
            val denied = kernel.toolRegistry.executeGate(
                "health_summary_read",
                buildJsonObject { put("days", 7) },
                scope = ExecutionScope.SUBAGENT,
                principal = null,
            ).jsonObject
            assertEquals("false", denied["ok"]!!.jsonPrimitive.content)

            // 2. Owner reads within cache window -> served from cloud_cache
            val cached = kernel.toolRegistry.executeGate(
                "health_summary_read",
                buildJsonObject { put("days", 7) },
                scope = ExecutionScope.MAIN_AGENT,
                principal = CloudPrincipal.OwnerUser("owner", "native"),
            ).jsonObject
            assertEquals("true", cached["ok"]!!.jsonPrimitive.content)
            assertEquals("cloud_cache", cached["source"]!!.jsonPrimitive.content)
            assertEquals(1, cached["days"]!!.jsonArray.size)

            // 3. Out-of-window detail query (>30d ago) when iOS offline -> honest offline coverage note
            val oldDate = today.minusDays(45).toString()
            val offlineDetail = kernel.toolRegistry.executeGate(
                "health_detail_read",
                buildJsonObject {
                    put("domain", "sleep_stages")
                    put("date", oldDate)
                },
                scope = ExecutionScope.MAIN_AGENT,
                principal = CloudPrincipal.OwnerUser("owner", "native"),
            ).jsonObject
            assertEquals("true", offlineDetail["ok"]!!.jsonPrimitive.content)
            assertEquals("true", offlineDetail["outsideCacheWindow"]!!.jsonPrimitive.content)
            assertEquals("offline", offlineDetail["ios_live_fallback"]!!.jsonPrimitive.content)
            assertTrue(offlineDetail["coverage_note"]!!.jsonPrimitive.content.contains("30"))

            // 4. Online consented iOS device -> out-of-window query passes through via DeviceToolMailbox
            val capRes = kernel.gatewayState.deviceToolMailbox.updateCapabilities(
                iosDevice,
                DeviceCapabilitiesRequest(
                    protocol = "device-tool/1",
                    appVersion = "1.2.0",
                    platform = "ios",
                    tools = listOf("health_summary_read", "health_detail_read"),
                    consent = mapOf("health" to true),
                ),
            )
            assertTrue(capRes.isSuccess)

            // Start long-poll waiter simulating online iOS
            val iosPoller = async {
                val calls = kernel.gatewayState.deviceToolMailbox.pollCalls(iosDevice, waitSeconds = 5)
                assertEquals(1, calls.size)
                assertEquals("health_detail_read", calls[0].tool)
                assertEquals(oldDate, calls[0].args["date"]!!.jsonPrimitive.content)
                kernel.gatewayState.deviceToolMailbox.submitResult(
                    device = iosDevice,
                    callId = calls[0].callId,
                    request = DeviceCallResultRequest(
                        status = "ok",
                        result = buildJsonObject {
                            put("ok", true)
                            put("domain", "sleep_stages")
                            put("date", oldDate)
                            put("live_marker", "from_ios_healthkit")
                        },
                        durationMs = 42,
                    ),
                )
            }
            delay(50)

            val livePassthrough = kernel.toolRegistry.executeGate(
                "health_detail_read",
                buildJsonObject {
                    put("domain", "sleep_stages")
                    put("date", oldDate)
                },
                scope = ExecutionScope.MAIN_AGENT,
                principal = CloudPrincipal.OwnerUser("owner", "native"),
            ).jsonObject
            iosPoller.await()

            assertEquals("true", livePassthrough["ok"]!!.jsonPrimitive.content)
            assertEquals("ios_live_passthrough", livePassthrough["source"]!!.jsonPrimitive.content)
            assertEquals("succeeded", livePassthrough["ios_live_fallback"]!!.jsonPrimitive.content)
            assertEquals(
                "from_ios_healthkit",
                livePassthrough["live_result"]!!.jsonObject["live_marker"]!!.jsonPrimitive.content,
            )
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}

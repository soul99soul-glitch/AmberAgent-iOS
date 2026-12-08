package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.SyncTodoItem
import app.amber.cloud.gateway.TodoSyncStore
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.DeviceContextPrepTriggerSource
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.L2EvaluationRequest
import app.amber.cloud.proactive.ProactiveFeedbackAction
import app.amber.cloud.proactive.ProactiveFollowupCandidate
import app.amber.cloud.proactive.ProactiveFollowupStore
import app.amber.cloud.proactive.ProactiveInsightCheckinSource
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveTriggerSignal
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.proactive.TriggerCategory
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class ProactiveAntiSpamAndInsightTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val shanghai = ZoneId.of("Asia/Shanghai")

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute).atZone(shanghai).toInstant().toEpochMilli()

    private fun closeKernel(kernel: CloudAgentKernel) = runBlocking {
        kernel.stopProactiveLoop()
        kernel.nativeDialogue.closeAndJoin()
        kernel.conversationTagger.closeAndJoin()
        kernel.supertagStore.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
    }

    @Test
    fun `slow insight leaves deterministic polling running and cannot send after quiet hours start`() = runBlocking {
        val dir = Files.createTempDirectory("proactive-insight-poll").toFile()
        val now = AtomicReference(epochMsAt(2026, 12, 12, 22, 58))
        val modelStarted = CompletableDeferred<Unit>()
        val modelReply = CompletableDeferred<UIMessage>()
        val todoPush = CompletableDeferred<PushMessagePayload>()
        val kernel = CloudAgentKernel(dir, CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_insight_context>") }) {
                modelStarted.complete(Unit)
                modelReply.await()
            } else UIMessage.assistant("{}")
        }, masterSecretOverride = "insight-poll", clockMs = { now.get() })
        try {
            val paired = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(paired.deviceId)!!
            kernel.proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now.get())
            kernel.gatewayState.pushSender = PushSender { payload ->
                todoPush.complete(payload)
                Result.success(Unit)
            }
            val remindAt = epochMsAt(2026, 12, 12, 22, 59)
            kernel.gatewayState.todoSyncStore.mergeBatch(device, listOf(
                SyncTodoItem(id = "late-train", title = "带上车票", status = "open", remindAtMs = remindAt, updatedAtMs = now.get()),
            ))
            kernel.startProactiveLoop(pollIntervalMs = 20)
            withTimeout(5_000) { modelStarted.await() }
            now.set(remindAt)
            assertEquals("带上车票", withTimeout(5_000) { todoPush.await() }.title)
            now.set(epochMsAt(2026, 12, 12, 23, 0))
            modelReply.complete(UIMessage.assistant(
                """{"should_send":true,"category":"timely_care","topic_key":"慢洞察","title":"刚好想起你","body":"今天事情都办妥了，今晚早点休息。"}""",
            ))
            withTimeout(5_000) {
                while (kernel.proactiveRunHistoryStore.recent().none {
                    it.topicKey.startsWith("insight:") && it.outcome == "suppressed_quiet_hours"
                }) delay(20)
            }
            assertTrue(kernel.orchestrationStore.dialogue.page(after = 0, limit = 100).items.none {
                it.proactive?.sourceLabel == "洞察留言"
            })
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    private fun pairIosWithPush(
        kernel: CloudAgentKernel,
        name: String = "Owner iPhone",
        pushToken: String = "apns-token-p0-001",
    ): CloudGatewayState.PairResult.Success {
        val paired = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", name) as CloudGatewayState.PairResult.Success
        val device = kernel.gatewayState.findDeviceById(paired.deviceId)!!
        val (status, _) = kernel.gatewayState.registerPushToken(device, pushToken, "production")
        assertEquals(200, status)
        return paired
    }

    @Test
    fun `P0-2 routine meeting zero spam CJK bigram recall template rejection single-line no-memory reminder and 7d dismiss mute`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p02-antispam").toFile()
        val l2Calls = AtomicInteger(0)
        val l2SummaryResponse = AtomicReference(
            """{"noteworthy":true,"urgency":4,"importance":4,"actionable":true,"recommended_channel":"im_direct","summary":"记得带上发布会演示机和翻页笔，提前确认电量。"}"""
        )
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val model = CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_signal>") }) {
                l2Calls.incrementAndGet()
            }
            UIMessage.assistant(l2SummaryResponse.get())
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p02-secret")
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(pulseEnabled = false)
            val ios = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(ios.deviceId)!!
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            // 1. CJK 2-gram tokenization correctly matches Chinese title without whitespace
            val terms = DeviceContextPrepTriggerSource.tokenizeQueryTerms("「一彩预占，12月8日科技园篮球馆」12月手机新品发布会 - 内容彩排")
            assertTrue("发布" in terms && "布会" in terms, "CJK 2-gram 必须拆出 '发布' 与 '布会': $terms")
            assertTrue(DeviceContextPrepTriggerSource.isRelevantMemory("发布会前记得检查演示机和翻页笔", terms))
            assertFalse(DeviceContextPrepTriggerSource.isRelevantMemory("今天中午吃牛肉面", terms))

            // 2. Recurring routine meeting across Day 1 and Day 2 with no agenda/material change -> 0 output, 0 L2 calls
            val day1Now = epochMsAt(2026, 12, 8, 13, 40)
            val day1Start = day1Now + 20 * 60_000L
            val day2Now = epochMsAt(2026, 12, 9, 13, 40)
            val day2Start = day2Now + 20 * 60_000L
            val routineSeries = "abcdef0123456789"
            for ((now, start) in listOf(day1Now to day1Start, day2Now to day2Start)) {
                val payload = """
                    {
                      "capturedAtEpochMs": $now,
                      "ttlSeconds": 86400,
                      "domains": {
                        "calendarUpcoming": {
                          "items": [
                            {"title":"玄戒x 影像专项讨论","startMs":$start,"endMs":${start + 30 * 60_000L},"allDay":false,"routine":true,"seriesKey":"$routineSeries","notesSummary":"例行确认本周进度"}
                          ]
                        }
                      }
                    }
                """.trimIndent()
                assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                    kernel.gatewayState.deviceContextStore.putRawJson(device, payload.toByteArray(), now)
                )
                assertTrue(kernel.runProactiveCycle(nowOverrideMs = now).isEmpty())
            }
            assertEquals(0, l2Calls.get(), "常规周期例会无变化连续两天必须 0 产出、0 L2 调用")

            val revisedAt = day2Now + 60_000L
            val revisedAgenda = """
                {"capturedAtEpochMs":$revisedAt,"ttlSeconds":86400,"domains":{"calendarUpcoming":{"items":[
                    {"title":"玄戒x 影像专项讨论","startMs":$day2Start,"endMs":${day2Start + 30 * 60_000L},"allDay":false,"routine":true,"seriesKey":"$routineSeries","notesSummary":"确认延期的联调窗口"}
                ]}}}
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, revisedAgenda.toByteArray(), revisedAt),
            )
            val revised = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(nowOverrideMs = revisedAt).single())
            assertTrue(revised.card.markdownBody.contains("确认延期的联调窗口"))
            assertEquals(0, l2Calls.get())

            // 3. Non-routine Chinese title WITH memory -> CJK 2-gram recalls memory, calls L2 once, active APNs push with readable title
            kernel.memoryStore.upsertMemory("12月手机新品发布会前记得检查演示机、翻页笔和备用电源")
            val rehearsalNow = epochMsAt(2026, 12, 9, 17, 40)
            val rehearsalStart = rehearsalNow + 20 * 60_000L
            val rehearsalPayload = """
                {
                  "capturedAtEpochMs": $rehearsalNow,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"「一彩预占」12月手机新品发布会 - 内容彩排","startMs":$rehearsalStart,"endMs":${rehearsalStart + 60 * 60_000L},"allDay":false,"routine":false,"location":"科技园篮球馆"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, rehearsalPayload.toByteArray(), rehearsalNow)
            )
            val rehearsalSignals = kernel.deviceContextPrepTriggerSource.pollAll(rehearsalNow)
            val rehearsalSig = assertIs<ProactiveTriggerSignal.UpcomingEventPrepSignal>(rehearsalSignals.single())
            assertEquals(1, rehearsalSig.recalledMemories.size, "中文长标题应通过 CJK 2-gram 召回含发布会记忆")

            val rehearsalCycle = kernel.runProactiveCycle(nowOverrideMs = rehearsalNow)
            val pushedWithMem = assertIs<ProactiveRunResult.PushedAtL3>(rehearsalCycle.single())
            assertEquals(1, l2Calls.get())
            assertFalse(pushedWithMem.restraintVerdict.silentDelivery, "轨道一非例会临近提醒应默认 active 推送")
            assertEquals("active", capturedPushes.last().interruptionLevel)
            assertTrue(capturedPushes.last().title.contains("发布会"))

            // Duplicate poll 2 minutes later -> dropped by prep:v2 14d rolling dedup, 0 extra L2 calls
            val dupCycle = kernel.runProactiveCycle(nowOverrideMs = rehearsalNow + 120_000L)
            assertIs<ProactiveRunResult.DroppedAtL1>(dupCycle.single())
            assertEquals(1, l2Calls.get())

            // 4. Non-routine event WITHOUT memory -> 1-line deterministic light reminder (skipL2=true, 0 L2 calls, no 1/2/3 template)
            val dentistNow = epochMsAt(2026, 12, 10, 14, 40)
            val dentistStart = dentistNow + 20 * 60_000L
            val dentistPayload = """
                {
                  "capturedAtEpochMs": $dentistNow,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"牙科复查预约","startMs":$dentistStart,"endMs":${dentistStart + 45 * 60_000L},"allDay":false,"routine":false,"location":"望京口腔医院"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, dentistPayload.toByteArray(), dentistNow)
            )
            val dentistCycle = kernel.runProactiveCycle(nowOverrideMs = dentistNow)
            val pushedLight = assertIs<ProactiveRunResult.PushedAtL3>(dentistCycle.single())
            assertTrue(pushedLight.l1Delta.skipL2)
            assertEquals(1, l2Calls.get(), "无记忆非例会只发 1 行确定性轻提醒，不调用 L2")
            assertTrue(pushedLight.card.markdownBody.contains("望京口腔医院"))
            assertFalse(pushedLight.card.markdownBody.contains("1. 明确目标"))
            assertFalse(pushedLight.restraintVerdict.silentDelivery)

            // 5. L2 judge deterministically blocks template padding ("1. 明确目标 2. 列出卡点 3. 会后出纪要")
            val templateJudge = CloudProactiveL2Judge(CloudModelClient { _, _ ->
                UIMessage.assistant(
                    """{"noteworthy":true,"urgency":4,"importance":4,"actionable":true,"recommended_channel":"im_direct","summary":"1. 明确目标 2. 列出卡点 3. 会后出纪要"}"""
                )
            })
            val templateScore = templateJudge.evaluate(
                L2EvaluationRequest("sig-tpl", TriggerCategory.EXTERNAL_SENSOR, "prep:event:abc", "会前")
            )
            assertFalse(templateScore.noteworthy, "模板凑数回复必须被强制拦截为 noteworthy=false")

            // 6. Clicking DISMISS ("忽略") on a starred recurring series mutes its topicKey for 7 days
            val starredSeries = "1122334455667788"
            val sDay1 = epochMsAt(2026, 12, 11, 10, 40)
            val sDay2 = epochMsAt(2026, 12, 12, 10, 40)
            val starred1Payload = """
                {
                  "capturedAtEpochMs": $sDay1,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"标星项目同步","startMs":${sDay1 + 20 * 60_000L},"endMs":${sDay1 + 50 * 60_000L},"allDay":false,"routine":true,"important":true,"seriesKey":"$starredSeries"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, starred1Payload.toByteArray(), sDay1)
            )
            val starredPushed = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(nowOverrideMs = sDay1).single())
            val fb = kernel.applyProactiveFeedback(
                signalId = starredPushed.l1Delta.signalId,
                action = ProactiveFeedbackAction.DISMISS,
                nowEpochMs = sDay1 + 60_000L,
            )
            assertIs<CloudAgentKernel.ProactiveFeedbackResult.Applied>(fb)
            assertNotNull(fb.mutedUntilEpochMs, "会前主题点忽略必须按 seriesKey 静音 7 天")

            val starred2Payload = """
                {
                  "capturedAtEpochMs": $sDay2,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"标星项目同步","startMs":${sDay2 + 20 * 60_000L},"endMs":${sDay2 + 50 * 60_000L},"allDay":false,"routine":true,"important":true,"seriesKey":"$starredSeries"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, starred2Payload.toByteArray(), sDay2)
            )
            val starred2Suppressed = assertIs<ProactiveRunResult.SuppressedAtGate>(kernel.runProactiveCycle(nowOverrideMs = sDay2).single())
            assertIs<RestraintVerdict.DeferredByBudget>(starred2Suppressed.restraintVerdict)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P0-3 TodoDeadlineTriggerSource extracts Chinese date and eve prep fires once active and honors quiet hours`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p03-todo").toFile()
        val l2Calls = AtomicInteger(0)
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val model = CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_signal>") }) {
                l2Calls.incrementAndGet()
            }
            UIMessage.assistant("{}")
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p03-secret")
        try {
            val ios = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(ios.deviceId)!!
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            val merge = kernel.gatewayState.todoSyncStore.mergeBatch(
                device,
                listOf(
                    SyncTodoItem(
                        id = "todo-checkup-1",
                        title = "12月13日（周日）京东门诊体检",
                        notes = "前一晚 22:00 后禁食禁水；带身份证和医保卡",
                        status = "open",
                        dueAtMs = null,
                        updatedAtMs = epochMsAt(2026, 12, 8, 10, 0),
                    ),
                    SyncTodoItem(
                        id = "todo-done-1",
                        title = "12月13日已完成事项",
                        status = "done",
                        updatedAtMs = epochMsAt(2026, 12, 8, 10, 0),
                    ),
                ),
            )
            assertIs<TodoSyncStore.BatchOutcome.Merged>(merge)

            // More than 48h ahead (Dec 10 10:00) -> 0 signals
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 10, 10, 0)).isEmpty())

            // Quiet hours inside 48h window (Dec 12 01:00) -> 0 signals
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 12, 1, 0)).isEmpty())

            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 12, 20, 59)).isEmpty())
            // The 22:00 prep starts the night before. Remind at 21:00, and retry inside the window after a budget deferral.
            val triggerNow = epochMsAt(2026, 12, 12, 21, 0)
            val gate = kernel.proactiveEngine.restraintGate
            gate.updateConfig(dailyMaxPushes = 1, nowEpochMs = triggerNow)
            assertIs<RestraintVerdict.AllowedToPush>(gate.evaluateAndConsume(
                topicKey = "test:earlier-reminder", summary = "另一条提醒", score = 20, noteworthy = true, nowEpochMs = triggerNow,
            ))
            val deferred = assertIs<ProactiveRunResult.SuppressedAtGate>(kernel.runProactiveCycle(nowOverrideMs = triggerNow).single())
            assertIs<RestraintVerdict.DeferredByBudget>(deferred.restraintVerdict)
            assertTrue(capturedPushes.isEmpty())
            gate.updateConfig(dailyMaxPushes = 5, nowEpochMs = triggerNow)
            val cycle1 = kernel.runProactiveCycle(nowOverrideMs = triggerNow)
            val pushed = assertIs<ProactiveRunResult.PushedAtL3>(cycle1.single())
            assertEquals(0, l2Calls.get(), "Todo 临期提醒走轨道一确定性链路，0 L2 调用")
            assertEquals(0, kernel.proactiveEngine.metrics().l2ModelCallCount, "ProactiveEngine L2 调用计数必须为 0")
            assertEquals("todo:due:todo-checkup-1:2026-12-13", pushed.l1Delta.topicKey)
            assertFalse(pushed.restraintVerdict.silentDelivery, "Todo 临期提醒必须默认 active 推送")
            assertTrue(pushed.card.markdownBody.contains("前一晚 22:00 后禁食禁水"))
            assertEquals(1, capturedPushes.size)

            assertIs<TodoSyncStore.BatchOutcome.Merged>(kernel.gatewayState.todoSyncStore.mergeBatch(device, listOf(
                SyncTodoItem(id = "todo-evening", title = "12月15日交稿", notes = "18:00截止", status = "open", updatedAtMs = triggerNow),
            )))
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 13, 17, 59)).none())
            val evening = assertIs<ProactiveTriggerSignal.TodoDeadlineSignal>(
                kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 13, 18, 0)).single(),
            )
            assertEquals(epochMsAt(2026, 12, 15, 18, 0), evening.dueAtMs)
            assertEquals("active", capturedPushes.single().interruptionLevel)
            assertTrue(capturedPushes.single().title.contains("京东门诊体检"))

            // Subsequent cycle -> deduplicated at L1, never repeats
            val cycle2 = kernel.runProactiveCycle(nowOverrideMs = triggerNow + 10 * 60_000L)
            assertIs<ProactiveRunResult.DroppedAtL1>(cycle2.single())
            assertEquals(1, capturedPushes.size)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P0-4 P0-5 P0-6 followups route insight 4D gate caps cooldown pushHidePreview and heartbeat no_due_loop observability`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p04-insight").toFile()
        val modelCalls = AtomicInteger(0)
        val modelReply = AtomicReference(
            """{"should_send":true,"category":"unclosed_followup","topic_key":"体检禁食提醒","title":"明儿体检别忘禁食","body":"明早要去京东门诊体检啦，今晚十点后别再吃喝，身份证顺手装包里。","followup_id":"fu_checkup_1"}"""
        )
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val nowRef = AtomicReference(epochMsAt(2026, 12, 12, 10, 0))
        val model = CloudModelClient { _, tools ->
            assertTrue(tools.isEmpty(), "洞察留言模型调用不得携带外部工具")
            modelCalls.incrementAndGet()
            UIMessage.assistant(modelReply.get())
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p04-secret", clockMs = { nowRef.get() })
        try {
            val ios = pairIosWithPush(kernel)
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }
            kernel.proactiveEngine.restraintGate.updateConfig(
                heartbeatIntervalMinutes = 30,
                nowEpochMs = nowRef.get(),
            )

            // 1. POST /v2/proactive/followups enforces auth + stores bounded candidates; PATCH pushHidePreview persists
            testApplication {
                application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }

                assertEquals(401, client.post("/v2/proactive/followups") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"candidates":[]}""")
                }.status.value)

                val beyondTtl = nowRef.get() + 31L * 86_400_000L
                assertEquals(400, client.post("/v2/proactive/followups") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"candidates":[{"id":"too-far","subject":"确认时间","windowStartMs":$beyondTtl,"windowEndMs":$beyondTtl,"expiresAtMs":$beyondTtl}]}""")
                }.status.value)

                val winStart = epochMsAt(2026, 12, 12, 9, 0)
                val winEnd = epochMsAt(2026, 12, 12, 22, 0)
                val uploadRes = client.post("/v2/proactive/followups") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(
                        """
                        {
                          "candidates": [
                            {
                              "id": "fu_checkup_1",
                              "kind": "care_checkin",
                              "subject": "12月13日京东门诊体检",
                              "contextHint": "前一晚22点后禁食禁水，带身份证",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd,
                              "needsWebCheck": false,
                              "sourceEpisodeId": "ep_001"
                            },
                            {
                              "id": "fu_trip_2",
                              "kind": "commitment",
                              "subject": "下周出差机票确认",
                              "contextHint": "需要确认周二早班机时间",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd
                            },
                            {
                              "id": "fu_extra_3",
                              "kind": "care_checkin",
                              "subject": "补充第三条线索",
                              "contextHint": "测试单日 2 条上限",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd
                            }
                          ]
                        }
                        """.trimIndent()
                    )
                }
                assertEquals(200, uploadRes.status.value)
                val uploadJson = json.parseToJsonElement(uploadRes.bodyAsText()).jsonObject
                assertEquals(true, uploadJson["ok"]!!.jsonPrimitive.boolean)
                assertEquals(3, uploadJson["accepted"]!!.jsonPrimitive.int)

                val listRes = client.get("/v2/proactive/followups") { bearerAuth(ios.token) }
                assertEquals(200, listRes.status.value)
                assertEquals(3, json.parseToJsonElement(listRes.bodyAsText()).jsonObject["candidates"]!!.jsonArray.size)
                assertEquals(3, ProactiveFollowupStore(dir.resolve("proactive")).listDue(nowRef.get()).size)

                // Toggle pushHidePreview via PATCH /v2/proactive/restraint
                val patchHide = client.patch("/v2/proactive/restraint") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"pushHidePreview":true}""")
                }
                assertEquals(200, patchHide.status.value)
                assertEquals(true, json.parseToJsonElement(patchHide.bodyAsText()).jsonObject["restraint"]!!.jsonObject["pushHidePreview"]!!.jsonPrimitive.boolean)

                // Reset back to false for readable title verification first
                assertEquals(200, client.patch("/v2/proactive/restraint") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"pushHidePreview":false}""")
                }.status.value)
            }

            // 2. Quiet hours (23:30) -> 0 output, 0 model calls
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(epochMsAt(2026, 12, 12, 23, 30)).isEmpty())
            assertEquals(0, modelCalls.get())

            // 3. Banned template phrase ("我注意到...") -> dropped silently
            modelReply.set("""{"should_send":true,"category":"timely_care","topic_key":"模板测试","title":"温馨提醒","body":"我注意到您明天有体检，希望对你有帮助。"}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(epochMsAt(2026, 12, 12, 9, 0)).isEmpty())
            assertEquals(1, modelCalls.get())

            // 4. should_send=false -> silent leave blank (after 30m heartbeat interval)
            modelReply.set("""{"should_send":false,"category":"timely_care","topic_key":"","title":"","body":""}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(epochMsAt(2026, 12, 12, 9, 30)).isEmpty())
            assertEquals(2, modelCalls.get())

            // 5. Valid natural insight #1 at 10:00 -> pushed, sourceLabel="洞察留言", followup consumed
            modelReply.set("""{"should_send":true,"category":"unclosed_followup","topic_key":"体检禁食提醒","title":"明儿体检别忘禁食","body":"明早要去京东门诊体检啦，今晚十点后别再吃喝，身份证顺手装包里。","followup_id":"fu_checkup_1"}""")
            val t1 = epochMsAt(2026, 12, 12, 10, 0)
            nowRef.set(t1)
            val res1 = kernel.runProactiveCycle(nowOverrideMs = t1)
            val pushed1 = assertIs<ProactiveRunResult.PushedAtL3>(res1.single())
            assertEquals("明儿体检别忘禁食", pushed1.card.title)
            val stored1 = assertNotNull(kernel.orchestrationStore.dialogue.findEvent("proactive:${pushed1.l1Delta.signalId}"))
            assertEquals("洞察留言", stored1.proactive?.sourceLabel)
            assertFalse(kernel.proactiveFollowupStore.listDue(t1).any { it.id == "fu_checkup_1" }, "已消费的 followup 必须标记 consumed")

            // 6. Within 3h cooldown (11:30, +1.5h) -> 0 output, 0 additional model calls
            val callsAfterFirst = modelCalls.get()
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(t1 + 90 * 60_000L).isEmpty())
            assertEquals(callsAfterFirst, modelCalls.get(), "3 小时冷却期内不得调用模型或发射第二条洞察")

            // 7. After 3h cooldown (13:30) with pushHidePreview=true -> insight #2 pushes with generic lockscreen fallback
            kernel.proactiveEngine.restraintGate.updateConfig(pushHidePreview = true, nowEpochMs = t1 + 210 * 60_000L)
            modelReply.set("""{"should_send":true,"category":"cross_source","topic_key":"出差机票确认","title":"周二航班早点定","body":"下周二早班机时间还没落定，趁今天有空顺手确认下舱位。","followup_id":"fu_trip_2"}""")
            val t2 = t1 + 210 * 60_000L
            nowRef.set(t2)
            val res2 = kernel.runProactiveCycle(nowOverrideMs = t2)
            assertIs<ProactiveRunResult.PushedAtL3>(res2.single())
            assertEquals("Amber 主动提醒", capturedPushes.last().title)
            assertEquals("点击查看提醒详情", capturedPushes.last().body)

            // 8. After 2 insights today, even +4h later (17:30) -> blocked by <= 2/day cap with 0 model calls!
            val callsAfterSecond = modelCalls.get()
            modelReply.set("""{"should_send":true,"category":"timely_care","topic_key":"第三条洞察","title":"第三条","body":"不应触发。"}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(t2 + 4 * 3_600_000L).isEmpty())
            assertEquals(callsAfterSecond, modelCalls.get(), "达到每日 2 条洞察上限后不得再调用模型")

            // 9. P0-6: HeartbeatDigOrchestrator updates heartbeatLastCheckAtMs & heartbeatLastOutcome even on no_due_loop (0 digs consumed)
            val hbCheckAt = t2 + 4 * 3_600_000L
            val hbOutcome = assertIs<HeartbeatTickOutcome.Skipped>(kernel.runHeartbeatDigTick(hbCheckAt))
            assertEquals("no_due_loop", hbOutcome.reason)
            val gateSnap = kernel.proactiveEngine.restraintGate.statusSnapshot(hbCheckAt)
            assertEquals(hbCheckAt, gateSnap.heartbeatLastCheckAtMs, "即使 no_due_loop 也必须更新 heartbeatLastCheckAtMs")
            assertEquals("no_due_loop", gateSnap.heartbeatLastOutcome)
            assertEquals(0, gateSnap.heartbeatDigsToday, "no_due_loop 不得消耗 dig 额度")

            // 10. P0-6: SLF4J provider is active (not NOP) and CommitmentExtractor errors persist to diagnostic_events
            val slf4jProvider = org.slf4j.LoggerFactory.getILoggerFactory()::class.java.name
            assertFalse(slf4jProvider.contains("NOPLoggerFactory"), "cloud-daemon 必须绑定真实 SLF4J provider，实际: $slf4jProvider")
            val brokenDir = Files.createTempDirectory("proactive-p06-diag").toFile()
            val brokenKernel = CloudAgentKernel(
                dataDir = brokenDir,
                modelClient = CloudModelClient { _, _ -> error("simulated_upstream_503") },
                masterSecretOverride = "p06-secret",
                clockMs = { hbCheckAt },
            )
            try {
                val conv = app.amber.core.model.Conversation(
                    id = app.amber.cloud.channel.PRIMARY_CONVERSATION_ID,
                    assistantId = app.amber.core.model.DEFAULT_ASSISTANT_ID,
                    title = "主时间线",
                    messageNodes = emptyList(),
                )
                brokenKernel.conversationStorage.saveConversation(conv)
                assertTrue(
                    brokenKernel.commitmentExtractor.enqueue(
                        conversationId = app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                        userText = "明天上午10点提醒我交周报",
                        assistantText = "好的，我记下了",
                    )
                )
                brokenKernel.commitmentExtractor.awaitIdle()
                val diagEvents = brokenKernel.orchestrationStore.listSqliteDiagnosticEvents(
                    app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                    limit = 50,
                )
                assertTrue(
                    diagEvents.any { it.kind == "commitment_extractor_error" && it.detail.contains("IllegalStateException") },
                    "CommitmentExtractor 异常必须写入 diagnostic_events，实际: $diagEvents",
                )
                assertFalse(diagEvents.any { it.detail.contains("simulated_upstream_503") })
            } finally {
                closeKernel(brokenKernel)
                brokenDir.deleteRecursively()
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}

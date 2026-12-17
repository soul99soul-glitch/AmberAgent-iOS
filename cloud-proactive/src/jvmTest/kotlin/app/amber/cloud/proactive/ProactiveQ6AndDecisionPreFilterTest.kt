package app.amber.cloud.proactive

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ProactiveQ6AndDecisionPreFilterTest {
    private val zoneId = ZoneId.of("Asia/Shanghai")
    private val json = Json { ignoreUnknownKeys = true }

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute)
            .atZone(zoneId)
            .toInstant()
            .toEpochMilli()

    @Test
    fun insightDefaultsAndSilentLimits() {
        val dir = Files.createTempDirectory("gate-legacy").toFile()
        try {
            val state = File(dir, "gate.json")
            for ((raw, expected) in listOf("{}" to 30, """{"heartbeatIntervalMinutes":0}""" to 0,
                """{"heartbeatIntervalMinutes":"oops"}""" to 0,
                """{"heartbeatIntervalMinutes":-1}""" to 0, """{"heartbeatIntervalMinutes":45}""" to 45)) {
                state.writeText(raw)
                assertEquals(expected, ProactiveRestraintGate(persistenceFile = state).heartbeatConfig.intervalMinutes)
            }
            val gate = ProactiveRestraintGate(budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 1, dailyMaxNotifications = 0))
            val now = epochMsAt(2026, 12, 12, 12, 0)
            fun evaluate(key: String, score: Int) = gate.evaluateAndConsume("insight:$key", "summary", score, true, now,
                insight = true, allowMorningBuffer = false, preferActiveDelivery = true)
            val passive = assertIs<RestraintVerdict.AllowedToPush>(evaluate("one", 12))
            assertTrue(passive.silentDelivery && !passive.silentNoteOnly)
            assertIs<RestraintVerdict.DroppedLowScore>(evaluate("two", 0))
            assertTrue(assertIs<RestraintVerdict.AllowedToPush>(evaluate("three", 12)).silentNoteOnly)
            assertEquals(1, gate.statusSnapshot(now).pushesToday)
            assertEquals(0, gate.statusSnapshot(now).notificationsToday)
            assertTrue(gate.drainBufferedPulseItems().isEmpty())
        } finally { dir.deleteRecursively() }
    }

    // -----------------------------------------------------------------
    // 1. Q6: 发现/静默便签 与 推送通知解耦
    // -----------------------------------------------------------------

    @Test
    fun `quiet hours and push cooldown suppress outbound push but persist silent discovery notes without charging push budget`() {
        val dir = Files.createTempDirectory("q6-decouple-gate").toFile()
        val file = File(dir, "restraint-gate.json")
        try {
            val gate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(enabled = true, zoneId = zoneId),
                budgetConfig = InterruptionBudgetConfig(
                    dailyMaxPushes = 1,
                    topicCooldownMs = 2 * 3_600_000L,
                    zoneId = zoneId,
                ),
                persistenceFile = file,
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            )
            val quietNight = epochMsAt(2026, 12, 16, 23, 30)
            val daytime = epochMsAt(2026, 12, 17, 10, 0)

            // 1. 免打扰时段：抑制强推，但仍静默落盘便签，且 0 强推额扣除
            val quietVerdict = gate.evaluateAndConsume(
                topicKey = "watchtower:release",
                summary = "仓库发布了 v2.0 正式版",
                score = 20,
                noteworthy = true,
                nowEpochMs = quietNight,
                signalId = "sig_quiet_note",
                title = "仓库新版本",
            )
            val supQuiet = assertIs<RestraintVerdict.SuppressedQuietHours>(quietVerdict)
            assertTrue(supQuiet.silentDiscoveryRecorded)
            assertEquals(0, gate.statusSnapshot(quietNight).pushesToday)
            assertEquals(0, gate.statusSnapshot(quietNight).notificationsToday)
            assertEquals(1, gate.statusSnapshot(quietNight).silentNotesCount)
            assertEquals("quiet_hours", gate.listSilentDiscoveries().single().suppressionReason)

            // 2. 白天高分发现正常触发强推送，扣减 1 次日额
            val dayPush = gate.evaluateAndConsume(
                topicKey = "watchtower:release",
                summary = "高优先级线上告警",
                score = 22,
                noteworthy = true,
                nowEpochMs = daytime,
                signalId = "sig_day_push",
                title = "线上告警",
            )
            val allowed = assertIs<RestraintVerdict.AllowedToPush>(dayPush)
            assertFalse(allowed.silentDelivery)
            assertFalse(allowed.silentNoteOnly)
            assertEquals(1, gate.statusSnapshot(daytime).pushesToday)
            assertEquals(1, gate.statusSnapshot(daytime).notificationsToday)

            // 3. 同话题处于推送冷却期：仅抑制强推，发现仍静默落盘便签且不扣强推额
            val cooldownVerdict = gate.evaluateAndConsume(
                topicKey = "watchtower:release",
                summary = "冷却期内的补充变更",
                score = 16,
                noteworthy = true,
                nowEpochMs = daytime + 10 * 60_000L,
                signalId = "sig_cooldown_note",
                title = "冷却期变更",
            )
            val deferredCooldown = assertIs<RestraintVerdict.DeferredByBudget>(cooldownVerdict)
            assertTrue(deferredCooldown.silentDiscoveryRecorded)
            assertEquals(1, gate.statusSnapshot(daytime).pushesToday)
            assertEquals(2, gate.listSilentDiscoveries().size)
            assertEquals("topic_cooldown", gate.listSilentDiscoveries().first().suppressionReason)

            // 4. 另一话题因日预算耗尽被抑制强推：仍记录静默便签
            val budgetVerdict = gate.evaluateAndConsume(
                topicKey = "watchtower:pricing",
                summary = "定价页发生变动",
                score = 18,
                noteworthy = true,
                nowEpochMs = daytime + 15 * 60_000L,
                signalId = "sig_budget_note",
                title = "定价变动",
            )
            val deferredBudget = assertIs<RestraintVerdict.DeferredByBudget>(budgetVerdict)
            assertTrue(deferredBudget.silentDiscoveryRecorded)
            assertEquals(3, gate.listSilentDiscoveries().size)
            assertEquals("daily_budget", gate.listSilentDiscoveries().first().suppressionReason)

            // 5. 被用户显式静音的话题：不写入静默发现便签
            gate.applyFeedback("sig_mute", "watchtower:noisy", ProactiveFeedbackAction.MUTE_TOPIC, daytime, muteHours = 24)
            val mutedVerdict = gate.evaluateAndConsume(
                topicKey = "watchtower:noisy",
                summary = "静音话题内容",
                score = 20,
                noteworthy = true,
                nowEpochMs = daytime + 20 * 60_000L,
                signalId = "sig_muted_skip",
                title = "静音跳过",
            )
            val deferredMuted = assertIs<RestraintVerdict.DeferredByBudget>(mutedVerdict)
            assertFalse(deferredMuted.silentDiscoveryRecorded)
            assertEquals(3, gate.listSilentDiscoveries().size)

            // 6. 重启后静默发现便签 0600 持久化完整保留
            val reloaded = ProactiveRestraintGate(persistenceFile = file)
            assertEquals(3, reloaded.statusSnapshot(daytime).silentNotesCount)
            assertEquals(
                setOf("sig_quiet_note", "sig_cooldown_note", "sig_budget_note"),
                reloaded.listSilentDiscoveries().map { it.signalId }.toSet(),
            )
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `heartbeat silent discovery runs in quiet hours and cooldown without consuming strong push quota`() {
        val gate = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(enabled = true, zoneId = zoneId),
            budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 2, topicCooldownMs = 2 * 3_600_000L, zoneId = zoneId),
            heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxDigsPerDay = 8, maxTokensPerDay = 10_000, maxDeliveriesPerDay = 2),
        )
        val night = epochMsAt(2026, 12, 16, 23, 45)
        val day = epochMsAt(2026, 12, 17, 10, 0)

        // 默认兼容路径仍尊重静默时段，Q6 后台静默发现路径显式放行
        assertFalse(gate.isHeartbeatTickDue(night))
        assertTrue(gate.isHeartbeatTickDue(night, allowQuietHoursDiscovery = true))
        assertNotNull(gate.tryReserveHeartbeatDig(night, forSilentDiscovery = true))
        val tok = assertNotNull(gate.reserveHeartbeatTokens(300, night, forSilentDiscovery = true))
        gate.settleHeartbeatTokens(tok, 120, night)

        // 免打扰时段的心跳发现转为 silentNoteOnly，不扣强推与 heartbeatDeliveriesToday
        val nightVerdict = gate.evaluateAndConsumeHeartbeatDelivery(
            signalId = "hb_night_01",
            topicKey = "openloop:ai_bill",
            summary = "法案已完成最终表决",
            score = 22,
            noteworthy = true,
            nowEpochMs = night,
            isPrivateSource = false,
            title = "AI 法案有后续",
            allowSilentNoteOnDeliverySuppression = true,
        )
        val nightAllowed = assertIs<RestraintVerdict.AllowedToPush>(nightVerdict)
        assertTrue(nightAllowed.silentNoteOnly)
        assertTrue(nightAllowed.silentDelivery)
        assertEquals(ProactiveUrgency.DIGEST, nightAllowed.urgency)
        assertEquals(0, gate.statusSnapshot(night).pushesToday)
        assertEquals(0, gate.statusSnapshot(night).heartbeatDeliveriesToday)
        assertEquals(1, gate.listSilentDiscoveries().size)
        assertEquals("quiet_hours", gate.listSilentDiscoveries().single().suppressionReason)

        // 白天高价值发现按规则正常触发强推送（tier 3, silentNoteOnly = false, silentDelivery = false）
        val dayVerdict = gate.evaluateAndConsumeHeartbeatDelivery(
            signalId = "hb_day_01",
            topicKey = "openloop:ai_bill",
            summary = "白天重磅进展",
            score = 22,
            noteworthy = true,
            nowEpochMs = day,
            isPrivateSource = false,
            title = "白天重磅进展",
            allowSilentNoteOnDeliverySuppression = true,
        )
        val dayAllowed = assertIs<RestraintVerdict.AllowedToPush>(dayVerdict)
        assertFalse(dayAllowed.silentNoteOnly)
        assertFalse(dayAllowed.silentDelivery)
        assertEquals(3, dayAllowed.tier)
        assertEquals(1, gate.statusSnapshot(day).pushesToday)
        assertEquals(1, gate.statusSnapshot(day).heartbeatDeliveriesToday)
    }

    // -----------------------------------------------------------------
    // 2. 主题级忽略衰减自愈（Topic-Level Ignore Decay Auto-Recovery）
    // -----------------------------------------------------------------

    @Test
    fun `topic ignore decay auto-recovers step by step over time without affecting sibling topics or breaking legacy state`() {
        val dir = Files.createTempDirectory("q6-topic-ignore-recovery").toFile()
        val file = File(dir, "restraint-gate.json")
        try {
            val stepMs = 7L * 86_400_000L
            val t0 = epochMsAt(2026, 12, 1, 10, 0)
            val gate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(enabled = false, zoneId = zoneId),
                budgetConfig = InterruptionBudgetConfig(
                    dailyMaxPushes = 10,
                    topicCooldownMs = 0L,
                    defaultMinScore = 9,
                    decayedMinScoreAfterIgnore = 18,
                    consecutiveIgnoresForDecay = 3,
                    ignoreDecayRecoveryStepMs = stepMs,
                    zoneId = zoneId,
                ),
                persistenceFile = file,
            )

            // 对 topic:alpha 连续忽略 3 次 -> 仅 topic:alpha 阈值升至 18，topic:beta 保持 9
            gate.applyFeedback("s1", "topic:alpha", ProactiveFeedbackAction.DISMISS, t0)
            gate.applyFeedback("s2", "topic:alpha", ProactiveFeedbackAction.DISMISS, t0 + 1_000L)
            gate.applyFeedback("s3", "topic:alpha", ProactiveFeedbackAction.DISMISS, t0 + 2_000L)

            assertEquals(3, gate.effectiveTopicIgnoreCount("topic:alpha", t0 + 3_000L))
            assertEquals(18, gate.effectiveMinScoreForTopic("topic:alpha", t0 + 3_000L))
            assertEquals(9, gate.effectiveMinScoreForTopic("topic:beta", t0 + 3_000L))

            // 衰减期内（+6 天）：score=14 仍被强推阈值 18 拦截（并记录静默发现便签），而 topic:beta 正常放行
            val day6 = t0 + 6L * 86_400_000L
            val droppedDay6 = assertIs<RestraintVerdict.DroppedLowScore>(
                gate.evaluateAndConsume("topic:alpha", "第 6 天新闻", score = 14, noteworthy = true, nowEpochMs = day6, signalId = "alpha_d6")
            )
            assertEquals(18, droppedDay6.requiredScore)
            assertTrue(gate.listSilentDiscoveries().any { it.signalId == "alpha_d6" && it.suppressionReason == "topic_ignore_decay" })
            assertIs<RestraintVerdict.AllowedToPush>(
                gate.evaluateAndConsume("topic:beta", "兄弟主题新闻", score = 12, noteworthy = true, nowEpochMs = day6, signalId = "beta_d6")
            )

            // 重启重载后，时间戳持久化保留；满 1 个步长（+7 天后）忽略计数逐步从 3 衰减至 2，阈值自愈恢复至 9
            val reloaded = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(enabled = false, zoneId = zoneId),
                budgetConfig = InterruptionBudgetConfig(
                    dailyMaxPushes = 10,
                    topicCooldownMs = 0L,
                    ignoreDecayRecoveryStepMs = stepMs,
                    zoneId = zoneId,
                ),
                persistenceFile = file,
            )
            val day7 = t0 + stepMs + 5_000L
            assertEquals(2, reloaded.effectiveTopicIgnoreCount("topic:alpha", day7))
            assertEquals(9, reloaded.effectiveMinScoreForTopic("topic:alpha", day7))
            val snapDay7 = reloaded.statusSnapshot(day7)
            val decayedEntry = assertNotNull(snapDay7.decayedTopics.singleOrNull { it.topicKey == "topic:alpha" })
            assertEquals(2, decayedEntry.consecutiveIgnores)
            assertEquals(9, decayedEntry.effectiveMinScore)
            assertNotNull(decayedEntry.nextRecoveryAtEpochMs)

            // 第 7 天 score=14 自动恢复可触达
            assertIs<RestraintVerdict.AllowedToPush>(
                reloaded.evaluateAndConsume("topic:alpha", "恢复后新闻", score = 14, noteworthy = true, nowEpochMs = day7, signalId = "alpha_d7")
            )

            // 逐步恢复验证：此时再忽略 1 次会从 2 -> 3 重新进入衰减（而非一次清空为 0）
            reloaded.applyFeedback("s4", "topic:alpha", ProactiveFeedbackAction.DISMISS, day7 + 60_000L)
            assertEquals(3, reloaded.effectiveTopicIgnoreCount("topic:alpha", day7 + 61_000L))
            assertEquals(18, reloaded.effectiveMinScoreForTopic("topic:alpha", day7 + 61_000L))

            // 经过完整 3 个恢复周期（+21 天无新忽略），忽略计数完全清零、从 decayedTopics 移除
            val day28 = day7 + 60_000L + 3 * stepMs + 1_000L
            assertEquals(0, reloaded.effectiveTopicIgnoreCount("topic:alpha", day28))
            assertTrue(reloaded.statusSnapshot(day28).decayedTopics.isEmpty())

            // 时钟回拨保护：时间早于上次忽略时间时不发生异常衰减
            assertEquals(3, reloaded.effectiveTopicIgnoreCount("topic:alpha", day7))

            // 旧版文件兼容迁移（含 consecutiveIgnoresByTopic 但无 lastIgnoreEpochMsByTopic）：首次评估后自动启动恢复时钟
            val legacyFile = File(dir, "legacy-gate.json")
            legacyFile.writeText("""{"version":1,"quietHoursEnabled":false,"consecutiveIgnoresByTopic":{"topic:legacy":3}}""")
            val legacyGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(enabled = false, zoneId = zoneId),
                budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 10, topicCooldownMs = 0L, ignoreDecayRecoveryStepMs = stepMs, zoneId = zoneId),
                persistenceFile = legacyFile,
            )
            assertIs<RestraintVerdict.DroppedLowScore>(
                legacyGate.evaluateAndConsume("topic:legacy", "旧卡", score = 14, noteworthy = true, nowEpochMs = t0, signalId = "leg_1")
            )
            assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("topic:legacy", "旧卡恢复", score = 14, noteworthy = true, nowEpochMs = t0 + stepMs + 1_000L, signalId = "leg_2")
            )
        } finally {
            dir.deleteRecursively()
        }
    }

    // -----------------------------------------------------------------
    // 3. 可选 Gemini Decision 1 (`geminiDecisions`) 预筛契约与回退
    // -----------------------------------------------------------------

    @Test
    fun `geminiDecisions wire contract sends x-goog-api-key redacts secrets filters noise before L2 and falls back cleanly on errors`() = runBlocking {
        val capturedHeaderKey = AtomicReference<String?>(null)
        val capturedRequestBody = AtomicReference<String?>(null)
        val responseBody = AtomicReference(
            """{"model":"gemini-decision-1","answers":{"noteworthy":{"type":"noul","noul":0.12},"urgency":{"type":"score","score":0.1},"importance":{"type":"score","score":0.2}},"usage":{"total_input_tokens":40,"total_output_tokens":6}}"""
        )
        val responseStatus = AtomicReference(HttpStatusCode.OK)

        val mockEngine = MockEngine { request ->
            capturedHeaderKey.set(request.headers["x-goog-api-key"])
            capturedRequestBody.set(request.body.toByteArray().decodeToString())
            respond(
                content = responseBody.get(),
                status = responseStatus.get(),
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        }
        val preFilter = GeminiDecisionPreFilter(
            config = GeminiDecisionConfig(
                apiKey = "fake-gemini-decision-key-12345",
                model = "gemini-decision-1",
                endpoint = "https://generativelanguage.googleapis.com/v1beta/decisions",
            ),
            httpClient = HttpClient(mockEngine),
        )

        val l2Calls = AtomicInteger(0)
        val engine = ProactiveEngine(
            l2Judge = NoteworthyJudgeProvider {
                l2Calls.incrementAndGet()
                L2NoteworthyScore(noteworthy = true, urgency = 4, importance = 4, summary = "L2 摘要")
            },
            restraintGate = ProactiveRestraintGate(quietHours = QuietHoursConfig(enabled = false)),
            decisionPreFilterProvider = { preFilter },
        )
        val nowMs = epochMsAt(2026, 12, 16, 11, 0)

        // 1. Decision 1 判定为噪音（noul=0.12）-> 0 次生成式 L2 调用，记录预筛拦截计数
        val noiseRes = engine.processSignal(
            signal = ProactiveTriggerSignal.EdgeNodeSensorSignal(
                signalId = "sig_noise_1",
                nodeId = "mac",
                eventKind = "log",
                deduplicationKey = "noise-1",
                summaryText = "routine ping token=sk-live-secret-99887766554433221100",
                timestampEpochMs = nowMs,
            ),
            targetChatId = "owner",
            nowOverrideMs = nowMs,
        )
        val noiseSuppressed = assertIs<ProactiveRunResult.SuppressedAtGate>(noiseRes)
        assertIs<RestraintVerdict.DroppedLowScore>(noiseSuppressed.restraintVerdict)
        assertEquals(0, l2Calls.get(), "预筛拦下噪音时不得调用生成式 L2")
        assertEquals(1, engine.metrics().decisionPreFilterDroppedCount)
        assertEquals("fake-gemini-decision-key-12345", capturedHeaderKey.get())
        val reqObj = json.parseToJsonElement(assertNotNull(capturedRequestBody.get())).jsonObject
        assertEquals("gemini-decision-1", reqObj["model"]!!.jsonPrimitive.content)
        assertFalse(reqObj["input"]!!.jsonPrimitive.content.contains("sk-live-secret-99887766554433221100"))

        // 2. Decision 1 判定高价值（noul=0.91）-> 放行进入 L2 并正常出卡
        responseBody.set(
            """{"model":"gemini-decision-1","answers":{"noteworthy":{"type":"noul","noul":0.91},"urgency":{"type":"score","score":0.8},"importance":{"type":"score","score":0.9}}}"""
        )
        val goodRes = engine.processSignal(
            signal = ProactiveTriggerSignal.EdgeNodeSensorSignal(
                signalId = "sig_good_1",
                nodeId = "mac",
                eventKind = "alert",
                deduplicationKey = "good-1",
                summaryText = "生产构建失败",
                topicKey = "edge:mac:alert",
                timestampEpochMs = nowMs + 1_000L,
            ),
            targetChatId = "owner",
            nowOverrideMs = nowMs + 1_000L,
        )
        assertIs<ProactiveRunResult.PushedAtL3>(goodRes)
        assertEquals(1, l2Calls.get())

        // 3. Decision 1 返回 prompt_feedback.block_reason -> fail-closed 返回 null，干净回退既有 L2 路径
        responseBody.set("""{"prompt_feedback":{"block_reason":"SAFETY"}}""")
        assertNull(preFilter.preFilterPublicDelta("问题", "旧答复", "公开网页证据", "public_followup"))
        val fallbackBlockRes = engine.processSignal(
            signal = ProactiveTriggerSignal.EdgeNodeSensorSignal(
                signalId = "sig_fb_block",
                nodeId = "mac",
                eventKind = "alert",
                deduplicationKey = "fb-block",
                summaryText = "回退测试 1",
                topicKey = "edge:mac:fb1",
                timestampEpochMs = nowMs + 2_000L,
            ),
            targetChatId = "owner",
            nowOverrideMs = nowMs + 2_000L,
        )
        assertIs<ProactiveRunResult.PushedAtL3>(fallbackBlockRes)
        assertEquals(2, l2Calls.get())

        // 4. Decision 1 返回 HTTP 500 -> fail-closed 返回 null，干净回退既有 L2 路径
        responseStatus.set(HttpStatusCode.InternalServerError)
        responseBody.set("""{"error":"unavailable"}""")
        val fallbackErrRes = engine.processSignal(
            signal = ProactiveTriggerSignal.EdgeNodeSensorSignal(
                signalId = "sig_fb_500",
                nodeId = "mac",
                eventKind = "alert",
                deduplicationKey = "fb-500",
                summaryText = "回退测试 2",
                topicKey = "edge:mac:fb2",
                timestampEpochMs = nowMs + 3_000L,
            ),
            targetChatId = "owner",
            nowOverrideMs = nowMs + 3_000L,
        )
        assertIs<ProactiveRunResult.PushedAtL3>(fallbackErrRes)
        assertEquals(3, l2Calls.get())

        // 5. Turn 预筛协议测试（commitment / openLoop / userResolved）
        responseStatus.set(HttpStatusCode.OK)
        responseBody.set(
            """{"model":"gemini-decision-1","answers":{"has_commitment":{"type":"noul","noul":0.84},"has_open_loop":{"type":"noul","noul":0.62},"user_resolved":{"type":"noul","noul":0.05}}}"""
        )
        val turnDecision = assertNotNull(preFilter.preFilterTurn("合同发给法务复核一下", "好的，我记下了"))
        assertTrue(turnDecision.hasCommitment)
        assertTrue(turnDecision.hasOpenLoop)
        assertFalse(turnDecision.userResolved)
    }
}

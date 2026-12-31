package app.amber.cloud.proactive

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.test.runTest
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CloudProactivePersistenceTest {
    private val zoneId = ZoneId.of("Asia/Shanghai")

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute)
            .atZone(zoneId)
            .toInstant()
            .toEpochMilli()

    @Test
    fun `heartbeat replay honors current mute and quiet hours without charging either budget again`() {
        val dir = Files.createTempDirectory("heartbeat-replay").toFile()
        try {
            val file = File(dir, "restraint.json")
            val day = epochMsAt(2026, 11, 23, 10, 0)
            val night = epochMsAt(2026, 11, 23, 23, 0)
            fun gate() = ProactiveRestraintGate(persistenceFile = file, heartbeatSeed = HeartbeatConfig(intervalMinutes = 30))
            fun ProactiveRestraintGate.deliver(id: String, time: Long) =
                evaluateAndConsumeHeartbeatDelivery(id, "topic", "private question about a public fact", 20, true, time, false)
            assertIs<RestraintVerdict.AllowedToPush>(gate().deliver("one", day))
            val reloaded = gate()
            assertIs<RestraintVerdict.SuppressedQuietHours>(reloaded.deliver("one", night))
            assertIs<RestraintVerdict.AllowedToPush>(reloaded.deliver("one", day))
            assertIs<RestraintVerdict.DeferredByBudget>(reloaded.deliver("two", day))
            assertTrue(reloaded.peekBufferedPulseItems().isEmpty())
            reloaded.muteTopicForDays("topic", day)
            assertIs<RestraintVerdict.DeferredByBudget>(gate().deliver("one", day))
            val snapshot = gate().statusSnapshot(day)
            assertEquals(1, snapshot.pushesToday)
            assertEquals(1, snapshot.heartbeatDeliveriesToday)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `heartbeat charges above estimate and keeps missing usage reserved in the daily total`() {
        val day = epochMsAt(2026, 11, 23, 10, 0)
        val gate = ProactiveRestraintGate(heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxTokensPerDay = 500))
        val measured = assertNotNull(gate.reserveHeartbeatTokens(200, day))
        val unmeasured = assertNotNull(gate.reserveHeartbeatTokens(150, day))
        gate.settleHeartbeatTokens(measured, 350, day)
        gate.settleHeartbeatTokens(unmeasured, null, day)
        assertEquals(500, gate.statusSnapshot(day).heartbeatTokensUsedToday)
        assertEquals(0, gate.statusSnapshot(day).heartbeatTokensReservedToday)
        assertNull(gate.reserveHeartbeatTokens(1, day))
    }

    @Test
    fun `heartbeat reservations respect off and quiet and do not cross local days`() {
        val day = epochMsAt(2026, 11, 23, 22, 0)
        val night = epochMsAt(2026, 11, 23, 23, 0)
        val nextDay = epochMsAt(2026, 11, 24, 8, 0)
        val gate = ProactiveRestraintGate(heartbeatSeed = HeartbeatConfig(intervalMinutes = 0))
        assertNull(gate.reserveHeartbeatTokens(100, day))
        gate.updateConfig(heartbeatIntervalMinutes = 30, heartbeatMaxTokensPerDay = 500)
        val firstDay = assertNotNull(gate.tryReserveHeartbeatDig(day))
        gate.refundUndispatchedHeartbeatDig(firstDay)
        assertEquals(0, gate.statusSnapshot(day).heartbeatDigsToday)
        val staleReservation = assertNotNull(gate.tryReserveHeartbeatDig(day))
        val first = assertNotNull(gate.reserveHeartbeatTokens(100, day))
        assertNull(gate.reserveHeartbeatTokens(100, night))
        assertEquals(0, gate.statusSnapshot(nextDay).heartbeatTokensReservedToday)
        assertNotNull(gate.reserveHeartbeatTokens(500, nextDay))
        assertTrue(gate.tryConsumeHeartbeatDig(nextDay))
        gate.refundUndispatchedHeartbeatDig(staleReservation)
        assertEquals(1, gate.statusSnapshot(nextDay).heartbeatDigsToday)
        gate.settleHeartbeatTokens(first, 25, nextDay)
        assertNull(gate.reserveHeartbeatTokens(1, day))
        assertEquals(500, gate.statusSnapshot(nextDay).heartbeatTokensUsedToday)
        assertEquals(500, gate.statusSnapshot(nextDay).heartbeatTokensReservedToday)
    }

    @Test
    fun `L1 filter persists watchtower snapshots and dedup keys with 0600 permissions across restart`() = runTest {
        val dir = Files.createTempDirectory("proactive-l1-persist").toFile()
        val l1File = File(dir, "l1-filter.json")
        val nowMs = epochMsAt(2026, 11, 23, 10, 0)

        // First instance establishes watchtower snapshot + dedup keys for new signal types
        val filter1 = L1DeterministicFilter(persistenceFile = l1File)
        val wtFirst = filter1.evaluate(
            ProactiveTriggerSignal.WatchtowerPageSignal(
                signalId = "wt-1",
                url = "https://example.com/status",
                title = "Status Page",
                httpStatusCode = 200,
                etag = "\"v1\"",
                rawBody = "<html><body>All systems operational</body></html>",
                timestampEpochMs = nowMs,
            )
        )
        assertIs<L1Outcome.PassedWithDelta>(wtFirst)

        val prepFirst = filter1.evaluate(
            ProactiveTriggerSignal.UpcomingEventPrepSignal(
                signalId = "ev-1",
                eventSignature = "sig-arch-review",
                eventTitle = "架构评审会",
                startMs = nowMs + 20 * 60_000L,
                endMs = nowMs + 80 * 60_000L,
                minutesUntilStart = 20,
                recalledMemories = listOf("上次评审确认优先完成主动引擎持久化"),
                timestampEpochMs = nowMs,
            )
        )
        assertIs<L1Outcome.PassedWithDelta>(prepFirst)

        val whFirst = filter1.evaluate(
            ProactiveTriggerSignal.WebhookInboundSignal(
                signalId = "wh-1",
                webhookId = "wh_ci",
                webhookName = "GitHub CI",
                deliveryId = "deliv-100",
                signedPayloadHash = "body-hash",
                instruction = "关注构建失败",
                redactedPayload = """{"status":"failed"}""",
                timestampEpochMs = nowMs,
            )
        )
        assertIs<L1Outcome.PassedWithDelta>(whFirst)

        assertTrue(l1File.exists())
        val perms = PosixFilePermissions.toString(Files.getPosixFilePermissions(l1File.toPath()))
        assertEquals("rw-------", perms, "l1-filter.json 必须为 0600 权限")

        // Second instance simulates daemon restart
        val filter2 = L1DeterministicFilter(persistenceFile = l1File)
        assertEquals("\"v1\"", filter2.getWatchtowerSnapshot("https://example.com/status")?.etag)
        val url = "https://example.com/status"
        assertEquals("\"v1\"", filter2.getWatchtowerSnapshot(url, "existing", migrateLegacyUrlSnapshot = true)?.etag)
        assertEquals(null, filter2.getWatchtowerSnapshot(url, "fresh"))

        val wtUnchanged = filter2.evaluate(
            ProactiveTriggerSignal.WatchtowerPageSignal(
                signalId = "wt-2",
                url = "https://example.com/status",
                title = "Status Page",
                httpStatusCode = 200,
                etag = "\"v2\"",
                rawBody = "<html><body>All   systems operational</body></html>",
                timestampEpochMs = nowMs + 60_000L,
            )
        )
        assertIs<L1Outcome.DroppedUnchanged>(wtUnchanged)
        assertEquals("\"v2\"", filter2.getWatchtowerSnapshot(url)?.etag)
        val migrated = L1DeterministicFilter(persistenceFile = l1File)
        assertEquals("\"v1\"", migrated.getWatchtowerSnapshot(url, "existing")?.etag)
        assertEquals(null, migrated.getWatchtowerSnapshot("https://example.com/new", "existing"))

        val prepDup = filter2.evaluate(
            ProactiveTriggerSignal.UpcomingEventPrepSignal(
                signalId = "ev-2",
                eventSignature = "sig-arch-review",
                eventTitle = "架构评审会",
                startMs = nowMs + 20 * 60_000L,
                endMs = nowMs + 80 * 60_000L,
                minutesUntilStart = 18,
                recalledMemories = listOf("上次评审确认优先完成主动引擎持久化"),
                timestampEpochMs = nowMs + 120_000L,
            )
        )
        assertIs<L1Outcome.DroppedUnchanged>(prepDup)
        assertTrue(prepDup.reason.contains("已生成过会前准备"))

        val whReplay = filter2.evaluate(
            ProactiveTriggerSignal.WebhookInboundSignal(
                signalId = "wh-2",
                webhookId = "wh_ci",
                webhookName = "GitHub CI",
                deliveryId = "deliv-100",
                redactedPayload = """{"status":"failed"}""",
                timestampEpochMs = nowMs + 120_000L,
            )
        )
        assertIs<L1Outcome.DroppedUnchanged>(whReplay)
        val sameSignedBody = ProactiveTriggerSignal.WebhookInboundSignal(
            signalId = "wh-3", webhookId = "wh_ci", webhookName = "GitHub CI",
            deliveryId = "different-id", signedPayloadHash = "body-hash", redactedPayload = """{"status":"failed"}""",
        )
        assertIs<L1Outcome.DroppedUnchanged>(filter2.evaluate(sameSignedBody))
    }

    @Test
    fun `webhook dedup admits one concurrent evaluation and evicts oldest keys`() = runTest {
        val filter = L1DeterministicFilter()
        val signal = ProactiveTriggerSignal.WebhookInboundSignal("s", "w", "CI", "delivery", redactedPayload = "done")
        val results = List(24) { async(Dispatchers.Default) { filter.evaluate(signal) } }.awaitAll()
        assertEquals(1, results.count { it is L1Outcome.PassedWithDelta })
        repeat(5_000) { filter.evaluate(signal.copy(deliveryId = it.toString())) }
        assertFalse(filter.hasProcessedDeduplicationKey("webhook:w:delivery"))
        assertTrue(filter.hasProcessedDeduplicationKey("webhook:w:4999"))
    }

    @Test
    fun `budget cannot rewind after midnight and morning backlog stays bounded across restart`() = runTest {
        val file = File(Files.createTempDirectory("proactive-budget").toFile(), "gate.json")
        val gate = ProactiveRestraintGate(quietHours = QuietHoursConfig(enabled = false),
            budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 1), persistenceFile = file)
        val yesterday = epochMsAt(2026, 11, 23, 23, 59)
        val today = yesterday + 60_000L
        fun push(id: String, time: Long) = gate.evaluateAndConsume(id, id, 20, true, time)
        assertIs<RestraintVerdict.AllowedToPush>(push("first", yesterday))
        val results = List(12) { async(Dispatchers.Default) { push("next-$it", today) } }.awaitAll()
        assertEquals(1, results.count { it is RestraintVerdict.AllowedToPush })
        assertIs<RestraintVerdict.DeferredByBudget>(push("late", yesterday))
        repeat(105) { assertIs<RestraintVerdict.DeferredByBudget>(push("buffer-$it", today)) }
        val restored = ProactiveRestraintGate(persistenceFile = file)
        assertEquals(0, restored.statusSnapshot(today).remainingToday)
        assertEquals((5..104).map { "buffer-$it" }, restored.drainBufferedPulseItems())
    }

    @Test
    fun `invalid budget cannot partially apply quiet hours`() {
        val gate = ProactiveRestraintGate()
        kotlin.test.assertFailsWith<IllegalArgumentException> {
            gate.updateConfig(quietHoursEnabled = false, dailyMaxPushes = 0)
        }
        assertTrue(gate.quietHours.enabled)
    }

    @Test
    fun `restraint gate persists quiet hours config daily count and buffered pulse items across restart`() = runTest {
        val dir = Files.createTempDirectory("proactive-gate-persist").toFile()
        val gateFile = File(dir, "restraint-gate.json")
        val l2Calls = AtomicInteger(0)

        val gate1 = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(),
            budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 2, topicCooldownMs = 60_000L),
            persistenceFile = gateFile,
        )
        // Update config via updateConfig and verify persistence
        gate1.updateConfig(quietHoursStart = "22:30", quietHoursEnd = "07:30", dailyMaxPushes = 1)

        val daytimeMs = epochMsAt(2026, 11, 23, 10, 0)
        val quietNightMs = epochMsAt(2026, 11, 23, 22, 45)
        val morningMs = epochMsAt(2026, 11, 24, 8, 0)

        val v1 = gate1.evaluateAndConsume("topic:a", "日间推送 1", score = 16, noteworthy = true, nowEpochMs = daytimeMs)
        assertIs<RestraintVerdict.AllowedToPush>(v1)

        val vQuiet = gate1.evaluateAndConsume("topic:night", "夜间暂存洞察", score = 16, noteworthy = true, nowEpochMs = quietNightMs)
        assertIs<RestraintVerdict.SuppressedQuietHours>(vQuiet)

        val perms = PosixFilePermissions.toString(Files.getPosixFilePermissions(gateFile.toPath()))
        assertEquals("rw-------", perms, "restraint-gate.json 必须为 0600 权限")

        // Simulate restart with fresh gate pointing to same file (even with different constructor defaults)
        val gate2 = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(enabled = false),
            budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 99),
            persistenceFile = gateFile,
        )
        val snap = gate2.statusSnapshot(daytimeMs)
        assertEquals(true, snap.quietHoursEnabled)
        assertEquals("22:30", snap.quietHoursStart)
        assertEquals("07:30", snap.quietHoursEnd)
        assertEquals(1, snap.dailyMaxPushes)
        assertEquals(1, snap.pushesToday)
        assertEquals(0, snap.remainingToday)
        assertEquals(1, snap.bufferedPulseCount)

        // Same day second push must still be blocked by persisted dailyMaxPushes = 1
        val vBudgetBlocked = gate2.evaluateAndConsume("topic:b", "超出日上限事项", score = 20, noteworthy = true, nowEpochMs = daytimeMs + 120_000L)
        assertIs<RestraintVerdict.DeferredByBudget>(vBudgetBlocked)

        // Morning briefing on next day drains buffered items across restart
        val engine2 = ProactiveEngine(
            l2Judge = NoteworthyJudgeProvider {
                l2Calls.incrementAndGet()
                L2NoteworthyScore(true, 4, 4, summary = "ok")
            },
            restraintGate = gate2,
        )
        val briefRes = engine2.runMorningBriefing(
            dateString = "2026-11-24",
            events = emptyList(),
            targetChatId = "owner",
            channel = null,
            nowEpochMs = morningMs,
        )
        val pushed = assertIs<ProactiveRunResult.PushedAtL3>(briefRes)
        assertTrue(pushed.card.markdownBody.contains("夜间暂存洞察"))
        assertEquals(0, gate2.peekBufferedPulseItems().size)
        assertEquals(0, l2Calls.get())
    }

    @Test
    fun `P0-C L1 drops empty-memory prep without burning dedup key sets expiry and preserves PassedWithDelta defaults`() = runTest {
        val dir = Files.createTempDirectory("proactive-p0c-l1").toFile()
        try {
            val l1File = File(dir, "l1-filter.json")
            val filter = L1DeterministicFilter(persistenceFile = l1File)
            val nowMs = epochMsAt(2026, 12, 5, 14, 0)
            val startMs = nowMs + 20 * 60_000L
            val endMs = startMs + 60 * 60_000L

            // Routine non-important event without agenda/conflict drops with 0 output
            val routineDropped = filter.evaluate(
                ProactiveTriggerSignal.UpcomingEventPrepSignal(
                    signalId = "prep_ev_routine",
                    eventSignature = "sig-routine",
                    eventTitle = "每日例会",
                    startMs = startMs,
                    endMs = endMs,
                    minutesUntilStart = 20,
                    recalledMemories = emptyList(),
                    isRoutine = true,
                    isImportant = false,
                    timestampEpochMs = nowMs,
                )
            )
            assertIs<L1Outcome.DroppedUnchanged>(routineDropped)

            // Non-routine event without memory -> Track 1 single-line deterministic reminder (skipL2=true, active)
            val lightReminder = assertIs<L1Outcome.PassedWithDelta>(
                filter.evaluate(
                    ProactiveTriggerSignal.UpcomingEventPrepSignal(
                        signalId = "prep_ev_nomem",
                        eventSignature = "sig-nomem",
                        eventTitle = "项目对齐会",
                        startMs = startMs,
                        endMs = endMs,
                        minutesUntilStart = 20,
                        recalledMemories = emptyList(),
                        timestampEpochMs = nowMs,
                    )
                )
            )
            assertTrue(lightReminder.skipL2)
            assertTrue(lightReminder.preferActiveDelivery)
            assertEquals(endMs + 30 * 60_000L, lightReminder.expiresAtEpochMs)
            assertFalse(lightReminder.deltaSummary.contains("明确目标"))

            // Same event without material change -> 14d rolling prep:v2 dedup drops it
            val dupNoChange = filter.evaluate(
                ProactiveTriggerSignal.UpcomingEventPrepSignal(
                    signalId = "prep_ev_nomem",
                    eventSignature = "sig-nomem",
                    eventTitle = "项目对齐会",
                    startMs = startMs,
                    endMs = endMs,
                    minutesUntilStart = 19,
                    recalledMemories = emptyList(),
                    timestampEpochMs = nowMs + 60_000L,
                )
            )
            assertIs<L1Outcome.DroppedUnchanged>(dupNoChange)

            // Same event later gains relevant memory (materialHash changes) -> passes to lightweight L2 with expiresAtEpochMs = endMs + 30min
            val passed = filter.evaluate(
                ProactiveTriggerSignal.UpcomingEventPrepSignal(
                    signalId = "prep_ev_nomem",
                    eventSignature = "sig-nomem",
                    eventTitle = "项目对齐会",
                    startMs = startMs,
                    endMs = endMs,
                    minutesUntilStart = 18,
                    recalledMemories = listOf("项目对齐会需要确认里程碑日期"),
                    timestampEpochMs = nowMs + 120_000L,
                )
            )
            val delta = assertIs<L1Outcome.PassedWithDelta>(passed)
            assertFalse(delta.skipL2)
            assertTrue(delta.preferActiveDelivery)
            assertEquals(endMs + 30 * 60_000L, delta.expiresAtEpochMs)
            assertFalse(delta.deltaSummary.contains("未检索到历史关联记忆"))
            val expectedHash = L1DeterministicFilter.buildPrepMaterialHash(
                startMs = startMs,
                endMs = endMs,
                memoryMaterialSignature = "项目对齐会需要确认里程碑日期",
            )
            assertTrue(filter.hasProcessedDeduplicationKey("prep:v2:sig-nomem:$expectedHash"))

            // Morning briefing expires at 22:00 on briefing date in zoneId
            val briefZone = ZoneId.of("Asia/Tokyo")
            val briefOutcome = filter.evaluate(
                ProactiveTriggerSignal.ClockCronSignal(
                    signalId = "brief_2026-12-05",
                    scheduleName = "morning_briefing",
                    dateString = "2026-12-05",
                    timestampEpochMs = epochMsAt(2026, 12, 5, 8, 30),
                ),
                zoneId = briefZone,
            )
            val briefDelta = assertIs<L1Outcome.PassedWithDelta>(briefOutcome)
            val expected22 = LocalDateTime.of(2026, 12, 5, 22, 0).atZone(briefZone).toInstant().toEpochMilli()
            assertEquals(expected22, briefDelta.expiresAtEpochMs)

            // ⑦ Legacy PassedWithDelta constructor compatibility (expiresAtEpochMs defaults to null)
            val legacyDelta = L1Outcome.PassedWithDelta(
                signalId = "sig-legacy",
                category = TriggerCategory.EXTERNAL_SENSOR,
                topicKey = "watchtower:legacy",
                title = "旧版增量",
                deltaSummary = "变更摘要",
            )
            assertNull(legacyDelta.expiresAtEpochMs)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P1-C5 notification cap per-category cap midnight reset legacy persistence and heartbeat tier3 cap`() = runTest {
        val dir = Files.createTempDirectory("proactive-p1c5-quotas").toFile()
        try {
            val gateFile = File(dir, "restraint-gate.json")
            val day1 = epochMsAt(2026, 12, 5, 10, 0)
            val day2 = epochMsAt(2026, 12, 6, 10, 0)

            // ④ Legacy persisted restraint-gate.json without dailyMaxNotifications / notificationsToday / categoryCountsToday loads cleanly with default 3
            gateFile.writeText(
                """
                {
                  "version": 1,
                  "quietHoursEnabled": false,
                  "quietHoursStart": "23:00",
                  "quietHoursEnd": "08:00",
                  "zoneId": "Asia/Shanghai",
                  "dailyMaxPushes": 5,
                  "currentDay": "2026-12-05",
                  "pushesToday": 0
                }
                """.trimIndent()
            )
            val legacyGate = ProactiveRestraintGate(
                persistenceFile = gateFile,
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            )
            val legacySnap = legacyGate.statusSnapshot(day1)
            assertEquals(3, legacySnap.dailyMaxNotifications)
            assertEquals(0, legacySnap.notificationsToday)

            // ② 4 tier-3 signals in uncapped categories: first 3 silentDelivery=false, 4th silentDelivery=true (still AllowedToPush)
            for (i in 1..3) {
                val v = assertIs<RestraintVerdict.AllowedToPush>(
                    legacyGate.evaluateAndConsume("watchtower:site-$i", "重要异动 $i", score = 20, noteworthy = true, nowEpochMs = day1 + i * 1_000L)
                )
                assertEquals(3, v.tier)
                assertFalse(v.silentDelivery, "第 $i 条 tier-3 应响铃")
            }
            val v4 = assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("watchtower:site-4", "重要异动 4", score = 20, noteworthy = true, nowEpochMs = day1 + 4_000L)
            )
            assertEquals(3, v4.tier)
            assertTrue(v4.silentDelivery, "超出每日通知上限后第 4 条应静默贴墙")
            assertEquals(3, legacyGate.statusSnapshot(day1 + 5_000L).notificationsToday)

            // ⑥ Public tier-3 heartbeat delivery also respects notification cap (silentDelivery=true once cap is full)
            val hbVerdict = assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsumeHeartbeatDelivery(
                    signalId = "hb-tier3-over-cap",
                    topicKey = "openloop:c1:1234",
                    summary = "公开高分补查",
                    score = 22,
                    noteworthy = true,
                    nowEpochMs = day1 + 6_000L,
                    isPrivateSource = false,
                )
            )
            assertEquals(3, hbVerdict.tier)
            assertTrue(hbVerdict.silentDelivery, "通知上限已满时心跳公开 tier-3 投递也必须静默")
            val reopenedGate = ProactiveRestraintGate(persistenceFile = gateFile)
            val replayed = assertIs<RestraintVerdict.AllowedToPush>(
                reopenedGate.evaluateAndConsumeHeartbeatDelivery(
                    signalId = "hb-tier3-over-cap",
                    topicKey = "openloop:c1:1234",
                    summary = "公开高分补查",
                    score = 22,
                    noteworthy = true,
                    nowEpochMs = day1 + 7_000L,
                    isPrivateSource = false,
                )
            )
            assertTrue(replayed.silentDelivery)
            val afterReplay = reopenedGate.statusSnapshot(day1 + 7_000L)
            assertEquals(3, afterReplay.notificationsToday)
            assertEquals(5, afterReplay.pushesToday)
            assertEquals(1, afterReplay.heartbeatDeliveriesToday)

            // ③ Midnight rollover resets notificationsToday and categoryCountsToday
            val nextDayV1 = assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("watchtower:next-1", "次日异动", score = 20, noteworthy = true, nowEpochMs = day2)
            )
            assertFalse(nextDayV1.silentDelivery)
            assertEquals(1, legacyGate.statusSnapshot(day2 + 1_000L).notificationsToday)

            // ① Per-category cap (maxPerCategoryPerDay = 2): 3rd prep:event: on same day is DeferredByBudget
            assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("prep:event:ev1", "会前 1", score = 16, noteworthy = true, nowEpochMs = day2 + 2_000L)
            )
            assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("prep:event:ev2", "会前 2", score = 16, noteworthy = true, nowEpochMs = day2 + 3_000L)
            )
            assertIs<RestraintVerdict.DeferredByBudget>(
                legacyGate.evaluateAndConsume("prep:event:ev3", "会前 3", score = 16, noteworthy = true, nowEpochMs = day2 + 4_000L)
            )

            // Cross-day resets category counts too
            val day3 = epochMsAt(2026, 12, 7, 10, 0)
            assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("prep:event:ev4", "第三天会前", score = 16, noteworthy = true, nowEpochMs = day3)
            )

            // dailyMaxNotifications = 0 makes all tier-3 notifications silent
            legacyGate.updateConfig(dailyMaxNotifications = 0, nowEpochMs = day3)
            val silentWhenZero = assertIs<RestraintVerdict.AllowedToPush>(
                legacyGate.evaluateAndConsume("watchtower:zero-cap", "高分但上限为0", score = 25, noteworthy = true, nowEpochMs = day3 + 1_000L)
            )
            assertTrue(silentWhenZero.silentDelivery)
        } finally {
            dir.deleteRecursively()
        }
    }
}

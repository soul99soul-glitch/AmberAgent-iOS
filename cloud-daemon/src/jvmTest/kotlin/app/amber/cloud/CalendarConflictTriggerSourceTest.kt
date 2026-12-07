package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveTriggerSignal
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class CalendarConflictTriggerSourceTest {

    private val shanghai = ZoneId.of("Asia/Shanghai")

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute).atZone(shanghai).toInstant().toEpochMilli()

    private fun closeKernel(kernel: CloudAgentKernel) {
        kernel.stopProactiveLoop()
        kernel.conversationTagger.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
        kernel.supertagStore.close()
    }

    private fun uploadCalendar(
        kernel: CloudAgentKernel,
        deviceId: String,
        capturedAtMs: Long,
        itemsJson: String,
        nowMs: Long = capturedAtMs,
    ) {
        val device = kernel.gatewayState.findDeviceById(deviceId)!!
        val payload = """
            {
              "capturedAtEpochMs": $capturedAtMs,
              "ttlSeconds": 86400,
              "domains": {
                "calendarUpcoming": {
                  "items": [$itemsJson]
                }
              }
            }
        """.trimIndent()
        assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
            kernel.gatewayState.deviceContextStore.putRawJson(device, payload.toByteArray(), nowMs)
        )
    }

    @Test
    fun `P1-C4 mixed tomorrow overlaps omit the routine pair and publish one silent card then deduplicate`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("cal-conflict-c4").toFile()
        val l2Calls = AtomicInteger(0)
        val model = CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_signal>") }) {
                l2Calls.incrementAndGet()
            }
            UIMessage.assistant("""{"noteworthy":true,"urgency":4,"importance":4,"actionable":true,"recommended_channel":"im_direct","summary":"should not be called"}""")
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "cal-conflict-c4")
        try {
            val ios = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            val eveningNow = epochMsAt(2026, 12, 5, 19, 0) // >= 18:00 -> checks today & tomorrow
            val tomorrow1400 = epochMsAt(2026, 12, 6, 14, 0)
            val tomorrow1500 = epochMsAt(2026, 12, 6, 15, 0)
            val tomorrow1430 = epochMsAt(2026, 12, 6, 14, 30)
            val tomorrow1530 = epochMsAt(2026, 12, 6, 15, 30)
            val tomorrow1440 = epochMsAt(2026, 12, 6, 14, 40)
            val tomorrow1450 = epochMsAt(2026, 12, 6, 14, 50)

            // All three pairs overlap. Only the two involving the one-off meeting are reportable.
            uploadCalendar(
                kernel,
                ios.deviceId,
                eveningNow,
                """
                {"title":"例会甲","startMs":$tomorrow1400,"endMs":$tomorrow1500,"allDay":false,"routine":true},
                {"title":"例会乙","startMs":$tomorrow1430,"endMs":$tomorrow1530,"allDay":false,"routine":true},
                {"title":"客户方案评审","startMs":$tomorrow1440,"endMs":$tomorrow1450,"allDay":false,"routine":false}
                """.trimIndent(),
            )
            // P0-5: Tomorrow conflicts are detected during daytime (non-quiet hours) without waiting for 18:00
            val daytimePolled = kernel.calendarConflictTriggerSource.pollAll(epochMsAt(2026, 12, 5, 10, 0))
            assertEquals(1, daytimePolled.size)

            val polled = kernel.calendarConflictTriggerSource.pollAll(eveningNow)
            assertEquals(1, polled.size)
            val signal = assertIs<ProactiveTriggerSignal.CalendarSnapshotSignal>(polled.single())
            assertTrue(signal.signalId.startsWith("cal_"))
            assertEquals("calendar:2026-12-06", signal.topicKey)
            assertEquals(3, signal.events.size)

            val cycle1 = kernel.runProactiveCycle(nowOverrideMs = eveningNow)
            val pushed = assertIs<ProactiveRunResult.PushedAtL3>(cycle1.single())
            assertEquals(0, l2Calls.get(), "确定性日程冲突不得调用 L2")
            assertEquals(null, pushed.l2Score, "skipL2=true 时不得产生 L2 打分")
            assertEquals("明天 有 2 处日程重叠", pushed.l1Delta.title)
            assertEquals(tomorrow1450, pushed.l1Delta.expiresAtEpochMs)
            assertTrue(pushed.restraintVerdict.silentDelivery, "冲突卡按 12 分应走静默贴墙")
            val storedEvent = kernel.orchestrationStore.dialogue.findEvent("proactive:${signal.signalId}")
            assertNotNull(storedEvent)
            assertEquals(tomorrow1450, storedEvent.proactive?.expiresAtMs)

            // ② Same snapshot polled again -> 0 signals
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(eveningNow + 60_000L).isEmpty())
            assertTrue(kernel.runProactiveCycle(nowOverrideMs = eveningNow + 60_000L).isEmpty())
            assertEquals(0, l2Calls.get())
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P1-C4 filters routine-routine stale 24h allDay quietHours and preserves DailyPulseTriggerSource`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("cal-conflict-filters").toFile()
        val model = CloudModelClient { _, _ -> UIMessage.assistant("{}") }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "cal-conflict-filters")
        try {
            val ios = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            val device = kernel.gatewayState.findDeviceById(ios.deviceId)!!
            val nowMs = epochMsAt(2026, 12, 5, 10, 0)
            val s1 = epochMsAt(2026, 12, 5, 14, 0)
            val e1 = epochMsAt(2026, 12, 5, 15, 0)
            val s2 = epochMsAt(2026, 12, 5, 14, 30)
            val e2 = epochMsAt(2026, 12, 5, 15, 30)

            // ③ Two routine meetings overlapping -> 0 signals
            uploadCalendar(
                kernel,
                ios.deviceId,
                nowMs,
                """
                {"title":"每日站会A","startMs":$s1,"endMs":$e1,"allDay":false,"routine":true},
                {"title":"每日站会B","startMs":$s2,"endMs":$e2,"allDay":false,"routine":true}
                """.trimIndent(),
            )
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(nowMs).isEmpty())

            // ⑤ All-day event overlapping with a timed event -> 0 signals (all-day ignored)
            val allDayStart = epochMsAt(2026, 12, 5, 0, 0)
            val allDayEnd = epochMsAt(2026, 12, 6, 0, 0)
            uploadCalendar(
                kernel,
                ios.deviceId,
                nowMs,
                """
                {"title":"公司年会","startMs":$allDayStart,"endMs":$allDayEnd,"allDay":true,"routine":false},
                {"title":"评审会","startMs":$s1,"endMs":$e1,"allDay":false,"routine":false}
                """.trimIndent(),
            )
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(nowMs).isEmpty())

            // The next complete snapshot omits the canceled meeting before any card is emitted.
            val retained = """{"title":"方案会","startMs":$s1,"endMs":$e1,"allDay":false}"""
            val canceled = """{"title":"已取消的评审会","startMs":$s2,"endMs":$e2,"allDay":false}"""
            uploadCalendar(kernel, ios.deviceId, nowMs + 1, "$retained,$canceled")
            assertEquals(1, kernel.calendarConflictTriggerSource.pollAll(nowMs + 1).size)
            uploadCalendar(kernel, ios.deviceId, nowMs + 2, retained)
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(nowMs + 2).isEmpty())

            // ⑥ Quiet hours (23:30) with tomorrow conflict -> 0 signals
            val quietNow = epochMsAt(2026, 12, 5, 23, 30)
            val tomStart1 = epochMsAt(2026, 12, 6, 10, 0)
            val tomEnd1 = epochMsAt(2026, 12, 6, 11, 0)
            val tomStart2 = epochMsAt(2026, 12, 6, 10, 30)
            val tomEnd2 = epochMsAt(2026, 12, 6, 11, 30)
            uploadCalendar(
                kernel,
                ios.deviceId,
                quietNow,
                """
                {"title":"方案会","startMs":$tomStart1,"endMs":$tomEnd1,"allDay":false,"routine":false},
                {"title":"评审会","startMs":$tomStart2,"endMs":$tomEnd2,"allDay":false,"routine":false}
                """.trimIndent(),
            )
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(quietNow).isEmpty())

            // ④ Snapshot calendar older than 24h (even kept alive by heartbeat) -> 0 signals
            val checkAt = epochMsAt(2026, 12, 7, 10, 0)
            val staleUploadAt = checkAt - 25 * 3_600_000L
            val day7s1 = epochMsAt(2026, 12, 7, 14, 0)
            val day7e1 = epochMsAt(2026, 12, 7, 15, 0)
            val day7s2 = epochMsAt(2026, 12, 7, 14, 30)
            val day7e2 = epochMsAt(2026, 12, 7, 15, 30)
            uploadCalendar(
                kernel,
                ios.deviceId,
                staleUploadAt,
                """
                {"title":"过期冲突A","startMs":$day7s1,"endMs":$day7e1,"allDay":false,"routine":false},
                {"title":"过期冲突B","startMs":$day7s2,"endMs":$day7e2,"allDay":false,"routine":false}
                """.trimIndent(),
            )
            // Keep snapshot alive with heartbeats
            for (offsetH in listOf(10L, 20L)) {
                val hbAt = staleUploadAt + offsetH * 3_600_000L
                assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                    kernel.gatewayState.deviceContextStore.putRawJson(
                        device,
                        """{"capturedAtEpochMs":$hbAt,"ttlSeconds":86400,"foregroundState":"active"}""".toByteArray(),
                        hbAt,
                    )
                )
            }
            assertTrue(kernel.calendarConflictTriggerSource.pollAll(checkAt).isEmpty())

            // ⑦ Morning briefing regression: DailyPulseTriggerSource still emits identical today calendar events (including allDay and routine)
            val morningNow = epochMsAt(2026, 12, 8, 8, 45)
            val mAllDayStart = epochMsAt(2026, 12, 8, 0, 0)
            val mAllDayEnd = epochMsAt(2026, 12, 9, 0, 0)
            val mMeetStart = epochMsAt(2026, 12, 8, 10, 0)
            val mMeetEnd = epochMsAt(2026, 12, 8, 11, 0)
            uploadCalendar(
                kernel,
                ios.deviceId,
                morningNow,
                """
                {"title":"全天活动","startMs":$mAllDayStart,"endMs":$mAllDayEnd,"allDay":true,"routine":false},
                {"title":"常规站会","startMs":$mMeetStart,"endMs":$mMeetEnd,"allDay":false,"routine":true}
                """.trimIndent(),
            )
            val pulse = assertIs<ProactiveTriggerSignal.ClockCronSignal>(
                kernel.dailyPulseTriggerSource.pollAll(morningNow).single()
            )
            assertEquals("2026-12-08", pulse.dateString)
            assertEquals(listOf("全天活动", "常规站会"), pulse.calendarEvents.map { it.summary })
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}

package app.amber.cloud.proactive

import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.PairedDevice
import java.time.Instant
import java.time.LocalTime

/**
 * 日程重叠冲突主动提醒触发源（P1-5 T5，只做冲突，不做负荷）：
 * - 静默时段不发射；
 * - 检查今天，本地时间 ≥ 18:00 时额外检查明天；
 * - 仅取非全天、日历域 24h 内采集且尚未开始（`startMs > now`）的日程；
 * - 用 [L1DeterministicFilter.computeCalendarConflicts] 计算重叠对，剔除双方均为 routine 的冲突对与已上报冲突；
 * - 剩余为空则静默不发射，否则发出 [ProactiveTriggerSignal.CalendarSnapshotSignal]（`skipL2 = true`，0 次 L2 调用）。
 */
class CalendarConflictTriggerSource(
    private val restraintGate: ProactiveRestraintGate,
    private val l1Filter: L1DeterministicFilter,
    private val deviceContextStore: DeviceContextSnapshotStore,
    private val pairedDevicesProvider: () -> List<PairedDevice>,
) : TriggerSource {

    override val id: String = "calendar_conflict"
    override val category: TriggerCategory = TriggerCategory.EXTERNAL_SENSOR

    override suspend fun pollAll(nowEpochMs: Long): List<ProactiveTriggerSignal> {
        if (restraintGate.quietHours.isInQuietHours(nowEpochMs)) return emptyList()

        val zoneId = restraintGate.budgetConfig.zoneId
        val localNow = Instant.ofEpochMilli(nowEpochMs).atZone(zoneId)
        val today = localNow.toLocalDate()
        val datesToCheck = buildList {
            add(today)
            if (!localNow.toLocalTime().isBefore(TOMORROW_LOOKAHEAD_TIME)) {
                add(today.plusDays(1))
            }
        }

        val signals = mutableListOf<ProactiveTriggerSignal>()
        for (date in datesToCheck) {
            val datePrefix = date.toString()
            val eligible = DailyPulseTriggerSource.collectDeviceCalendarEventsForDate(
                deviceContextStore = deviceContextStore,
                pairedDevicesProvider = pairedDevicesProvider,
                activeDate = date,
                zoneId = zoneId,
                nowEpochMs = nowEpochMs,
                freshnessMaxAgeMs = FRESHNESS_MAX_AGE_MS,
            ).filter { !it.allDay && it.startMs > nowEpochMs }
            if (eligible.size < 2) continue

            val routineById = eligible.associate { it.event.id to it.routine }
            val conflicts = L1DeterministicFilter.computeCalendarConflicts(
                datePrefix = datePrefix,
                events = eligible.map { it.event },
            ).filterNot { pair ->
                routineById[pair.first.id] == true && routineById[pair.second.id] == true
            }.filterNot { pair ->
                l1Filter.hasReportedConflictSignature(L1DeterministicFilter.conflictSignature(datePrefix, pair))
            }
            if (conflicts.isEmpty()) continue

            val sortedPairSignatures = conflicts
                .map { L1DeterministicFilter.conflictSignature(datePrefix, it) }
                .sorted()
            val signalId = "cal_" + L1DeterministicFilter.sha256Hex(
                datePrefix + "|" + sortedPairSignatures.joinToString(";")
            ).take(16)
            val involvedIds = conflicts.flatMap { listOf(it.first.id, it.second.id) }.toSet()
            val conflictEvents = eligible.map { it.event }.filter { it.id in involvedIds }

            signals.add(
                ProactiveTriggerSignal.CalendarSnapshotSignal(
                    signalId = signalId,
                    datePrefix = datePrefix,
                    events = conflictEvents,
                    timestampEpochMs = nowEpochMs,
                    precomputedConflicts = conflicts,
                )
            )
        }
        return signals
    }

    companion object {
        const val FRESHNESS_MAX_AGE_MS: Long = 24L * 3_600_000L
        val TOMORROW_LOOKAHEAD_TIME: LocalTime = LocalTime.of(18, 0)
    }
}

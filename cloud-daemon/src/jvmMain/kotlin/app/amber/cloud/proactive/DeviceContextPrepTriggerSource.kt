package app.amber.cloud.proactive

import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.runtime.CloudMemoryStore
import java.time.Instant
import java.time.ZoneId
import kotlin.math.roundToInt

/**
 * 日历 / 待办驱动的「临近事件主动准备」触发源（P0-2）：
 * - 读取 [DeviceContextSnapshotStore] 中所有未过期设备快照的 `calendarUpcoming` 与 `remindersDue`；
 * - 非全天日程距开始 15–30 分钟内：结合 [CloudMemoryStore] 检索相关历史记忆，发出 [ProactiveTriggerSignal.UpcomingEventPrepSignal]；
 * - 已过期超过 24 小时的待办：按日汇总发出 [ProactiveTriggerSignal.OverdueReminderPrepSignal]。
 */
class DeviceContextPrepTriggerSource(
    private val deviceContextStore: DeviceContextSnapshotStore,
    private val memoryStore: CloudMemoryStore,
    private val pairedDevicesProvider: () -> List<PairedDevice>,
    private val l1Filter: L1DeterministicFilter,
    private val zoneIdProvider: () -> ZoneId = { ZoneId.of("Asia/Shanghai") },
) : TriggerSource {

    override val id: String = "device_context_prep"
    override val category: TriggerCategory = TriggerCategory.EXTERNAL_SENSOR

    override suspend fun pollAll(nowEpochMs: Long): List<ProactiveTriggerSignal> {
        val pairedIds = runCatching { pairedDevicesProvider().filter { it.platform == "ios" }.map { it.id }.toSet() }.getOrDefault(emptySet())
        if (pairedIds.isEmpty()) return emptyList()
        val snapshots = deviceContextStore.listActiveSnapshots(
            nowEpochMs = nowEpochMs,
            allowedDeviceIds = pairedIds,
        )
        if (snapshots.isEmpty()) return emptyList()

        val signals = mutableListOf<ProactiveTriggerSignal>()
        val seenEventSignatures = LinkedHashSet<String>()
        val overdueLines = LinkedHashMap<String, String>()
        var overdueDeviceName = ""

        for (snap in snapshots) {
            val deviceLabel = snap.deviceName.ifBlank { snap.deviceId }
            val freshItems = snap.freshCalendarItems(nowEpochMs)
            val nonAllDayItems = freshItems.filter { !it.allDay }

            // 1. 会前 15–30 分钟临近日程（非全天、非无实质变更的常规周期例会、日历域 24h 内新鲜）
            for (item in nonAllDayItems) {
                val deltaMs = item.startMs - nowEpochMs
                if (deltaMs < UPCOMING_WINDOW_MIN_MS || deltaMs > UPCOMING_WINDOW_MAX_MS) continue
                val conflictPeers = nonAllDayItems.filter { other ->
                    other !== item &&
                        !(item.routine && other.routine) &&
                        item.startMs < other.endMs &&
                        other.startMs < item.endMs
                }
                val conflictSig = conflictPeers
                    .map { "${it.title.trim().lowercase()}@${it.startMs}-${it.endMs}" }
                    .sorted()
                    .takeIf { it.isNotEmpty() }
                    ?.joinToString(";")
                val normalizedTitle = item.title.trim().replace(WHITESPACE_REGEX, " ").lowercase()
                val sig = L1DeterministicFilter.sha256Hex(
                    "$normalizedTitle|${item.startMs}"
                ).take(24)
                if (!seenEventSignatures.add(sig)) continue

                val queryTerms = tokenizeQueryTerms(
                    listOfNotNull(item.title, item.notesSummary).joinToString(" ")
                )
                val matchedRecords = if (queryTerms.isEmpty()) {
                    emptyList()
                } else {
                    memoryStore.listMemories()
                        .asSequence()
                        .filter { isRelevantMemory(it.content, queryTerms) }
                        .sortedWith(
                            compareByDescending<app.amber.core.memory.model.MemoryRecord> { it.pinned }
                                .thenByDescending { record -> queryTerms.count { term -> record.content.lowercase().contains(term) } }
                                .thenByDescending { it.updatedAt }
                        )
                        .distinctBy { it.content }
                        .take(5)
                        .toList()
                }
                val recalled = matchedRecords.map { it.content }
                val memoryMaterialSig = matchedRecords
                    .sortedBy { it.id }
                    .joinToString(",") { "${it.id}:${it.updatedAt}" }
                val minutesUntil = (deltaMs.toDouble() / 60_000.0).roundToInt().coerceIn(15, 30)
                val seriesKey = item.seriesKey ?: if (item.routine) {
                    L1DeterministicFilter.sha256Hex(normalizedTitle).take(24)
                } else null
                val topicKey = seriesKey?.let { "prep:event:s:$it" } ?: "prep:event:$sig"
                val signal = ProactiveTriggerSignal.UpcomingEventPrepSignal(
                    signalId = "prep_ev_$sig",
                    eventSignature = sig,
                    eventTitle = item.title,
                    startMs = item.startMs,
                    endMs = item.endMs,
                    minutesUntilStart = minutesUntil,
                    deviceName = deviceLabel,
                    recalledMemories = recalled,
                    topicKey = topicKey,
                    timestampEpochMs = nowEpochMs,
                    seriesKey = seriesKey,
                    isRoutine = item.routine,
                    isImportant = item.important,
                    location = item.location,
                    notesSummary = item.notesSummary,
                    memoryMaterialSignature = memoryMaterialSig,
                    conflictSignature = conflictSig,
                )
                if (l1Filter.shouldPrepareRoutineEvent(signal, zoneIdProvider())) signals.add(signal)
            }

            // 2. 延期超过 24 小时的待办提醒
            val reminderItems = snap.domains.remindersDue?.items.orEmpty()
            for (rem in reminderItems) {
                val dueMs = rem.dueMs ?: continue
                val overdueMs = nowEpochMs - dueMs
                if (overdueMs <= OVERDUE_THRESHOLD_MS) continue
                val key = "${rem.title.trim().lowercase()}|$dueMs"
                if (key !in overdueLines) {
                    val overdueHours = (overdueMs / 3_600_000L).coerceAtLeast(24L)
                    val overdueText = if (overdueHours >= 48L) {
                        "${overdueHours / 24L} 天"
                    } else {
                        "$overdueHours 小时"
                    }
                    overdueLines[key] = "${rem.title}（已延期约 $overdueText）"
                    if (overdueDeviceName.isEmpty()) overdueDeviceName = deviceLabel
                }
            }
        }

        if (overdueLines.isNotEmpty()) {
            val dateKey = Instant.ofEpochMilli(nowEpochMs).atZone(zoneIdProvider()).toLocalDate().toString()
            signals.add(
                ProactiveTriggerSignal.OverdueReminderPrepSignal(
                    signalId = "prep_overdue_$dateKey",
                    dateKey = dateKey,
                    overdueItems = overdueLines.values.toList(),
                    deviceName = overdueDeviceName,
                    timestampEpochMs = nowEpochMs,
                )
            )
        }

        return signals
    }

    companion object {
        const val UPCOMING_WINDOW_MIN_MS = 15 * 60_000L
        const val UPCOMING_WINDOW_MAX_MS = 30 * 60_000L
        const val OVERDUE_THRESHOLD_MS = 24 * 60 * 60 * 1000L
        private val WHITESPACE_REGEX = Regex("\\s+")
        private val ASCII_TOKEN_REGEX = Regex("[a-z0-9]+(?:[._-][a-z0-9]+)*")
        private val CJK_RUN_REGEX = Regex("[\\u4E00-\\u9FFF\\u3400-\\u4DBF]+")
        private val GENERIC_MEETING_BIGRAMS = setOf(
            "会议", "例会", "周会", "日会", "站会", "讨论", "同步", "日程", "提醒",
            "安排", "预占", "内容", "专项", "准备", "时间", "沟通", "每周", "每日",
        )

        /**
         * 中英文混合分词：ASCII 词元（len ≥ 2）+ CJK 连续汉字 2-gram（剔除纯例会泛词）。
         */
        internal fun tokenizeQueryTerms(query: String): List<String> {
            val lowered = query.lowercase()
            val out = LinkedHashSet<String>()
            for (match in ASCII_TOKEN_REGEX.findAll(lowered)) {
                val token = match.value
                if (token.length >= 2) {
                    out.add(token)
                }
            }
            for (match in CJK_RUN_REGEX.findAll(lowered)) {
                val run = match.value
                if (run.length < 2) continue
                for (i in 0 until run.length - 1) {
                    val bigram = run.substring(i, i + 2)
                    if (bigram !in GENERIC_MEETING_BIGRAMS) {
                        out.add(bigram)
                    }
                }
            }
            return out.toList()
        }

        private fun isCjkToken(term: String): Boolean =
            term.isNotEmpty() && term.all { ch -> ch in '\u4E00'..'\u9FFF' || ch in '\u3400'..'\u4DBF' }

        internal fun isRelevantMemory(content: String, queryTerms: List<String>): Boolean {
            if (queryTerms.isEmpty()) return false
            val lowered = content.lowercase()
            var matchedDistinct = 0
            for (term in queryTerms) {
                if (lowered.contains(term)) {
                    if (!isCjkToken(term) && term.length >= 3) return true
                    matchedDistinct++
                    if (matchedDistinct >= 2) return true
                }
            }
            return matchedDistinct == 1 && queryTerms.size == 1 && isCjkToken(queryTerms[0])
        }
    }
}

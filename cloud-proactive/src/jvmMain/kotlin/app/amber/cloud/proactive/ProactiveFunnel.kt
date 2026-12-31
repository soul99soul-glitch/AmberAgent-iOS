package app.amber.cloud.proactive

import app.amber.cloud.channel.ButtonStyle
import app.amber.cloud.channel.OutboundButton
import app.amber.cloud.channel.OutboundCard
import app.amber.cloud.channels.FeishuCalendarClient
import app.amber.cloud.channels.FeishuCalendarEvent
import app.amber.cloud.channels.FeishuFreeSlot
import app.amber.cloud.channels.ImApprovalGate
import app.amber.cloud.security.CredentialRedactor
import app.amber.core.native.AmberNativeBridge
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId

/**
 * L1 确定性零成本预筛结果。
 */
sealed class L1Outcome {
    /**
     * 未发生变化或已处理过：在 L1 阶段直接静默丢弃（0 模型调用）。
     */
    data class DroppedUnchanged(
        val reason: String,
        val sha256: String? = null,
        val etag: String? = null,
        val consecutiveUnchanged: Int = 0,
        val recommendedPollIntervalMinutes: Int = 15,
    ) : L1Outcome()

    /**
     * 检测到真实增量变化，进入 L2 小模型打分（或直接进入晨报汇总）。
     */
    data class PassedWithDelta(
        val signalId: String,
        val category: TriggerCategory,
        val topicKey: String,
        val title: String,
        val deltaSummary: String,
        val sha256: String? = null,
        val etag: String? = null,
        val addedLines: List<String> = emptyList(),
        val removedLines: List<String> = emptyList(),
        val conflicts: List<CalendarConflictPair> = emptyList(),
        val suggestedFreeSlots: List<FeishuFreeSlot> = emptyList(),
        val approvalToolCallId: String? = null,
        val bypassL2ForScheduledBriefing: Boolean = false,
        val urgency: ProactiveUrgency = ProactiveUrgency.NORMAL,
        val skipL2: Boolean = false,
        val userRequested: Boolean = false,
        val wakeupId: String? = null,
        val originSignalId: String? = null,
        val checkPrompt: String? = null,
        val expiresAtEpochMs: Long? = null,
        val preferActiveDelivery: Boolean = false,
        val includesNotificationContext: Boolean = false,
        val retryableDedupKey: String? = null,
    ) : L1Outcome() {
        val requiresPrivateConversation: Boolean
            get() = requiresPrivateOrigin(topicKey) || deltaSummary.contains("<untrusted_device_data", ignoreCase = true)
    }

    companion object {
        const val PRIVATE_ORIGIN_REQUIRED = "private_origin_required"

        fun requiresPrivateOrigin(topicKey: String) = topicKey.startsWith("mail:") || topicKey.startsWith("private:")
    }
}

/**
 * Watchtower 页面持久快照（移植并升级自 `DesktopWatchtower.swift`）。
 */
@Serializable
data class WatchtowerPageSnapshot(
    val url: String,
    val sha256: String,
    val fnvHash: String,
    val etag: String? = null,
    val lines: List<String>,
    val snapshotsCount: Int,
    val consecutiveUnchanged: Int = 0,
    val updatedAtEpochMs: Long,
)

/**
 * 日历冲突对（两场时间区间相交的日程）。
 */
@Serializable
data class CalendarConflictPair(
    val first: FeishuCalendarEvent,
    val second: FeishuCalendarEvent,
    val overlapStartMinutes: Int,
    val overlapEndMinutes: Int,
) {
    val overlapRangeText: String
        get() = "%02d:%02d-%02d:%02d".format(
            overlapStartMinutes / 60,
            overlapStartMinutes % 60,
            overlapEndMinutes / 60,
            overlapEndMinutes % 60,
        )
}

/**
 * 第一级漏斗（L1）：确定性零 Token 预筛器。
 *
 * 包含：
 * 1. HTTP 304 / ETag 比对；
 * 2. 正文去噪归一化后的 SHA-256（及 FNV-1a）快照比对与最多 8 行新增/删除提取（移植自 `DesktopWatchtower.swift`）；
 * 3. 连续 10 次无变化时的空转指数退避计算（15m -> 30m -> 60m）；
 * 4. 日历时间区间精确重叠计算 `(startA < endB && startB < endA)`；
 * 5. 事件去重集合。
 */
class L1DeterministicFilter(
    private val maxStoredLines: Int = STORED_LINES,
    private val maxReportedDiffLines: Int = REPORTED_LINES,
    private val persistenceFile: File? = null,
    private val zoneIdProvider: () -> ZoneId = { ZoneId.of("Asia/Shanghai") },
) {
    @Serializable
    private data class PersistedL1State(
        val version: Int = 1,
        val watchtowerSnapshots: Map<String, WatchtowerPageSnapshot> = emptyMap(),
        val reportedConflictSignatures: List<String> = emptyList(),
        val processedDeduplicationKeys: List<String> = emptyList(),
        val timedDedupKeys: Map<String, Long> = emptyMap(),
        val routinePrepBaselines: Map<String, RoutinePrepBaseline> = emptyMap(),
    )

    @Serializable
    private data class RoutinePrepBaseline(
        val materialHash: String,
        val eventSignature: String,
        val changed: Boolean,
        val seenAtMs: Long,
    )

    companion object {
        const val STORED_LINES = 400
        const val REPORTED_LINES = 8
        const val MAX_LINE_CHARS = 300
        const val UPCOMING_EVENT_EXPIRY_GRACE_MS = 30L * 60_000L
        const val PREP_DEDUP_WINDOW_MS = 14L * 86_400_000L
        const val INSIGHT_DEDUP_WINDOW_MS = 7L * 86_400_000L
        private const val MAX_DEDUP_KEYS = 5_000
        private val persistenceJson = Json { ignoreUnknownKeys = true; prettyPrint = true; encodeDefaults = true }

        fun buildPrepMaterialHash(
            startMs: Long,
            endMs: Long,
            location: String? = null,
            notesSummary: String? = null,
            memoryMaterialSignature: String = "",
            conflictSignature: String? = null,
        ): String {
            val raw = listOf(
                startMs.toString(),
                endMs.toString(),
                location.orEmpty().trim(),
                notesSummary.orEmpty().trim(),
                memoryMaterialSignature.trim(),
                conflictSignature.orEmpty().trim(),
            ).joinToString("|")
            return sha256Hex(raw).take(16)
        }

        fun buildPrepDedupKey(
            seriesKey: String?,
            eventSignature: String,
            materialHash: String,
        ): String {
            val seriesOrEvent = seriesKey?.trim()?.takeIf { it.isNotEmpty() }?.let { "s:$it" } ?: eventSignature
            return "prep:v2:$seriesOrEvent:$materialHash"
        }

        private val SCRIPT_STYLE_REGEX = Regex("""(?is)<(script|style)\b[^>]*>.*?</\1>""")
        private val HTML_TAG_REGEX = Regex("""<[^>]+>""")
        private val WHITESPACE_REGEX = Regex("""\s+""")

        /**
         * 移植并增强自 `DesktopWatchtower.swift:84` `_lines(text)`：
         * 剥离 script/style 与 HTML 标签、折叠空白字符、截取最多 400 行（每行最多 300 字符）。
         */
        fun normalizeLines(rawContent: String): List<String> {
            val withoutScripts = SCRIPT_STYLE_REGEX.replace(rawContent, " ")
            val withoutTags = HTML_TAG_REGEX.replace(withoutScripts, "\n")
            val rawLines = withoutTags.split("\r\n", "\r", "\n")
            val out = ArrayList<String>(minOf(rawLines.size, STORED_LINES))
            for (line in rawLines) {
                if (out.size >= STORED_LINES) break
                val collapsed = WHITESPACE_REGEX.replace(line, " ").trim()
                if (collapsed.isNotEmpty()) {
                    out.add(collapsed.take(MAX_LINE_CHARS))
                }
            }
            return out
        }

        /**
         * 计算文本的 SHA-256 十六进制摘要（委托 `:core:native` [AmberNativeBridge]）。
         */
        fun sha256Hex(text: String): String = sha256Hex(text.toByteArray(StandardCharsets.UTF_8))

        fun sha256Hex(bytes: ByteArray): String {
            val digest = AmberNativeBridge.sha256(bytes)
                ?: error("SHA-256 unavailable on JVM")
            return digest.joinToString("") { "%02x".format(it) }
        }

        /**
         * 移植自 `DesktopWatchtower.swift:75` `_stableHash(text)` (FNV-1a 32-bit hex)。
         */
        fun fnv1aHex(text: String): String {
            var hash = 2_166_136_261u
            for (ch in text) {
                hash = hash xor ch.code.toUInt()
                hash *= 16_777_619u
            }
            return hash.toString(16)
        }

        /**
         * 根据连续无变化次数计算推荐轮询间隔（分钟）：
         * 连续 10 次无变化从 15m 升至 30m；连续 20 次升至 60m（对齐 `amber-cloud-self-plan.md` §6.2）。
         */
        fun recommendedIntervalMinutes(consecutiveUnchanged: Int): Int =
            when {
                consecutiveUnchanged >= 20 -> 60
                consecutiveUnchanged >= 10 -> 30
                else -> 15
            }

        /**
         * 确定性计算同一天内所有存在时间重叠 `(startA < endB && startB < endA)` 的日程冲突对。
         */
        fun computeCalendarConflicts(
            datePrefix: String,
            events: List<FeishuCalendarEvent>,
        ): List<CalendarConflictPair> {
            data class TimedEvent(
                val event: FeishuCalendarEvent,
                val startMin: Int,
                val endMin: Int,
            )

            val dayEvents = events
                .filter { it.startTime.startsWith(datePrefix) }
                .mapNotNull { ev ->
                    val s = parseMinutes(ev.startTime) ?: return@mapNotNull null
                    val e = parseMinutes(ev.endTime) ?: return@mapNotNull null
                    if (e > s) TimedEvent(ev, s, e) else null
                }
                .sortedWith(compareBy<TimedEvent> { it.startMin }.thenBy { it.endMin }.thenBy { it.event.id })

            val conflicts = mutableListOf<CalendarConflictPair>()
            for (i in dayEvents.indices) {
                for (j in (i + 1) until dayEvents.size) {
                    val a = dayEvents[i]
                    val b = dayEvents[j]
                    // startA < endB && startB < endA
                    if (a.startMin < b.endMin && b.startMin < a.endMin) {
                        conflicts.add(
                            CalendarConflictPair(
                                first = a.event,
                                second = b.event,
                                overlapStartMinutes = maxOf(a.startMin, b.startMin),
                                overlapEndMinutes = minOf(a.endMin, b.endMin),
                            )
                        )
                    }
                }
            }
            return conflicts
        }

        fun conflictSignature(datePrefix: String, pair: CalendarConflictPair): String =
            "$datePrefix:${pair.first.id}@${pair.first.startTime}-${pair.first.endTime}|${pair.second.id}@${pair.second.startTime}-${pair.second.endTime}"

        private fun parseMinutes(dateTimeStr: String): Int? {
            if (dateTimeStr.length < 16) return null
            val parts = dateTimeStr.substring(11, 16).split(":")
            if (parts.size != 2) return null
            val h = parts[0].toIntOrNull() ?: return null
            val m = parts[1].toIntOrNull() ?: return null
            return h * 60 + m
        }
    }

    private val watchtowerSnapshots = LinkedHashMap<String, WatchtowerPageSnapshot>()
    private val reportedConflictSignatures = LinkedHashSet<String>()
    private val processedDeduplicationKeys = LinkedHashSet<String>()
    private val timedDedupKeys = LinkedHashMap<String, Long>()
    private val routinePrepBaselines = LinkedHashMap<String, RoutinePrepBaseline>()

    init {
        loadFromDisk()
    }

    @Synchronized
    fun getWatchtowerSnapshot(
        url: String,
        monitorId: String? = null,
        migrateLegacyUrlSnapshot: Boolean = false,
    ): WatchtowerPageSnapshot? {
        val cleanUrl = url.trim()
        if (monitorId == null) return watchtowerSnapshots[cleanUrl]
        val key = "monitor:$monitorId"
        val current = watchtowerSnapshots[key]
        if (current != null) return current.takeIf { it.url == cleanUrl }
        if (!migrateLegacyUrlSnapshot) return null
        return watchtowerSnapshots[cleanUrl]?.also { watchtowerSnapshots[key] = it }
    }

    @Synchronized
    fun hasProcessedDeduplicationKey(key: String): Boolean =
        processedDeduplicationKeys.contains(key) || timedDedupKeys.containsKey(key)

    @Synchronized
    fun hasActiveTimedDedupKey(key: String, nowEpochMs: Long, windowMs: Long): Boolean {
        val recorded = timedDedupKeys[key] ?: return false
        return nowEpochMs >= recorded && (nowEpochMs - recorded) < windowMs
    }

    @Synchronized
    internal fun releaseRetryableDedupKey(key: String) {
        if (processedDeduplicationKeys.remove(key) || timedDedupKeys.remove(key) != null) persistToDisk()
    }

    @Synchronized
    fun hasReportedConflictSignature(signature: String): Boolean = reportedConflictSignatures.contains(signature)

    @Synchronized
    fun shouldPrepareRoutineEvent(signal: ProactiveTriggerSignal.UpcomingEventPrepSignal, zoneId: ZoneId): Boolean {
        if (!signal.isRoutine || signal.isImportant) return true
        val series = signal.seriesKey
            ?: sha256Hex(signal.eventTitle.trim().replace(WHITESPACE_REGEX, " ").lowercase()).take(24)
        val start = Instant.ofEpochMilli(signal.startMs).atZone(zoneId).toLocalTime()
        // Compare the recurring schedule, without the occurrence date. The delivery key
        // below still includes the absolute times so changes within an occurrence are visible.
        val material = buildPrepMaterialHash(
            startMs = start.toNanoOfDay() / 1_000_000L,
            endMs = signal.endMs - signal.startMs,
            location = signal.location?.replace(WHITESPACE_REGEX, " "),
            notesSummary = signal.notesSummary?.replace(WHITESPACE_REGEX, " "),
            memoryMaterialSignature = prepMemorySignature(signal),
        )
        val previous = routinePrepBaselines[series]?.takeIf {
            signal.timestampEpochMs - it.seenAtMs in 0L until PREP_DEDUP_WINDOW_MS
        }
        val hasConflict = !signal.conflictSignature.isNullOrBlank()
        if (previous?.materialHash == material && previous.eventSignature == signal.eventSignature) {
            return previous.changed || hasConflict
        }
        val changed = previous != null && previous.materialHash != material
        routinePrepBaselines[series] = RoutinePrepBaseline(material, signal.eventSignature, changed, signal.timestampEpochMs)
        routinePrepBaselines.entries.removeIf { signal.timestampEpochMs - it.value.seenAtMs >= PREP_DEDUP_WINDOW_MS }
        persistToDisk()
        return changed || hasConflict
    }

    @Synchronized
    fun evaluate(
        signal: ProactiveTriggerSignal,
        zoneId: ZoneId = zoneIdProvider(),
    ): L1Outcome {
        val outcome = when (signal) {
            is ProactiveTriggerSignal.WatchtowerPageSignal -> evaluateWatchtower(signal)
            is ProactiveTriggerSignal.CalendarSnapshotSignal -> evaluateCalendar(signal, zoneId)
            is ProactiveTriggerSignal.UpcomingEventPrepSignal -> evaluateUpcomingEventPrep(signal, zoneId)
            is ProactiveTriggerSignal.WebhookInboundSignal -> evaluateWebhookInbound(signal)
            is ProactiveTriggerSignal.ClockCronSignal -> evaluateClockCron(signal, zoneId)
            is ProactiveTriggerSignal.EdgeNodeSensorSignal -> evaluateEdgeNode(signal)
            is ProactiveTriggerSignal.MemoryCommitmentSignal -> evaluateMemoryCommitment(signal)
            is ProactiveTriggerSignal.OverdueReminderPrepSignal -> evaluateOverdueReminderPrep(signal)
            is ProactiveTriggerSignal.TaskLifecycleSignal -> evaluateTaskLifecycle(signal)
            is ProactiveTriggerSignal.SelfWakeupSignal -> evaluateSelfWakeup(signal)
            is ProactiveTriggerSignal.TodoDeadlineSignal -> evaluateTodoDeadline(signal)
            is ProactiveTriggerSignal.ProactiveInsightSignal -> evaluateProactiveInsight(signal)
        }
        persistToDisk()
        return outcome
    }

    private fun recordTimedDedupKey(key: String, nowEpochMs: Long, windowMs: Long): Boolean {
        val existing = timedDedupKeys[key]
        if (existing != null && nowEpochMs >= existing && (nowEpochMs - existing) < windowMs) {
            return false
        }
        timedDedupKeys.remove(key)
        timedDedupKeys[key] = nowEpochMs
        // Prune expired entries beyond max rolling window (14d) or cap size
        val maxWindow = maxOf(PREP_DEDUP_WINDOW_MS, INSIGHT_DEDUP_WINDOW_MS)
        val iter = timedDedupKeys.entries.iterator()
        while (iter.hasNext()) {
            val entry = iter.next()
            val expired = nowEpochMs >= entry.value && (nowEpochMs - entry.value) >= maxWindow
            if (expired || timedDedupKeys.size > MAX_DEDUP_KEYS) {
                iter.remove()
            } else {
                break
            }
        }
        return true
    }

    private fun recordDedupKey(key: String): Boolean {
        val added = processedDeduplicationKeys.add(key)
        if (added && processedDeduplicationKeys.size > MAX_DEDUP_KEYS) {
            val iter = processedDeduplicationKeys.iterator()
            while (processedDeduplicationKeys.size > MAX_DEDUP_KEYS && iter.hasNext()) {
                iter.next()
                iter.remove()
            }
        }
        return added
    }

    private fun recordConflictSignature(sig: String): Boolean {
        val added = reportedConflictSignatures.add(sig)
        if (added && reportedConflictSignatures.size > MAX_DEDUP_KEYS) {
            val iter = reportedConflictSignatures.iterator()
            while (reportedConflictSignatures.size > MAX_DEDUP_KEYS && iter.hasNext()) {
                iter.next()
                iter.remove()
            }
        }
        return added
    }

    private fun loadFromDisk() {
        val file = persistenceFile ?: return
        if (!file.isFile) return
        val state = runCatching {
            persistenceJson.decodeFromString<PersistedL1State>(file.readText())
        }.getOrNull() ?: return
        watchtowerSnapshots.clear()
        watchtowerSnapshots.putAll(state.watchtowerSnapshots)
        reportedConflictSignatures.clear()
        reportedConflictSignatures.addAll(state.reportedConflictSignatures.takeLast(MAX_DEDUP_KEYS))
        processedDeduplicationKeys.clear()
        processedDeduplicationKeys.addAll(state.processedDeduplicationKeys.takeLast(MAX_DEDUP_KEYS))
        timedDedupKeys.clear()
        state.timedDedupKeys.entries.toList().takeLast(MAX_DEDUP_KEYS).forEach { (k, ts) ->
            if (k.isNotBlank()) timedDedupKeys[k] = ts
        }
        routinePrepBaselines.putAll(state.routinePrepBaselines)
    }

    private fun persistToDisk() {
        val file = persistenceFile ?: return
        val snapshot = PersistedL1State(
            watchtowerSnapshots = watchtowerSnapshots.toMap(),
            reportedConflictSignatures = reportedConflictSignatures.toList().takeLast(MAX_DEDUP_KEYS),
            processedDeduplicationKeys = processedDeduplicationKeys.toList().takeLast(MAX_DEDUP_KEYS),
            timedDedupKeys = timedDedupKeys.entries.toList().takeLast(MAX_DEDUP_KEYS).associate { it.key to it.value },
            routinePrepBaselines = routinePrepBaselines.toMap(),
        )
        ProactiveFilePersistence.atomicWrite0600(file, persistenceJson.encodeToString(snapshot))
    }

    private fun evaluateWatchtower(signal: ProactiveTriggerSignal.WatchtowerPageSignal): L1Outcome {
        val cleanUrl = signal.url.trim()
        require(cleanUrl.isNotEmpty()) { "Watchtower URL 不能为空" }
        val snapshotKey = signal.monitorId?.let { "monitor:$it" } ?: cleanUrl
        val previous = getWatchtowerSnapshot(cleanUrl, signal.monitorId)

        // 1. HTTP 304 Not Modified 或 ETag 完全命中 -> 0 Token 直接返回无变化
        if (signal.httpStatusCode == 304 && previous != null) {
            val nextUnchanged = previous.consecutiveUnchanged + 1
            val updated = previous.copy(
                consecutiveUnchanged = nextUnchanged,
                updatedAtEpochMs = signal.timestampEpochMs,
            )
            watchtowerSnapshots[snapshotKey] = updated
            return L1Outcome.DroppedUnchanged(
                reason = "HTTP 304 Not Modified",
                sha256 = previous.sha256,
                etag = previous.etag,
                consecutiveUnchanged = nextUnchanged,
                recommendedPollIntervalMinutes = recommendedIntervalMinutes(nextUnchanged),
            )
        }

        val cleanEtag = signal.etag?.trim()?.takeIf { it.isNotEmpty() }
        if (cleanEtag != null && previous != null && previous.etag == cleanEtag) {
            val nextUnchanged = previous.consecutiveUnchanged + 1
            val updated = previous.copy(
                consecutiveUnchanged = nextUnchanged,
                updatedAtEpochMs = signal.timestampEpochMs,
            )
            watchtowerSnapshots[snapshotKey] = updated
            return L1Outcome.DroppedUnchanged(
                reason = "HTTP ETag 未变化 ($cleanEtag)",
                sha256 = previous.sha256,
                etag = cleanEtag,
                consecutiveUnchanged = nextUnchanged,
                recommendedPollIntervalMinutes = recommendedIntervalMinutes(nextUnchanged),
            )
        }

        // 2. 归一化正文并计算 SHA-256 与 FNV-1a
        val lines = normalizeLines(signal.rawBody).take(maxStoredLines)
        if (lines.isEmpty()) {
            return L1Outcome.DroppedUnchanged(reason = "页面正文为空")
        }
        val normalizedJoined = lines.joinToString("\n")
        val sha256 = sha256Hex(normalizedJoined)
        val fnv = fnv1aHex(normalizedJoined)

        if (previous != null && previous.sha256 == sha256) {
            val nextUnchanged = previous.consecutiveUnchanged + 1
            val updated = previous.copy(
                etag = cleanEtag ?: previous.etag,
                consecutiveUnchanged = nextUnchanged,
                updatedAtEpochMs = signal.timestampEpochMs,
            )
            watchtowerSnapshots[snapshotKey] = updated
            return L1Outcome.DroppedUnchanged(
                reason = "归一化正文 SHA-256 未变化",
                sha256 = sha256,
                etag = updated.etag,
                consecutiveUnchanged = nextUnchanged,
                recommendedPollIntervalMinutes = recommendedIntervalMinutes(nextUnchanged),
            )
        }

        // 3. 提取最多 8 行新增与 8 行删除（与 DesktopWatchtower.swift 保持一致）
        val previousLines = previous?.lines ?: emptyList()
        val previousSet = previousLines.toHashSet()
        val currentSet = lines.toHashSet()

        val added = lines.filter { !previousSet.contains(it) }.take(maxReportedDiffLines)
        val removed = previousLines.filter { !currentSet.contains(it) }.take(maxReportedDiffLines)

        val nextSnapshot = WatchtowerPageSnapshot(
            url = cleanUrl,
            sha256 = sha256,
            fnvHash = fnv,
            etag = cleanEtag,
            lines = lines,
            snapshotsCount = (previous?.snapshotsCount ?: 0) + 1,
            consecutiveUnchanged = 0,
            updatedAtEpochMs = signal.timestampEpochMs,
        )
        watchtowerSnapshots[snapshotKey] = nextSnapshot

        val pageTitle = signal.title.ifBlank { cleanUrl }
        val deltaSummary = buildString {
            append("监控页面异动：$pageTitle ($cleanUrl)\n")
            if (signal.conditionPrompt.isNotBlank()) {
                append("用户关注条件：").append(CredentialRedactor.redact(signal.conditionPrompt.trim())).append('\n')
            }
            if (added.isNotEmpty()) {
                append("新增内容 (${added.size} 行)：\n")
                added.forEach { append("+ ").append(it).append('\n') }
            }
            if (removed.isNotEmpty()) {
                append("移除内容 (${removed.size} 行)：\n")
                removed.forEach { append("- ").append(it).append('\n') }
            }
        }.trim()

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "网页异动提醒 · $pageTitle",
            deltaSummary = deltaSummary,
            sha256 = sha256,
            etag = cleanEtag,
            addedLines = added,
            removedLines = removed,
            urgency = if (signal.digest) ProactiveUrgency.DIGEST else ProactiveUrgency.NORMAL,
        )
    }

    private fun evaluateCalendar(
        signal: ProactiveTriggerSignal.CalendarSnapshotSignal,
        zoneId: ZoneId,
    ): L1Outcome {
        val allConflicts = signal.precomputedConflicts ?: computeCalendarConflicts(signal.datePrefix, signal.events)
        if (allConflicts.isEmpty()) {
            return L1Outcome.DroppedUnchanged(reason = "${signal.datePrefix} 无日程时间冲突")
        }

        val newConflicts = allConflicts.filter { pair ->
            recordConflictSignature(conflictSignature(signal.datePrefix, pair))
        }
        if (newConflicts.isEmpty()) {
            return L1Outcome.DroppedUnchanged(reason = "${signal.datePrefix} 冲突日程此前已预警过")
        }
        persistToDisk()

        val freeSlots = FeishuCalendarClient.computeFreeSlots(
            datePrefix = signal.datePrefix,
            events = signal.events,
            minDurationMinutes = 30,
        )
        val deltaSummary = buildString {
            append("发现 ${signal.datePrefix} 共有 ${newConflicts.size} 处日程重叠冲突：\n")
            for (conflict in newConflicts) {
                append("• 「${conflict.first.summary}」(${conflict.first.startTime.takeLast(5)}-${conflict.first.endTime.takeLast(5)}) ")
                append("与「${conflict.second.summary}」(${conflict.second.startTime.takeLast(5)}-${conflict.second.endTime.takeLast(5)}) ")
                append("在 ${conflict.overlapRangeText} 重叠\n")
            }
            if (freeSlots.isNotEmpty()) {
                val slotText = freeSlots.take(3).joinToString("、") { "${it.start}-${it.end} (${it.minutes}m)" }
                append("当日可用备选空闲时段：$slotText")
            }
        }.trim()

        val today = Instant.ofEpochMilli(signal.timestampEpochMs).atZone(zoneId).toLocalDate()
        val conflictDate = runCatching { LocalDate.parse(signal.datePrefix) }.getOrElse { today }
        val dayLabel = when (conflictDate) {
            today -> "今天"
            today.plusDays(1) -> "明天"
            else -> signal.datePrefix
        }
        val latestOverlapEndMin = newConflicts.maxOf { it.overlapEndMinutes }
        val expiresAtEpochMs = conflictDate
            .atStartOfDay(zoneId)
            .plusMinutes(latestOverlapEndMin.toLong())
            .toInstant()
            .toEpochMilli()

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "$dayLabel 有 ${newConflicts.size} 处日程重叠",
            deltaSummary = deltaSummary,
            conflicts = newConflicts,
            suggestedFreeSlots = freeSlots,
            skipL2 = true,
            expiresAtEpochMs = expiresAtEpochMs,
        )
    }

    private fun evaluateClockCron(
        signal: ProactiveTriggerSignal.ClockCronSignal,
        zoneId: ZoneId,
    ): L1Outcome {
        val dedupKey = "cron:${signal.scheduleName}:${signal.dateString}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "定时任务 $dedupKey 今日已执行")
        }
        val dayEvents = signal.calendarEvents.filter { it.startTime.startsWith(signal.dateString) }
        val conflicts = computeCalendarConflicts(signal.dateString, dayEvents)
        val freeSlots = FeishuCalendarClient.computeFreeSlots(signal.dateString, dayEvents)
        val summary = if (dayEvents.isEmpty()) {
            "早安！${signal.dateString} 今日暂无日程。"
        } else {
            buildString {
                append("早安！今日（${signal.dateString}）共有 ${dayEvents.size} 场日程安排")
                if (conflicts.isNotEmpty()) {
                    append("（含 ${conflicts.size} 处时间冲突需留意）")
                }
                append("。\n")
                for (ev in dayEvents.sortedBy { it.startTime }) {
                    append("• ${ev.startTime.takeLast(5)}-${ev.endTime.takeLast(5)} ${ev.summary}（${ev.location}）\n")
                }
            }.trim()
        }
        val briefingDate = runCatching { LocalDate.parse(signal.dateString) }
            .getOrElse { Instant.ofEpochMilli(signal.timestampEpochMs).atZone(zoneId).toLocalDate() }
        val expiresAtEpochMs = briefingDate
            .atTime(LocalTime.of(22, 0))
            .atZone(zoneId)
            .toInstant()
            .toEpochMilli()

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "晨间 Pulse 简报 · ${signal.dateString}",
            deltaSummary = summary,
            conflicts = conflicts,
            suggestedFreeSlots = freeSlots,
            bypassL2ForScheduledBriefing = true,
            expiresAtEpochMs = expiresAtEpochMs,
        )
    }

    private fun evaluateUpcomingEventPrep(
        signal: ProactiveTriggerSignal.UpcomingEventPrepSignal,
        zoneId: ZoneId,
    ): L1Outcome {
        val memories = signal.recalledMemories.map { it.trim() }.filter { it.isNotEmpty() }
        val safeNotes = signal.notesSummary?.let { CredentialRedactor.redact(it).trim() }?.takeIf { it.isNotEmpty() }
        val safeLocation = signal.location?.let { CredentialRedactor.redact(it).trim() }?.takeIf { it.isNotEmpty() }
        if (!shouldPrepareRoutineEvent(signal, zoneId)) {
            return L1Outcome.DroppedUnchanged(reason = "常规周期例会无新增议程或实质变化，跳过会前准备")
        }
        val materialHash = buildPrepMaterialHash(
            startMs = signal.startMs,
            endMs = signal.endMs,
            location = safeLocation,
            notesSummary = safeNotes,
            memoryMaterialSignature = prepMemorySignature(signal),
            conflictSignature = signal.conflictSignature,
        )
        val dedupKey = buildPrepDedupKey(
            seriesKey = signal.seriesKey,
            eventSignature = signal.eventSignature,
            materialHash = materialHash,
        )
        if (!recordTimedDedupKey(dedupKey, signal.timestampEpochMs, PREP_DEDUP_WINDOW_MS)) {
            return L1Outcome.DroppedUnchanged(reason = "临近日程 $dedupKey 14 天内已生成过会前准备且无实质变更")
        }

        val deliverySignalId = "${signal.signalId.take(31)}_$materialHash"
        val safeTitle = CredentialRedactor.redact(signal.eventTitle.trim()).ifBlank { "临近日程" }
        val startLocal = Instant.ofEpochMilli(signal.startMs).atZone(zoneId).toLocalTime()
        val startTimeText = "%02d:%02d".format(startLocal.hour, startLocal.minute)

        // 非例会/标星会无记忆增量时：走轨道一发 1 行清爽时间/地点确定性轻提醒（skipL2 = true），绝不进 L2 编模板充数
        if (memories.isEmpty()) {
            val singleLine = buildString {
                append("「$safeTitle」将在 $startTimeText（约 ${signal.minutesUntilStart} 分钟后）开始")
                if (safeLocation != null) {
                    append("，地点：$safeLocation")
                }
                if (safeNotes != null) {
                    append("（${safeNotes.take(60)}）")
                }
                append("。")
            }
            return L1Outcome.PassedWithDelta(
                signalId = deliverySignalId,
                category = signal.category,
                topicKey = signal.topicKey,
                title = "「$safeTitle」${signal.minutesUntilStart} 分钟后开始",
                deltaSummary = singleLine,
                skipL2 = true,
                preferActiveDelivery = true,
                retryableDedupKey = dedupKey,
                expiresAtEpochMs = signal.endMs + UPCOMING_EVENT_EXPIRY_GRACE_MS,
            )
        }

        val deltaSummary = buildString {
            append("临近日程「$safeTitle」将在 $startTimeText（约 ${signal.minutesUntilStart} 分钟后）开始")
            if (safeLocation != null) {
                append("，地点：$safeLocation")
            }
            if (signal.deviceName.isNotBlank()) {
                append("（来源设备：${CredentialRedactor.redact(signal.deviceName)}）")
            }
            append("。\n")
            if (safeNotes != null) {
                append("议程备注：").append(safeNotes.take(180)).append('\n')
            }
            append("相关历史记忆：\n")
            memories.take(5).forEach { mem ->
                append("• ").append(CredentialRedactor.redact(mem).take(180)).append('\n')
            }
        }.trim()

        return L1Outcome.PassedWithDelta(
            signalId = deliverySignalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "会前提醒 · $safeTitle",
            deltaSummary = deltaSummary,
            preferActiveDelivery = true,
            expiresAtEpochMs = signal.endMs + UPCOMING_EVENT_EXPIRY_GRACE_MS,
        )
    }

    private fun prepMemorySignature(signal: ProactiveTriggerSignal.UpcomingEventPrepSignal): String =
        signal.memoryMaterialSignature.trim().ifEmpty {
            signal.recalledMemories.map { it.trim() }.filter { it.isNotEmpty() }.sorted().joinToString("\n")
        }

    private fun evaluateOverdueReminderPrep(signal: ProactiveTriggerSignal.OverdueReminderPrepSignal): L1Outcome {
        if (signal.overdueItems.isEmpty()) {
            return L1Outcome.DroppedUnchanged(reason = "无延期超过 24 小时的待办提醒")
        }
        val dedupKey = "prep:overdue:${signal.dateKey}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "延期提醒跟进 $dedupKey 今日已发送")
        }
        val safeItems = signal.overdueItems.take(8).map { CredentialRedactor.redact(it.trim()).take(160) }
        val deltaSummary = buildString {
            append("有 ${safeItems.size} 项待办已延期超过 24 小时：\n")
            safeItems.forEach { append("• ").append(it).append('\n') }
            append("是否需要改期，或先拆出最小第一步？")
        }.trim()

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "延期提醒温和跟进 · ${signal.dateKey}",
            deltaSummary = deltaSummary,
        )
    }

    private fun webhookKeys(signal: ProactiveTriggerSignal.WebhookInboundSignal) = listOfNotNull(
        "webhook:${signal.webhookId}:${signal.deliveryId}",
        // The HMAC authenticates the body, not the transport delivery ID.
        signal.signedPayloadHash?.let { "wh-body:${signal.webhookId}:$it" },
    )

    @Synchronized
    fun releaseFailedWebhook(signal: ProactiveTriggerSignal.WebhookInboundSignal) {
        if (processedDeduplicationKeys.removeAll(webhookKeys(signal))) persistToDisk()
    }

    private fun evaluateWebhookInbound(signal: ProactiveTriggerSignal.WebhookInboundSignal): L1Outcome {
        val keys = webhookKeys(signal)
        if (keys.any { it in processedDeduplicationKeys }) {
            return L1Outcome.DroppedUnchanged(reason = "Webhook 投递重复到达，已幂等忽略")
        }
        keys.forEach { recordDedupKey(it) }
        val safeName = CredentialRedactor.redact(signal.webhookName.trim()).ifBlank { signal.webhookId }
        val safeInstruction = CredentialRedactor.redact(signal.instruction.trim())
        val safePayload = CredentialRedactor.redact(signal.redactedPayload.trim()).take(4_000)
        val deltaSummary = buildString {
            append("收到个人 Webhook「$safeName」入站事件（delivery=${signal.deliveryId.take(32)}）\n")
            if (safeInstruction.isNotBlank()) {
                append("处理指引：$safeInstruction\n")
            }
            if (safePayload.isNotBlank()) {
                append("载荷摘要：\n").append(safePayload)
            }
        }.trim()

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "Webhook 触发 · $safeName",
            deltaSummary = deltaSummary,
        )
    }

    private fun evaluateEdgeNode(signal: ProactiveTriggerSignal.EdgeNodeSensorSignal): L1Outcome {
        val dedupKey = "edge:${signal.nodeId}:${signal.deduplicationKey}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "边缘节点事件 $dedupKey 已处理")
        }
        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "设备节点事件 · ${signal.nodeId}",
            deltaSummary = signal.summaryText,
        )
    }

    private fun evaluateMemoryCommitment(signal: ProactiveTriggerSignal.MemoryCommitmentSignal): L1Outcome {
        val dedupKey = "commitment:${signal.memoryId}:${signal.dueDateTime}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "承诺到期提醒 $dedupKey 已触发")
        }
        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "待办承诺到期提醒",
            deltaSummary = "到期事项（${signal.dueDateTime}）：${signal.commitmentText}",
        )
    }

    private fun evaluateTaskLifecycle(signal: ProactiveTriggerSignal.TaskLifecycleSignal): L1Outcome {
        val dedupKey = "lifecycle:${signal.taskId}:${signal.lifecycleState}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "任务生命周期事件 $dedupKey 已通知")
        }
        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = "任务状态提醒 · ${signal.taskId}",
            deltaSummary = signal.detail,
            approvalToolCallId = signal.approvalToolCallId,
        )
    }

    private fun evaluateSelfWakeup(signal: ProactiveTriggerSignal.SelfWakeupSignal): L1Outcome {
        val dedupKey = "wakeup:${signal.wakeupId}:${signal.signalId}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "自唤醒事件 $dedupKey 已触发")
        }
        val safeTitle = CredentialRedactor.redact(signal.title.trim()).take(100).ifBlank { "定时提醒" }
        val safeDetail = CredentialRedactor.redact(signal.detail.trim()).take(1_000)
        val safeCheckPrompt = signal.checkPrompt
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.let { CredentialRedactor.redact(it).take(2_000) }
        val deltaSummary = safeDetail.ifBlank { safeTitle }

        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = safeTitle,
            deltaSummary = deltaSummary,
            urgency = if (signal.userRequested) ProactiveUrgency.URGENT else ProactiveUrgency.NORMAL,
            skipL2 = true,
            userRequested = signal.userRequested,
            wakeupId = signal.wakeupId,
            originSignalId = signal.originSignalId,
            checkPrompt = safeCheckPrompt,
        )
    }

    private fun evaluateTodoDeadline(signal: ProactiveTriggerSignal.TodoDeadlineSignal): L1Outcome {
        val dedupKey = "todo:due:${signal.todoId}:${signal.dateKey}"
        if (!recordDedupKey(dedupKey)) {
            return L1Outcome.DroppedUnchanged(reason = "待办临期提醒 $dedupKey 已触发")
        }
        val safeTitle = CredentialRedactor.redact(signal.todoTitle.trim()).take(80).ifBlank { "待办临近提醒" }
        val safeBody = CredentialRedactor.redact(signal.reminderText.trim()).take(400).ifBlank { safeTitle }
        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = safeTitle,
            deltaSummary = safeBody,
            skipL2 = true,
            preferActiveDelivery = true,
            retryableDedupKey = dedupKey,
            expiresAtEpochMs = maxOf(signal.dueAtMs, signal.timestampEpochMs) + 24L * 3_600_000L,
        )
    }

    private fun evaluateProactiveInsight(signal: ProactiveTriggerSignal.ProactiveInsightSignal): L1Outcome {
        // Deduplicate the changed fact separately, retaining the original topic for mute and feedback.
        val dedupKey = "insight:${signal.insightTopicHash}" + (signal.changeFingerprint?.let { ":$it" } ?: "")
        if (!recordTimedDedupKey(dedupKey, signal.timestampEpochMs, INSIGHT_DEDUP_WINDOW_MS)) {
            return L1Outcome.DroppedUnchanged(reason = "主动洞察主题 $dedupKey 7 天内已留言")
        }
        val safeTitle = CredentialRedactor.redact(signal.title.trim()).take(48).ifBlank { "顺手提醒你一句" }
        val safeBody = CredentialRedactor.redact(signal.body.trim()).take(140)
        if (safeBody.isBlank()) {
            return L1Outcome.DroppedUnchanged(reason = "主动洞察正文为空")
        }
        return L1Outcome.PassedWithDelta(
            signalId = signal.signalId,
            category = signal.category,
            topicKey = signal.topicKey,
            title = safeTitle,
            deltaSummary = safeBody,
            skipL2 = true,
            preferActiveDelivery = signal.activeDelivery,
            includesNotificationContext = signal.includesNotificationContext,
            retryableDedupKey = dedupKey,
            expiresAtEpochMs = signal.timestampEpochMs + 72L * 3_600_000L,
        )
    }
}

/**
 * L2 廉价小模型快判输入。
 */
@Serializable
data class L2EvaluationRequest(
    val signalId: String,
    val category: TriggerCategory,
    val topicKey: String,
    val deltaSummary: String,
)

/**
 * L2 廉价小模型快判输出（对齐 `amber-cloud-self-plan.md` §6.2 与 `DesktopBoardWriter.swift:71-91`）。
 */
@Serializable
data class L2NoteworthyScore(
    val noteworthy: Boolean,
    val urgency: Int = 3,
    val importance: Int = 3,
    val actionable: Boolean = true,
    val recommendedChannel: String = "im_direct",
    val summary: String,
) {
    /**
     * 综合评分 $S = \text{urgency} \times \text{importance}$（范围 1..25）。
     */
    val compositeScore: Int
        get() = urgency.coerceIn(1, 5) * importance.coerceIn(1, 5)
}

/**
 * 第二级漏斗（L2）：小模型 `noteworthy` 评分 Provider 接口。
 *
 * 仅定义接口，生产可接 DeepSeek Flash / Haiku，测试使用假实现验证调用次数与过滤逻辑。
 */
fun interface NoteworthyJudgeProvider {
    suspend fun evaluate(request: L2EvaluationRequest): L2NoteworthyScore
}

/**
 * 容错 JSON 解析器（移植并扩展自 `DesktopBoardWriter.parseSummary` `DesktopBoardWriter.swift:85-91`）。
 * 允许模型返回带代码块围栏或前后说明文字的 JSON。
 */
object NoteworthyResponseParser {
    private val json = Json { ignoreUnknownKeys = true }

    fun parse(rawText: String): L2NoteworthyScore? {
        val openIdx = rawText.indexOf('{')
        val closeIdx = rawText.lastIndexOf('}')
        if (openIdx < 0 || closeIdx <= openIdx) return null
        val slice = rawText.substring(openIdx, closeIdx + 1)
        return parseObject(slice, requireAll = false)
    }

    /** Live L2 output must satisfy the declared schema before it can authorize an interruption. */
    fun parseModelReply(text: String): L2NoteworthyScore? = parseObject(text, requireAll = true)

    private fun parseObject(text: String, requireAll: Boolean): L2NoteworthyScore? {
        val obj = runCatching { json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
        fun string(key: String) = (obj[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
        fun literal(key: String) = (obj[key] as? JsonPrimitive)?.takeUnless { it.isString }
        val summary = string("summary")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val noteworthy = literal("noteworthy")?.booleanOrNull ?: return null
        fun score(key: String): Int? = if (!requireAll && key !in obj) {
            if (noteworthy) 4 else 1
        } else literal(key)?.intOrNull?.takeIf { it in 1..5 }
        val urgency = score("urgency") ?: return null
        val importance = score("importance") ?: return null
        val actionable = if (!requireAll && "actionable" !in obj) noteworthy
            else literal("actionable")?.booleanOrNull ?: return null
        val channel = if (!requireAll && "recommended_channel" !in obj) "im_direct"
            else string("recommended_channel")?.takeIf { it == "im_direct" || it == "pulse" } ?: return null
        return L2NoteworthyScore(noteworthy, urgency, importance, actionable, channel, summary.take(400))
    }
}

/**
 * 第三级漏斗（L3）：产出主动触达结构化卡片。
 */
object L3ProactiveCardProducer {
    private const val MAX_CALLBACK_DATA_BYTES = 64

    fun buildCard(
        delta: L1Outcome.PassedWithDelta,
        l2Score: L2NoteworthyScore?,
        extraPulseItems: List<String> = emptyList(),
    ): OutboundCard {
        val headerTemplate = when {
            delta.approvalToolCallId != null -> "amber"
            delta.urgency == ProactiveUrgency.URGENT || (l2Score?.compositeScore ?: 15) >= 20 -> "red"
            delta.conflicts.isNotEmpty() -> "amber"
            else -> "wathet"
        }

        val markdown = buildString {
            if (l2Score != null && l2Score.summary.isNotBlank()) {
                append("**摘要**：").append(l2Score.summary).append("\n\n")
            }
            append(delta.deltaSummary)
            if (extraPulseItems.isNotEmpty()) {
                append("\n\n**静默时段 / 后台汇总事项（${extraPulseItems.size} 项）**：\n")
                for (item in extraPulseItems) {
                    append("• ").append(item).append('\n')
                }
            }
            if (delta.approvalToolCallId != null) {
                append("\n\n> 高风险或写操作需在已配对授信 App 前台批准，IM 内仅提供拒绝按钮。")
            }
        }.trim()

        val defaultButtons = if (delta.approvalToolCallId != null) {
            listOf(
                OutboundButton(
                    text = "❌ 拒绝此次操作",
                    actionData = "im_approval:deny:${delta.approvalToolCallId}",
                    style = ButtonStyle.DANGER,
                )
            )
        } else {
            listOf(
                OutboundButton(
                    text = "🔍 让 Amber 处理",
                    actionData = "pa:act:${delta.signalId}",
                    style = ButtonStyle.PRIMARY,
                ),
                OutboundButton(
                    text = "⏰ 1 小时后",
                    actionData = "pa:snooze:${delta.signalId}",
                    style = ButtonStyle.DEFAULT,
                ),
                OutboundButton(
                    text = "🔕 减少此类",
                    actionData = "pa:mute:${delta.signalId}",
                    style = ButtonStyle.DANGER,
                ),
            ).filter { it.actionData.toByteArray(StandardCharsets.UTF_8).size <= MAX_CALLBACK_DATA_BYTES }
        }

        val rawCard = OutboundCard(
            title = delta.title,
            markdownBody = markdown,
            headerTemplate = headerTemplate,
            buttons = defaultButtons,
            approvalToolCallId = delta.approvalToolCallId,
            highRisk = true,
        )
        return rawCard.copy(buttons = ImApprovalGate.sanitizeOutboundButtons(rawCard))
    }
}

package app.amber.cloud.proactive

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/**
 * 静默时段配置（默认 23:00–08:00，支持跨零点与同日区间，可配置）。
 */
data class QuietHoursConfig(
    val enabled: Boolean = true,
    val start: LocalTime = LocalTime.of(23, 0),
    val end: LocalTime = LocalTime.of(8, 0),
    val zoneId: ZoneId = ZoneId.of("Asia/Shanghai"),
) {
    /**
     * 判断给定时间戳是否处于静默时段内（左闭右开 `[start, end)`）。
     */
    fun isInQuietHours(epochMs: Long): Boolean {
        if (!enabled) return false
        val localTime = Instant.ofEpochMilli(epochMs).atZone(zoneId).toLocalTime()
        return isInQuietHours(localTime)
    }

    fun isInQuietHours(localTime: LocalTime): Boolean {
        if (!enabled) return false
        return if (start <= end) {
            // 同日区间，例如 13:00 - 14:00
            !localTime.isBefore(start) && localTime.isBefore(end)
        } else {
            // 跨午夜区间，默认 23:00 - 08:00
            !localTime.isBefore(start) || localTime.isBefore(end)
        }
    }
}

/**
 * 打扰预算桶配置（对齐 `amber-cloud-self-plan.md` §6.3）。
 */
data class InterruptionBudgetConfig(
    val dailyMaxPushes: Int = 5,
    val dailyMaxNotifications: Int = 3,
    val maxPerCategoryPerDay: Int = 2,
    val topicCooldownMs: Long = 2 * 60 * 60 * 1000L,
    val globalCooldownMs: Long = 0L,
    val defaultMinScore: Int = 9,
    val decayedMinScoreAfterIgnore: Int = 18,
    val consecutiveIgnoresForDecay: Int = 3,
    val zoneId: ZoneId = ZoneId.of("Asia/Shanghai"),
    /** 主题级忽略衰减自动恢复步长（默认每 7 天自然衰减 1 次忽略计数，避免主题被永久拉黑）。 */
    val ignoreDecayRecoveryStepMs: Long = DEFAULT_IGNORE_DECAY_RECOVERY_STEP_MS,
    /** 单主题跟踪的最大连续忽略次数上限（保证长期可恢复）。 */
    val maxTrackedConsecutiveIgnores: Int = DEFAULT_MAX_TRACKED_IGNORES,
) {
    companion object {
        const val DEFAULT_IGNORE_DECAY_RECOVERY_STEP_MS: Long = 7L * 86_400_000L
        const val DEFAULT_MAX_TRACKED_IGNORES: Int = 6
    }
}

/**
 * 可配置后台心跳预算与调度参数（对齐共识终稿 §4.2）：
 * - `intervalMinutes`: 0 表示关闭，启用有效范围 `15..1440`（推荐 30），无第二个 enabled 开关；
 * - `maxDigsPerDay`: 每日实际补挖次数上限 `0..48`（默认 8）；
 * - `maxTokensPerDay`: 每日新功能模型 token 上限 `0..500_000`（默认 60_000）；
 * - `maxDeliveriesPerDay`: 每日主动补充条数上限 `0..5`（默认 2，实际与全局日额取较小值）。
 */
data class HeartbeatConfig(
    val intervalMinutes: Int = DEFAULT_INTERVAL_MINUTES,
    val maxDigsPerDay: Int = DEFAULT_MAX_DIGS_PER_DAY,
    val maxTokensPerDay: Int = DEFAULT_MAX_TOKENS_PER_DAY,
    val maxDeliveriesPerDay: Int = DEFAULT_MAX_DELIVERIES_PER_DAY,
) {
    val isEnabled: Boolean
        get() = intervalMinutes > 0

    init {
        validateIntervalMinutes(intervalMinutes)
        validateMaxDigsPerDay(maxDigsPerDay)
        validateMaxTokensPerDay(maxTokensPerDay)
        validateMaxDeliveriesPerDay(maxDeliveriesPerDay)
    }

    companion object {
        const val DEFAULT_INTERVAL_MINUTES = 30
        const val RECOMMENDED_INTERVAL_MINUTES = 30
        const val MIN_ACTIVE_INTERVAL_MINUTES = 15
        const val MAX_INTERVAL_MINUTES = 1_440
        const val DEFAULT_MAX_DIGS_PER_DAY = 8
        const val MAX_DIGS_PER_DAY = 48
        const val DEFAULT_MAX_TOKENS_PER_DAY = 60_000
        const val MAX_TOKENS_PER_DAY = 500_000
        const val DEFAULT_MAX_DELIVERIES_PER_DAY = 2
        const val MAX_DELIVERIES_PER_DAY = 5

        fun validateIntervalMinutes(value: Int) {
            require(value == 0 || value in MIN_ACTIVE_INTERVAL_MINUTES..MAX_INTERVAL_MINUTES) {
                "heartbeatIntervalMinutes 必须为 0（关闭）或 $MIN_ACTIVE_INTERVAL_MINUTES..$MAX_INTERVAL_MINUTES 之间的整数"
            }
        }

        fun validateMaxDigsPerDay(value: Int) {
            require(value in 0..MAX_DIGS_PER_DAY) {
                "heartbeatMaxDigsPerDay 必须在 0..$MAX_DIGS_PER_DAY 之间"
            }
        }

        fun validateMaxTokensPerDay(value: Int) {
            require(value in 0..MAX_TOKENS_PER_DAY) {
                "heartbeatMaxTokensPerDay 必须在 0..$MAX_TOKENS_PER_DAY 之间"
            }
        }

        fun validateMaxDeliveriesPerDay(value: Int) {
            require(value in 0..MAX_DELIVERIES_PER_DAY) {
                "heartbeatMaxDeliveriesPerDay 必须在 0..$MAX_DELIVERIES_PER_DAY 之间"
            }
        }
    }
}

/**
 * 单次新功能模型调用的当日 token 原子预留凭据（§4.3.2）。
 * 预留时计入当日消耗，完成后按真实 usage 退补差额。崩溃、超时或缺失 usage 时保留全部预留额。
 */
data class HeartbeatTokenReservation(
    val id: String,
    val day: LocalDate,
    val reservedTokens: Int,
)

/**
 * 节制阀门裁决结果。
 */
sealed class RestraintVerdict {
    data class AllowedToPush(
        val remainingDailyBudget: Int,
        val tier: Int,
        val silentDelivery: Boolean,
        val urgency: ProactiveUrgency = ProactiveUrgency.NORMAL,
        /** true 表示仅静默落盘为动态便签/摘要，不外发 APNs/IM 强推送、不扣强推日额（Q6 解耦）。 */
        val silentNoteOnly: Boolean = false,
        val insightNoteReason: String? = null,
    ) : RestraintVerdict()

    data class SuppressedQuietHours(
        val reason: String,
        val bufferedForMorningBriefing: Boolean = true,
        val silentDiscoveryRecorded: Boolean = false,
    ) : RestraintVerdict()

    data class DeferredByBudget(
        val reason: String,
        val bufferedForMorningBriefing: Boolean = true,
        val silentDiscoveryRecorded: Boolean = false,
    ) : RestraintVerdict()

    data class DroppedLowScore(
        val reason: String,
        val score: Int,
        val requiredScore: Int,
    ) : RestraintVerdict()
}

/**
 * 后台静默发现便签（Q6 发现与推送解耦）：
 * 免打扰时段或推送冷却/预算受限时仅抑制强推送，发现结果仍落盘为静默便签供用户随时查阅或晨报汇总，不扣强推送额度。
 */
@Serializable
data class SilentDiscoveryNote(
    val signalId: String,
    val topicKey: String,
    val title: String,
    val summary: String,
    val score: Int,
    val suppressionReason: String,
    val recordedAtEpochMs: Long,
    val isPrivate: Boolean = false,
)

/**
 * 主题级忽略衰减与预计自动恢复时间快照。
 */
@Serializable
data class DecayedTopicDto(
    val topicKey: String,
    val consecutiveIgnores: Int,
    val effectiveMinScore: Int,
    val nextRecoveryAtEpochMs: Long? = null,
)

enum class ProactiveFeedbackAction(val wire: String) {
    OPENED("opened"),
    REPLIED("replied"),
    DISMISS("dismiss"),
    SNOOZE("snooze"),
    MUTE_TOPIC("mute_topic"),
}

data class FeedbackOutcome(
    val applied: Boolean,
    val mutedUntilEpochMs: Long? = null,
)

@Serializable
data class MutedTopicDto(
    val topicKey: String,
    val untilEpochMs: Long,
)

@Serializable
data class RestraintStatusSnapshot(
    val quietHoursEnabled: Boolean,
    val quietHoursStart: String,
    val quietHoursEnd: String,
    val zoneId: String,
    val dailyMaxPushes: Int,
    val pushesToday: Int,
    val remainingToday: Int,
    val dailyMaxNotifications: Int = 3,
    val notificationsToday: Int = 0,
    val bufferedPulseCount: Int,
    val mutedTopicsCount: Int,
    val pulseEnabled: Boolean = true,
    val pulseTime: String = "08:30",
    val commitmentExtractionEnabled: Boolean = true,
    val autoReactionsEnabled: Boolean = true,
    val mutedTopics: List<MutedTopicDto> = emptyList(),
    val heartbeatIntervalMinutes: Int = HeartbeatConfig.DEFAULT_INTERVAL_MINUTES,
    val heartbeatMaxDigsPerDay: Int = HeartbeatConfig.DEFAULT_MAX_DIGS_PER_DAY,
    val heartbeatMaxTokensPerDay: Int = HeartbeatConfig.DEFAULT_MAX_TOKENS_PER_DAY,
    val heartbeatMaxDeliveriesPerDay: Int = HeartbeatConfig.DEFAULT_MAX_DELIVERIES_PER_DAY,
    val heartbeatDigsToday: Int = 0,
    val heartbeatTokensUsedToday: Int = 0,
    val heartbeatTokensReservedToday: Int = 0,
    val heartbeatDeliveriesToday: Int = 0,
    val heartbeatLastCheckAtMs: Long? = null,
    val heartbeatLastOutcome: String? = null,
    val heartbeatNextEligibleAtMs: Long? = null,
    val heartbeatConfigVersion: Long = 0L,
    val pushHidePreview: Boolean = false,
    val silentNotesCount: Int = 0,
    val decayedTopics: List<DecayedTopicDto> = emptyList(),
)

/**
 * 四维节制守门员（静默时段 + 打扰预算桶 + 渠道分级 + 负反馈自动降频）与可配置心跳预算守门，支持 0600 原子持久化。
 */
class ProactiveRestraintGate(
    quietHours: QuietHoursConfig = QuietHoursConfig(),
    budgetConfig: InterruptionBudgetConfig = InterruptionBudgetConfig(),
    private val persistenceFile: File? = null,
    private val heartbeatSeed: HeartbeatConfig = HeartbeatConfig(),
) {
    @Serializable
    private data class PersistedRestraintState(
        val version: Int = 1,
        val quietHoursEnabled: Boolean = true,
        val quietHoursStart: String = "23:00",
        val quietHoursEnd: String = "08:00",
        val zoneId: String = "Asia/Shanghai",
        val dailyMaxPushes: Int = 5,
        val dailyMaxNotifications: Int = 3,
        val currentDay: String? = null,
        val pushesToday: Int = 0,
        val notificationsToday: Int = 0,
        val categoryCountsToday: Map<String, Int> = emptyMap(),
        val lastGlobalPushEpochMs: Long = Long.MIN_VALUE,
        val lastPushByTopic: Map<String, Long> = emptyMap(),
        val consecutiveIgnoresByTopic: Map<String, Int> = emptyMap(),
        val lastIgnoreEpochMsByTopic: Map<String, Long> = emptyMap(),
        val mutedUntilByTopic: Map<String, Long> = emptyMap(),
        val bufferedPulseItems: List<String> = emptyList(),
        val silentDiscoveryNotes: List<SilentDiscoveryNote> = emptyList(),
        val bufferedExpiredWakeupIds: List<String> = emptyList(),
        val pulseEnabled: Boolean = true,
        val pulseTime: String = "08:30",
        val commitmentExtractionEnabled: Boolean = true,
        val autoReactionsEnabled: Boolean = true,
        val appliedFeedbackKeys: List<String> = emptyList(),
        val urgentDay: String? = null,
        val urgentPushesToday: Int = 0,
        val pendingFeedbackByTopic: Map<String, String> = emptyMap(),
        val heartbeatIntervalMinutes: Int? = null,
        val heartbeatMaxDigsPerDay: Int? = null,
        val heartbeatMaxTokensPerDay: Int? = null,
        val heartbeatMaxDeliveriesPerDay: Int? = null,
        val heartbeatDay: String? = null,
        val heartbeatDigsToday: Int = 0,
        val heartbeatTokensToday: Int = 0,
        val heartbeatDeliveriesToday: Int = 0,
        val heartbeatLastCheckAtMs: Long? = null,
        val heartbeatLastOutcome: String? = null,
        val heartbeatConfigVersion: Long = 0L,
        val consumedHeartbeatSignalIds: List<String> = emptyList(),
        val silentHeartbeatSignalIds: Set<String> = emptySet(),
        val pushHidePreview: Boolean = false,
    )

    companion object {
        private const val MAX_PULSE_ITEMS = 100
        private const val MAX_SILENT_DISCOVERY_NOTES = 100
        private const val MAX_APPLIED_FEEDBACK_KEYS = 500
        private const val MAX_PENDING_FEEDBACK_TOPICS = 500
        private const val MAX_CONSUMED_HEARTBEAT_SIGNALS = 200
        private const val MAX_DAILY_URGENT_PUSHES = 10
        private val HH_MM_REGEX = Regex("""^([01]\d|2[0-3]):[0-5]\d$""")
        private val TIME_FMT: DateTimeFormatter = DateTimeFormatter.ofPattern("HH:mm")
        private val persistenceJson = Json { ignoreUnknownKeys = true; prettyPrint = true; encodeDefaults = true }

        private fun parseConfigTime(raw: String): LocalTime {
            val trimmed = raw.trim()
            require(HH_MM_REGEX.matches(trimmed)) { "时间必须为 HH:mm 格式" }
            return LocalTime.parse(trimmed, TIME_FMT)
        }

        internal fun categoryKeyOf(topicKey: String): String? = when {
            topicKey.startsWith("prep:event:") -> "prep"
            topicKey.startsWith("prep:overdue") -> "overdue"
            topicKey.startsWith("calendar:") -> "conflict"
            topicKey.startsWith("insight:") -> "insight"
            else -> null
        }
    }

    @Volatile
    var quietHours: QuietHoursConfig = quietHours
        private set

    @Volatile
    var budgetConfig: InterruptionBudgetConfig = budgetConfig
        private set

    @Volatile
    var heartbeatConfig: HeartbeatConfig = heartbeatSeed
        private set

    private var currentDay: LocalDate? = null
    private var pushesToday: Int = 0
    private var notificationsToday: Int = 0
    private val categoryCountsToday = mutableMapOf<String, Int>()
    private var urgentDay: LocalDate? = null
    private var urgentPushesToday: Int = 0
    private var pulseEnabled: Boolean = true
    private var pulseTime: LocalTime = LocalTime.of(8, 30)
    private var commitmentExtractionEnabled: Boolean = true
    private var autoReactionsEnabled: Boolean = true
    private var pushHidePreview: Boolean = false
    private var lastGlobalPushEpochMs: Long = Long.MIN_VALUE
    private val lastPushByTopic = mutableMapOf<String, Long>()
    private val consecutiveIgnoresByTopic = mutableMapOf<String, Int>()
    private val lastIgnoreEpochMsByTopic = mutableMapOf<String, Long>()
    private val mutedUntilByTopic = mutableMapOf<String, Long>()
    private val bufferedPulseItems = ArrayDeque<String>()
    private val silentDiscoveryNotes = ArrayDeque<SilentDiscoveryNote>()
    private val bufferedExpiredWakeupIds = LinkedHashSet<String>()
    private val appliedFeedbackKeys = LinkedHashSet<String>()
    private val pendingFeedbackByTopic = LinkedHashMap<String, String>()

    private var heartbeatDay: LocalDate? = null
    private var heartbeatDigsToday: Int = 0
    private var heartbeatTokensToday: Int = 0
    private var heartbeatDeliveriesToday: Int = 0
    private var heartbeatLastCheckAtMs: Long? = null
    private var heartbeatLastOutcome: String? = null
    private var heartbeatConfigVersion: Long = 0L
    private val consumedHeartbeatSignalIds = LinkedHashSet<String>()
    private val silentHeartbeatSignalIds = mutableSetOf<String>()
    private val activeTokenReservations = LinkedHashMap<String, HeartbeatTokenReservation>()
    private var tokenReservationSeq: Long = 0L

    private var committedState: PersistedRestraintState? = null

    init {
        loadFromDisk()
        if (persistenceFile != null) committedState = stateSnapshot()
    }

    @Synchronized
    fun updateConfig(
        quietHoursEnabled: Boolean? = null,
        quietHoursStart: String? = null,
        quietHoursEnd: String? = null,
        dailyMaxPushes: Int? = null,
        dailyMaxNotifications: Int? = null,
        pulseEnabled: Boolean? = null,
        pulseTime: String? = null,
        commitmentExtractionEnabled: Boolean? = null,
        autoReactionsEnabled: Boolean? = null,
        heartbeatIntervalMinutes: Int? = null,
        heartbeatMaxDigsPerDay: Int? = null,
        heartbeatMaxTokensPerDay: Int? = null,
        heartbeatMaxDeliveriesPerDay: Int? = null,
        pushHidePreview: Boolean? = null,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): RestraintStatusSnapshot {
        val nextStart = quietHoursStart?.let(::parseConfigTime) ?: quietHours.start
        val nextEnd = quietHoursEnd?.let(::parseConfigTime) ?: quietHours.end
        val nextQuiet = quietHours.copy(enabled = quietHoursEnabled ?: quietHours.enabled, start = nextStart, end = nextEnd)
        var nextBudget = budgetConfig
        if (dailyMaxPushes != null) {
            require(dailyMaxPushes in 1..100) { "dailyMaxPushes 必须在 1..100 之间" }
            nextBudget = nextBudget.copy(dailyMaxPushes = dailyMaxPushes)
        }
        if (dailyMaxNotifications != null) {
            require(dailyMaxNotifications in 0..20) { "dailyMaxNotifications 必须在 0..20 之间" }
            nextBudget = nextBudget.copy(dailyMaxNotifications = dailyMaxNotifications)
        }
        val nextPulseEnabled = pulseEnabled ?: this.pulseEnabled
        val nextPulseTime = if (pulseTime != null) {
            parseConfigTime(pulseTime)
        } else {
            this.pulseTime
        }
        val nextCommitmentExtractionEnabled = commitmentExtractionEnabled ?: this.commitmentExtractionEnabled
        val nextAutoReactionsEnabled = autoReactionsEnabled ?: this.autoReactionsEnabled
        val nextPushHidePreview = pushHidePreview ?: this.pushHidePreview

        val nextHeartbeatInterval = heartbeatIntervalMinutes ?: heartbeatConfig.intervalMinutes
        val nextHeartbeatMaxDigs = heartbeatMaxDigsPerDay ?: heartbeatConfig.maxDigsPerDay
        val nextHeartbeatMaxTokens = heartbeatMaxTokensPerDay ?: heartbeatConfig.maxTokensPerDay
        val nextHeartbeatMaxDeliveries = heartbeatMaxDeliveriesPerDay ?: heartbeatConfig.maxDeliveriesPerDay
        val nextHeartbeat = HeartbeatConfig(
            intervalMinutes = nextHeartbeatInterval,
            maxDigsPerDay = nextHeartbeatMaxDigs,
            maxTokensPerDay = nextHeartbeatMaxTokens,
            maxDeliveriesPerDay = nextHeartbeatMaxDeliveries,
        )
        val heartbeatChanged = nextHeartbeat != heartbeatConfig
        val nextVersion = if (heartbeatChanged) heartbeatConfigVersion + 1L else heartbeatConfigVersion

        persistToDisk(
            quiet = nextQuiet,
            budget = nextBudget,
            pulseEnabledValue = nextPulseEnabled,
            pulseTimeValue = nextPulseTime,
            commitmentExtractionEnabledValue = nextCommitmentExtractionEnabled,
            autoReactionsEnabledValue = nextAutoReactionsEnabled,
            pushHidePreviewValue = nextPushHidePreview,
            heartbeatValue = nextHeartbeat,
            heartbeatConfigVersionValue = nextVersion,
        )
        quietHours = nextQuiet
        budgetConfig = nextBudget
        this.pulseEnabled = nextPulseEnabled
        this.pulseTime = nextPulseTime
        this.commitmentExtractionEnabled = nextCommitmentExtractionEnabled
        this.autoReactionsEnabled = nextAutoReactionsEnabled
        this.pushHidePreview = nextPushHidePreview
        this.heartbeatConfig = nextHeartbeat
        this.heartbeatConfigVersion = nextVersion
        return statusSnapshot(nowEpochMs)
    }

    @Synchronized
    fun statusSnapshot(nowEpochMs: Long = System.currentTimeMillis()): RestraintStatusSnapshot {
        val today = Instant.ofEpochMilli(nowEpochMs).atZone(budgetConfig.zoneId).toLocalDate()
        val effectivePushesToday = when {
            currentDay == today -> pushesToday
            currentDay?.isAfter(today) == true -> pushesToday
            else -> 0
        }
        val effectiveNotificationsToday = when {
            currentDay == today -> notificationsToday
            currentDay?.isAfter(today) == true -> notificationsToday
            else -> 0
        }
        val effectiveHeartbeatDigs = when {
            heartbeatDay == today -> heartbeatDigsToday
            heartbeatDay?.isAfter(today) == true -> heartbeatDigsToday
            else -> 0
        }
        val effectiveHeartbeatTokens = when {
            heartbeatDay == today -> heartbeatTokensToday
            heartbeatDay?.isAfter(today) == true -> heartbeatTokensToday
            else -> 0
        }
        val effectiveHeartbeatDeliveries = when {
            heartbeatDay == today -> heartbeatDeliveriesToday
            heartbeatDay?.isAfter(today) == true -> heartbeatDeliveriesToday
            else -> 0
        }
        val effectiveDay = maxOf(heartbeatDay ?: today, today)
        val effectiveReserved = activeTokenReservations.values
            .filter { it.day == effectiveDay }
            .sumOf { it.reservedTokens }
        val nextEligibleAtMs = computeNextEligibleHeartbeatAtMsLocked(nowEpochMs)
        val activeMutedTopics = mutedUntilByTopic.entries
            .filter { nowEpochMs < it.value }
            .sortedBy { it.key }
            .map { MutedTopicDto(topicKey = it.key, untilEpochMs = it.value) }
        val decayedTopics = consecutiveIgnoresByTopic.keys.sorted().mapNotNull { topicKey ->
            val (effectiveCount, _) = computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = false)
            if (effectiveCount <= 0) return@mapNotNull null
            val minScore = if (effectiveCount >= budgetConfig.consecutiveIgnoresForDecay) {
                budgetConfig.decayedMinScoreAfterIgnore
            } else {
                budgetConfig.defaultMinScore
            }
            val nextRecoveryAt = computeNextRecoveryAtMsLocked(topicKey, nowEpochMs, effectiveCount)
            DecayedTopicDto(
                topicKey = topicKey,
                consecutiveIgnores = effectiveCount,
                effectiveMinScore = minScore,
                nextRecoveryAtEpochMs = nextRecoveryAt,
            )
        }
        return RestraintStatusSnapshot(
            quietHoursEnabled = quietHours.enabled,
            quietHoursStart = quietHours.start.format(TIME_FMT),
            quietHoursEnd = quietHours.end.format(TIME_FMT),
            zoneId = quietHours.zoneId.id,
            dailyMaxPushes = budgetConfig.dailyMaxPushes,
            pushesToday = effectivePushesToday,
            remainingToday = (budgetConfig.dailyMaxPushes - effectivePushesToday).coerceAtLeast(0),
            dailyMaxNotifications = budgetConfig.dailyMaxNotifications,
            notificationsToday = effectiveNotificationsToday,
            bufferedPulseCount = bufferedPulseItems.size,
            mutedTopicsCount = activeMutedTopics.size,
            pulseEnabled = pulseEnabled,
            pulseTime = pulseTime.format(TIME_FMT),
            commitmentExtractionEnabled = commitmentExtractionEnabled,
            autoReactionsEnabled = autoReactionsEnabled,
            mutedTopics = activeMutedTopics,
            heartbeatIntervalMinutes = heartbeatConfig.intervalMinutes,
            heartbeatMaxDigsPerDay = heartbeatConfig.maxDigsPerDay,
            heartbeatMaxTokensPerDay = heartbeatConfig.maxTokensPerDay,
            heartbeatMaxDeliveriesPerDay = heartbeatConfig.maxDeliveriesPerDay,
            heartbeatDigsToday = effectiveHeartbeatDigs,
            heartbeatTokensUsedToday = effectiveHeartbeatTokens,
            heartbeatTokensReservedToday = effectiveReserved,
            heartbeatDeliveriesToday = effectiveHeartbeatDeliveries,
            heartbeatLastCheckAtMs = heartbeatLastCheckAtMs,
            heartbeatLastOutcome = heartbeatLastOutcome,
            heartbeatNextEligibleAtMs = nextEligibleAtMs,
            heartbeatConfigVersion = heartbeatConfigVersion,
            pushHidePreview = pushHidePreview,
            silentNotesCount = silentDiscoveryNotes.size,
            decayedTopics = decayedTopics,
        )
    }

    private fun computeNextEligibleHeartbeatAtMsLocked(nowEpochMs: Long): Long? {
        if (!heartbeatConfig.isEnabled) return null
        val intervalMs = heartbeatConfig.intervalMinutes * 60_000L
        val base = heartbeatLastCheckAtMs?.let { it + intervalMs } ?: nowEpochMs
        return maxOf(base, nowEpochMs)
    }

    /**
     * 按配置时区滚动心跳自然日计数；时钟回拨（`today < heartbeatDay`）严禁重开日额。
     * 返回 true 表示当前日期已被重置（dirty）。
     */
    private fun rolloverHeartbeatDayLocked(nowEpochMs: Long): Boolean {
        val today = Instant.ofEpochMilli(nowEpochMs).atZone(budgetConfig.zoneId).toLocalDate()
        val recorded = heartbeatDay
        if (recorded == today) return false
        if (recorded != null && recorded.isAfter(today)) {
            // Clock rollback: never reopen daily quotas.
            return false
        }
        heartbeatDay = today
        heartbeatDigsToday = 0
        heartbeatTokensToday = 0
        heartbeatDeliveriesToday = 0
        return true
    }

    @Synchronized
    fun currentHeartbeatConfigVersion(): Long = heartbeatConfigVersion

    /**
     * 判断当前时刻是否具备一次心跳调度资格（§4.2 & §4.3.1 & Q6 发现/推送解耦）：
     * - 心跳未关闭（intervalMinutes > 0）；
     * - 若 `allowQuietHoursDiscovery = false`（兼容默认），静默时段内返回 false；
     *   若 `allowQuietHoursDiscovery = true`（Q6 后台静默发现模式），静默时段仅抑制强推送而不阻断后台发现；
     * - 距上次检查已满 `intervalMinutes`（时钟回拨不触发，时钟前跳仅触发本次）。
     */
    @Synchronized
    fun isHeartbeatTickDue(nowEpochMs: Long, allowQuietHoursDiscovery: Boolean = false): Boolean {
        if (!heartbeatConfig.isEnabled) return false
        if (!allowQuietHoursDiscovery && quietHours.isInQuietHours(nowEpochMs)) return false
        val last = heartbeatLastCheckAtMs ?: return true
        if (nowEpochMs < last) return false
        val intervalMs = heartbeatConfig.intervalMinutes * 60_000L
        return (nowEpochMs - last) >= intervalMs
    }

    /**
     * 判断当日是否还有剩余补挖额度（不含静默时段检查）。
     */
    @Synchronized
    fun hasRemainingHeartbeatDigs(nowEpochMs: Long): Boolean {
        rolloverHeartbeatDayLocked(nowEpochMs)
        return heartbeatConfig.maxDigsPerDay > 0 && heartbeatDigsToday < heartbeatConfig.maxDigsPerDay
    }

    /**
     * 记录一次心跳检查完成时间与最近结果码，防止时钟前跳或重启后补跑错过的所有 tick（不消耗 dig 额度）。
     */
    @Synchronized
    fun recordHeartbeatCheck(nowEpochMs: Long, outcome: String? = null) {
        rolloverHeartbeatDayLocked(nowEpochMs)
        val prev = heartbeatLastCheckAtMs
        var changed = false
        if (prev == null || nowEpochMs >= prev) {
            heartbeatLastCheckAtMs = nowEpochMs
            changed = true
        }
        val cleanOutcome = outcome?.trim()?.take(64)?.takeIf { it.isNotEmpty() }
        if (cleanOutcome != null && cleanOutcome != heartbeatLastOutcome) {
            heartbeatLastOutcome = cleanOutcome
            changed = true
        }
        if (changed) {
            persistToDisk()
        }
    }

    @Synchronized
    fun isTopicMuted(topicKey: String, nowEpochMs: Long = System.currentTimeMillis()): Boolean {
        val until = mutedUntilByTopic[topicKey] ?: return false
        return nowEpochMs < until
    }

    /**
     * 出站前原子占用一次当日补挖额度（调用真正发出即记一次，包括超时；离线/关机/撤权在调用前拦截不扣额）。
     * 当 `forSilentDiscovery = true` 时，静默时段不阻断后台静默发现，仅受心跳开关与每日补挖额度约束。
     */
    fun tryConsumeHeartbeatDig(nowEpochMs: Long, forSilentDiscovery: Boolean = false): Boolean =
        tryReserveHeartbeatDig(nowEpochMs, forSilentDiscovery = forSilentDiscovery) != null

    @Synchronized
    fun tryReserveHeartbeatDig(nowEpochMs: Long, forSilentDiscovery: Boolean = false): LocalDate? {
        if (!heartbeatConfig.isEnabled || (!forSilentDiscovery && quietHours.isInQuietHours(nowEpochMs))) return null
        rolloverHeartbeatDayLocked(nowEpochMs)
        if (heartbeatConfig.maxDigsPerDay <= 0 || heartbeatDigsToday >= heartbeatConfig.maxDigsPerDay) {
            return null
        }
        heartbeatDigsToday += 1
        val prev = heartbeatLastCheckAtMs
        if (prev == null || nowEpochMs >= prev) {
            heartbeatLastCheckAtMs = nowEpochMs
        }
        persistToDisk()
        return heartbeatDay
    }

    /** The mailbox rejected this reservation before assigning a call ID. */
    @Synchronized
    fun refundUndispatchedHeartbeatDig(reservedDay: LocalDate) {
        if (heartbeatDay == reservedDay && heartbeatDigsToday > 0) {
            heartbeatDigsToday--
            persistToDisk()
        }
    }

    /**
     * 为单次新功能模型调用原子预留当日 token 额度（输入估算 + 可强制最大输出）。
     * 预留时持久化计入 `heartbeatTokensToday`，结算时按实际 usage 退补差额。
     * 崩溃、超时或缺失 usage 时保留全部预留额。
     * 当 `forSilentDiscovery = true` 时，静默时段仍允许后台静默发现消耗当日 token 预算（不触发强推送）。
     */
    @Synchronized
    fun reserveHeartbeatTokens(
        estimatedUpperBoundTokens: Int,
        nowEpochMs: Long,
        forSilentDiscovery: Boolean = false,
    ): HeartbeatTokenReservation? {
        if (estimatedUpperBoundTokens <= 0) return null
        if (!heartbeatConfig.isEnabled || (!forSilentDiscovery && quietHours.isInQuietHours(nowEpochMs))) return null
        rolloverHeartbeatDayLocked(nowEpochMs)
        if (estimatedUpperBoundTokens > heartbeatConfig.maxTokensPerDay - heartbeatTokensToday) {
            return null
        }
        val day = heartbeatDay ?: Instant.ofEpochMilli(nowEpochMs).atZone(budgetConfig.zoneId).toLocalDate()
        val id = "tok_${++tokenReservationSeq}_${nowEpochMs}"
        val reservation = HeartbeatTokenReservation(id = id, day = day, reservedTokens = estimatedUpperBoundTokens)
        heartbeatTokensToday += estimatedUpperBoundTokens
        activeTokenReservations[id] = reservation
        try {
            persistToDisk()
        } catch (t: Throwable) {
            activeTokenReservations.remove(id)
            throw t
        }
        return reservation
    }

    /**
     * 结算一次 token 预留：
     * - `actualUsedTokens != null`：释放多预留部分（或补记超额部分），并落盘；
     * - `actualUsedTokens == null`（缺失 usage / 超时 / 失败）：保留全部预留额，仅清除活跃预留标记。
     */
    @Synchronized
    fun settleHeartbeatTokens(
        reservation: HeartbeatTokenReservation,
        actualUsedTokens: Int?,
        nowEpochMs: Long = System.currentTimeMillis(),
    ) {
        val removed = activeTokenReservations.remove(reservation.id) ?: return
        rolloverHeartbeatDayLocked(nowEpochMs)
        if (actualUsedTokens != null && actualUsedTokens >= 0 && heartbeatDay == removed.day) {
            val delta = actualUsedTokens - removed.reservedTokens
            heartbeatTokensToday = (heartbeatTokensToday + delta).coerceAtLeast(0)
            persistToDisk()
        }
    }

    @Synchronized
    fun remainingHeartbeatTokensToday(nowEpochMs: Long): Int {
        rolloverHeartbeatDayLocked(nowEpochMs)
        return (heartbeatConfig.maxTokensPerDay - heartbeatTokensToday).coerceAtLeast(0)
    }

    @Synchronized
    fun hasConsumedHeartbeatSignal(signalId: String): Boolean {
        val clean = signalId.trim()
        return clean.isNotEmpty() && clean in consumedHeartbeatSignalIds
    }

    @Synchronized
    fun canReviewSelfWakeup(topicKey: String, nowMs: Long): Boolean {
        val today = Instant.ofEpochMilli(nowMs).atZone(budgetConfig.zoneId).toLocalDate()
        if (!heartbeatConfig.isEnabled || quietHours.isInQuietHours(nowMs) || isTopicMuted(topicKey, nowMs)) return false
        if (currentDay != null && !today.isAfter(currentDay) &&
            (pushesToday >= budgetConfig.dailyMaxPushes ||
                (categoryCountsToday["insight"] ?: 0) >= budgetConfig.maxPerCategoryPerDay)
        ) return false
        if (lastGlobalPushEpochMs != Long.MIN_VALUE && nowMs - lastGlobalPushEpochMs < budgetConfig.globalCooldownMs) return false
        return lastPushByTopic[topicKey]?.let { nowMs - it >= budgetConfig.topicCooldownMs } ?: true
    }

    /**
     * 心跳/补挖补充消息的最终单次消费型守门（§4.2 & §4.3.5 & Q6 发现/推送解耦）：
     * - 同一 `signalId` 在 gate 持久化状态中仅扣额一次，崩溃重放不重复扣额；
     * - 校验心跳开启、静默时段、全局日额与 `heartbeatMaxDeliveriesPerDay` 的较小值、话题冷却与静音；
     * - 私有来源（`isPrivateSource = true`）严禁写入晨报缓冲，且强制静默投递（`silentDelivery = true`）；
     * - 当 `allowSilentNoteOnDeliverySuppression = true` 时：免打扰时段、冷却期或推送日额耗尽仅抑制外发强推送，
     *   仍允许静默落盘为动态便签（`silentNoteOnly = true`，不扣 `pushesToday` / `notificationsToday` / `heartbeatDeliveriesToday`）。
     */
    @Synchronized
    fun evaluateAndConsumeHeartbeatDelivery(
        signalId: String,
        topicKey: String,
        summary: String,
        score: Int,
        noteworthy: Boolean,
        nowEpochMs: Long,
        isPrivateSource: Boolean,
        title: String = "",
        allowSilentNoteOnDeliverySuppression: Boolean = false,
        hasNewPublicFact: Boolean = false,
    ): RestraintVerdict {
        val cleanSignalId = signalId.trim()
        require(cleanSignalId.isNotEmpty()) { "signalId 不能为空" }
        val newFact = hasNewPublicFact && !isPrivateSource

        if (!heartbeatConfig.isEnabled) {
            return RestraintVerdict.DeferredByBudget(
                reason = "后台心跳已关闭，撤销待发布资格",
                bufferedForMorningBriefing = false,
            )
        }
        rolloverHeartbeatDayLocked(nowEpochMs)
        val effectiveDailyCap = minOf(heartbeatConfig.maxDeliveriesPerDay, budgetConfig.dailyMaxPushes)
        if (effectiveDailyCap <= 0 && !allowSilentNoteOnDeliverySuppression) {
            return RestraintVerdict.DeferredByBudget(
                reason = "每日主动补充上限为 0",
                bufferedForMorningBriefing = false,
            )
        }
        // Idempotent replay after crash between gate persist and SQLite append: never double-charge.
        if (cleanSignalId in consumedHeartbeatSignalIds) {
            if (nowEpochMs < (mutedUntilByTopic[topicKey] ?: 0L)) {
                return RestraintVerdict.DeferredByBudget("话题已静音", bufferedForMorningBriefing = false)
            }
            if (quietHours.isInQuietHours(nowEpochMs)) {
                if (allowSilentNoteOnDeliverySuppression) {
                    return RestraintVerdict.AllowedToPush(
                        remainingDailyBudget = (effectiveDailyCap - heartbeatDeliveriesToday).coerceAtLeast(0),
                        tier = 1,
                        silentDelivery = true,
                        urgency = ProactiveUrgency.DIGEST,
                        silentNoteOnly = true,
                    )
                }
                return RestraintVerdict.SuppressedQuietHours("当前处于静默时段", bufferedForMorningBriefing = false)
            }
            val tier = when {
                isPrivateSource -> 2
                score >= 20 -> 3
                score >= 14 -> 2
                else -> 1
            }
            return RestraintVerdict.AllowedToPush(
                remainingDailyBudget = (effectiveDailyCap - heartbeatDeliveriesToday).coerceAtLeast(0),
                tier = tier,
                silentDelivery = isPrivateSource || tier <= 2 || cleanSignalId in silentHeartbeatSignalIds,
                urgency = ProactiveUrgency.NORMAL,
            )
        }

        if (allowSilentNoteOnDeliverySuppression) {
            if (nowEpochMs < (mutedUntilByTopic[topicKey] ?: 0L)) {
                return RestraintVerdict.DeferredByBudget(
                    reason = "话题 $topicKey 处于用户负反馈冷却期",
                    bufferedForMorningBriefing = false,
                )
            }
            val (ignores, ignoreDirty) = computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = true)
            val effectiveMinScore = if (ignores >= budgetConfig.consecutiveIgnoresForDecay) {
                budgetConfig.decayedMinScoreAfterIgnore
            } else {
                budgetConfig.defaultMinScore
            }
            if (!noteworthy || score < effectiveMinScore) {
                if (ignoreDirty) persistToDisk()
                return RestraintVerdict.DroppedLowScore(
                    reason = "L2 评分未达主动触达阈值 (noteworthy=$noteworthy, score=$score, required=$effectiveMinScore)",
                    score = score,
                    requiredScore = effectiveMinScore,
                )
            }
            val today = Instant.ofEpochMilli(nowEpochMs).atZone(budgetConfig.zoneId).toLocalDate()
            val effectivePushesToday = when {
                currentDay == today -> pushesToday
                currentDay?.isAfter(today) == true -> pushesToday
                else -> 0
            }
            val inTopicCooldown = lastPushByTopic[topicKey]?.let { nowEpochMs - it < budgetConfig.topicCooldownMs } == true
            val inGlobalCooldown = budgetConfig.globalCooldownMs > 0L &&
                lastGlobalPushEpochMs != Long.MIN_VALUE &&
                nowEpochMs - lastGlobalPushEpochMs < budgetConfig.globalCooldownMs &&
                score < 20
            val suppressionReason = when {
                quietHours.isInQuietHours(nowEpochMs) -> "quiet_hours"
                inTopicCooldown && !newFact -> "topic_cooldown"
                inGlobalCooldown -> "global_cooldown"
                effectiveDailyCap <= 0 || heartbeatDeliveriesToday >= effectiveDailyCap || effectivePushesToday >= budgetConfig.dailyMaxPushes -> "daily_budget"
                else -> null
            }
            if (suppressionReason != null) {
                val safeTitle = if (isPrivateSource) "授权邮件跟进" else title.ifBlank { summary.take(40) }.ifBlank { "后台发现" }
                val safeSummary = if (isPrivateSource) "授权邮件跟进有新来信" else summary.take(400)
                recordSilentDiscoveryLocked(
                    SilentDiscoveryNote(
                        signalId = cleanSignalId,
                        topicKey = topicKey,
                        title = safeTitle,
                        summary = safeSummary,
                        score = score,
                        suppressionReason = suppressionReason,
                        recordedAtEpochMs = nowEpochMs,
                        isPrivate = isPrivateSource,
                    )
                )
                persistToDisk()
                return RestraintVerdict.AllowedToPush(
                    remainingDailyBudget = (effectiveDailyCap - heartbeatDeliveriesToday).coerceAtLeast(0),
                    tier = 1,
                    silentDelivery = true,
                    urgency = ProactiveUrgency.DIGEST,
                    silentNoteOnly = true,
                )
            }
        }

        if (heartbeatDeliveriesToday >= effectiveDailyCap) {
            return RestraintVerdict.DeferredByBudget(
                reason = "今日主动补充条数已达上限 ($effectiveDailyCap 条/天)",
                bufferedForMorningBriefing = false,
            )
        }

        val verdict = evaluateAndConsumeLocked(
            topicKey = topicKey,
            summary = if (isPrivateSource) "" else summary,
            score = if (isPrivateSource) minOf(score, 19) else score,
            noteworthy = noteworthy,
            nowEpochMs = nowEpochMs,
            isScheduledBriefing = false,
            urgency = ProactiveUrgency.NORMAL,
            userRequested = false,
            signalId = cleanSignalId,
            allowMorningBuffer = false,
            title = if (isPrivateSource) "" else title,
            hasNewFact = newFact,
        ) { silentDelivery ->
            // Record both budgets and the idempotency key in the same atomic gate write.
            heartbeatDeliveriesToday += 1
            consumedHeartbeatSignalIds.add(cleanSignalId)
            if (silentDelivery) silentHeartbeatSignalIds.add(cleanSignalId)
            while (consumedHeartbeatSignalIds.size > MAX_CONSUMED_HEARTBEAT_SIGNALS) {
                val iter = consumedHeartbeatSignalIds.iterator()
                if (!iter.hasNext()) break
                silentHeartbeatSignalIds.remove(iter.next())
                iter.remove()
            }
        }
        if (verdict is RestraintVerdict.AllowedToPush) {
            val finalTier = if (isPrivateSource && verdict.tier > 2) 2 else verdict.tier
            val finalSilent = isPrivateSource || verdict.silentDelivery
            val remainingCombined = minOf(
                verdict.remainingDailyBudget,
                (effectiveDailyCap - heartbeatDeliveriesToday).coerceAtLeast(0),
            )
            return verdict.copy(
                remainingDailyBudget = remainingCombined,
                tier = finalTier,
                silentDelivery = finalSilent,
            )
        }
        return verdict
    }

    /**
     * 幂等应用用户对单条主动卡片的反馈（按 signalId + action 去重并 0600 原子持久化）。
     */
    @Synchronized
    fun applyFeedback(
        signalId: String,
        topicKey: String,
        action: ProactiveFeedbackAction,
        nowEpochMs: Long,
        muteHours: Int = 168,
        beforeApply: () -> Unit = {},
    ): FeedbackOutcome {
        val dedupKey = "$signalId:${action.wire}"
        if (dedupKey in appliedFeedbackKeys) {
            return FeedbackOutcome(applied = false)
        }
        beforeApply()
        appliedFeedbackKeys.add(dedupKey)
        while (appliedFeedbackKeys.size > MAX_APPLIED_FEEDBACK_KEYS) {
            val iter = appliedFeedbackKeys.iterator()
            if (!iter.hasNext()) break
            iter.next()
            iter.remove()
        }
        var mutedUntil: Long? = null
        when (action) {
            ProactiveFeedbackAction.OPENED,
            ProactiveFeedbackAction.REPLIED -> {
                clearTopicIgnoreLocked(topicKey)
            }
            ProactiveFeedbackAction.DISMISS -> {
                incrementTopicIgnoreLocked(topicKey, nowEpochMs)
                if (topicKey.startsWith("prep:event:") || topicKey.startsWith("insight:")) {
                    val until = nowEpochMs + muteHours.coerceIn(1, 720) * 3_600_000L
                    mutedUntilByTopic[topicKey] = maxOf(mutedUntilByTopic[topicKey] ?: 0L, until)
                    mutedUntil = mutedUntilByTopic[topicKey]
                }
            }
            ProactiveFeedbackAction.MUTE_TOPIC -> {
                val until = nowEpochMs + muteHours.coerceIn(1, 720) * 3_600_000L
                mutedUntilByTopic[topicKey] = until
                mutedUntil = until
            }
            ProactiveFeedbackAction.SNOOZE -> Unit
        }
        pendingFeedbackByTopic.remove(topicKey, signalId)
        persistToDisk()
        return FeedbackOutcome(applied = true, mutedUntilEpochMs = mutedUntil)
    }

    @Synchronized
    fun unmuteTopic(topicKey: String): RestraintStatusSnapshot {
        if (mutedUntilByTopic.remove(topicKey) != null) {
            persistToDisk()
        }
        return statusSnapshot()
    }

    /**
     * 记录用户忽略或负反馈，用于按主题自动上调触发阈值，并绑定时间戳以便后续按时间衰减自愈。
     */
    @Synchronized
    fun recordTopicIgnored(topicKey: String, nowEpochMs: Long = System.currentTimeMillis()) {
        incrementTopicIgnoreLocked(topicKey, nowEpochMs)
        persistToDisk()
    }

    @Synchronized
    fun recordTopicResponded(topicKey: String) {
        clearTopicIgnoreLocked(topicKey)
        pendingFeedbackByTopic.remove(topicKey)
        persistToDisk()
    }

    /**
     * 返回某主题在 `nowEpochMs` 时刻经时间衰减自愈后的有效连续忽略次数（不写入磁盘）。
     */
    @Synchronized
    fun effectiveTopicIgnoreCount(topicKey: String, nowEpochMs: Long = System.currentTimeMillis()): Int =
        computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = false).first

    /**
     * 返回某主题在 `nowEpochMs` 时刻的有效最低触达分值门槛（反映主题级忽略衰减与自愈恢复）。
     */
    @Synchronized
    fun effectiveMinScoreForTopic(topicKey: String, nowEpochMs: Long = System.currentTimeMillis()): Int {
        val ignores = computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = false).first
        return if (ignores >= budgetConfig.consecutiveIgnoresForDecay) {
            budgetConfig.decayedMinScoreAfterIgnore
        } else {
            budgetConfig.defaultMinScore
        }
    }

    /**
     * 静默落盘一条发现便签（不扣强推送额度、不更新强推送冷却、幂等去重并 0600 原子持久化）。
     */
    @Synchronized
    fun recordSilentDiscovery(note: SilentDiscoveryNote): Boolean {
        val added = recordSilentDiscoveryLocked(note)
        if (added) persistToDisk()
        return added
    }

    @Synchronized
    fun listSilentDiscoveries(limit: Int = 50): List<SilentDiscoveryNote> =
        silentDiscoveryNotes.toList().takeLast(limit.coerceIn(1, MAX_SILENT_DISCOVERY_NOTES)).reversed()

    @Synchronized
    fun drainSilentDiscoveries(): List<SilentDiscoveryNote> {
        val copy = silentDiscoveryNotes.toList()
        if (silentDiscoveryNotes.isNotEmpty()) {
            silentDiscoveryNotes.clear()
            persistToDisk()
        }
        return copy
    }

    private fun computeDecayedIgnoreCountLocked(
        topicKey: String,
        nowEpochMs: Long,
        mutate: Boolean,
    ): Pair<Int, Boolean> {
        val raw = consecutiveIgnoresByTopic[topicKey] ?: 0
        if (raw <= 0) {
            if (mutate && (topicKey in consecutiveIgnoresByTopic || topicKey in lastIgnoreEpochMsByTopic)) {
                consecutiveIgnoresByTopic.remove(topicKey)
                lastIgnoreEpochMsByTopic.remove(topicKey)
                return 0 to true
            }
            return 0 to false
        }
        val stepMs = budgetConfig.ignoreDecayRecoveryStepMs
        if (stepMs <= 0L) return raw to false
        val lastAt = lastIgnoreEpochMsByTopic[topicKey]
        if (lastAt == null) {
            // 兼容旧版持久化文件：首次观测到无时间戳的忽略计数时，启动自愈时钟避免永久拉黑
            if (mutate) {
                lastIgnoreEpochMsByTopic[topicKey] = nowEpochMs
                return raw to true
            }
            return raw to false
        }
        if (nowEpochMs <= lastAt) return raw to false
        val stepsRecovered = ((nowEpochMs - lastAt) / stepMs).toInt()
        if (stepsRecovered <= 0) return raw to false
        val decayed = (raw - stepsRecovered).coerceAtLeast(0)
        if (mutate) {
            if (decayed == 0) {
                consecutiveIgnoresByTopic.remove(topicKey)
                lastIgnoreEpochMsByTopic.remove(topicKey)
            } else {
                consecutiveIgnoresByTopic[topicKey] = decayed
                lastIgnoreEpochMsByTopic[topicKey] = lastAt + stepsRecovered * stepMs
            }
            return decayed to true
        }
        return decayed to false
    }

    private fun computeNextRecoveryAtMsLocked(
        topicKey: String,
        nowEpochMs: Long,
        effectiveCount: Int,
    ): Long? {
        if (effectiveCount <= 0) return null
        val stepMs = budgetConfig.ignoreDecayRecoveryStepMs
        if (stepMs <= 0L) return null
        val lastAt = lastIgnoreEpochMsByTopic[topicKey] ?: return nowEpochMs + stepMs
        if (nowEpochMs <= lastAt) return lastAt + stepMs
        val stepsElapsed = (nowEpochMs - lastAt) / stepMs
        return lastAt + (stepsElapsed + 1L) * stepMs
    }

    private fun incrementTopicIgnoreLocked(topicKey: String, nowEpochMs: Long): Int {
        val (current, _) = computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = true)
        val cap = budgetConfig.maxTrackedConsecutiveIgnores.coerceAtLeast(budgetConfig.consecutiveIgnoresForDecay)
        val next = (current + 1).coerceAtMost(cap)
        consecutiveIgnoresByTopic[topicKey] = next
        lastIgnoreEpochMsByTopic[topicKey] = nowEpochMs
        return next
    }

    private fun clearTopicIgnoreLocked(topicKey: String) {
        consecutiveIgnoresByTopic.remove(topicKey)
        lastIgnoreEpochMsByTopic.remove(topicKey)
    }

    private fun recordSilentDiscoveryLocked(note: SilentDiscoveryNote): Boolean {
        val cleanId = note.signalId.trim()
        if (cleanId.isNotEmpty() && silentDiscoveryNotes.any { it.signalId == cleanId }) {
            return false
        }
        if (silentDiscoveryNotes.size >= MAX_SILENT_DISCOVERY_NOTES) {
            silentDiscoveryNotes.removeFirst()
        }
        silentDiscoveryNotes.addLast(
            note.copy(
                signalId = cleanId.ifEmpty { "silent_${note.topicKey.take(32)}_${note.recordedAtEpochMs}" },
                topicKey = note.topicKey.take(160),
                title = note.title.take(100),
                summary = note.summary.take(400),
            )
        )
        return true
    }

    @Synchronized
    fun muteTopicForDays(topicKey: String, nowEpochMs: Long, days: Int = 7) {
        mutedUntilByTopic[topicKey] = nowEpochMs + days * 86_400_000L
        persistToDisk()
    }

    /**
     * 取出并清空在静默时段或预算受限时攒下的待汇总条目（供晨间 Pulse 简报消费）。
     */
    @Synchronized
    fun drainBufferedPulseItems(): List<String> {
        val copy = bufferedPulseItems.toList()
        if (bufferedPulseItems.isNotEmpty()) {
            bufferedPulseItems.clear()
            persistToDisk()
        }
        return copy
    }

    @Synchronized
    fun peekBufferedPulseItems(): List<String> = bufferedPulseItems.toList()

    /** A crash after buffering and before marking the wakeup expired can replay this call. */
    @Synchronized
    fun bufferExpiredWakeup(wakeupId: String, summary: String) {
        if (!bufferedExpiredWakeupIds.add(wakeupId)) return
        if (bufferedExpiredWakeupIds.size > MAX_PULSE_ITEMS) {
            bufferedExpiredWakeupIds.remove(bufferedExpiredWakeupIds.first())
        }
        bufferForMorning(summary)
        persistToDisk()
    }

    @Synchronized
    fun evaluateAndConsume(
        topicKey: String,
        summary: String,
        score: Int,
        noteworthy: Boolean,
        nowEpochMs: Long,
        isScheduledBriefing: Boolean = false,
        urgency: ProactiveUrgency = ProactiveUrgency.NORMAL,
        userRequested: Boolean = false,
        signalId: String? = null,
        allowMorningBuffer: Boolean = true,
        preferActiveDelivery: Boolean = false,
        title: String = "",
        insight: Boolean = false,
        hasNewInsightFact: Boolean = false,
    ): RestraintVerdict = evaluateAndConsumeLocked(
        topicKey, summary, score, noteworthy, nowEpochMs, isScheduledBriefing,
        urgency, userRequested, signalId, allowMorningBuffer, preferActiveDelivery, title, insight,
        hasNewFact = insight && hasNewInsightFact,
    )

    private fun evaluateAndConsumeLocked(
        topicKey: String,
        summary: String,
        score: Int,
        noteworthy: Boolean,
        nowEpochMs: Long,
        isScheduledBriefing: Boolean,
        urgency: ProactiveUrgency,
        userRequested: Boolean,
        signalId: String?,
        allowMorningBuffer: Boolean,
        preferActiveDelivery: Boolean = false,
        title: String = "",
        insight: Boolean = false,
        hasNewFact: Boolean = false,
        onNormalPush: (silentDelivery: Boolean) -> Unit = {},
    ): RestraintVerdict {
        val cleanSignalId = signalId?.trim()?.takeIf { it.isNotEmpty() }
        val exemptFromImplicitIgnore = isScheduledBriefing || (urgency == ProactiveUrgency.URGENT && userRequested)
        val today = Instant.ofEpochMilli(nowEpochMs).atZone(budgetConfig.zoneId).toLocalDate()
        var dirty = false
        fun recordSilentNote(reason: String): Boolean {
            if (!noteworthy || summary.isBlank()) return false
            val added = recordSilentDiscoveryLocked(
                SilentDiscoveryNote(
                    signalId = cleanSignalId ?: "silent_${topicKey.take(32)}_$nowEpochMs",
                    topicKey = topicKey,
                    title = title.ifBlank { summary.take(40) },
                    summary = summary.take(400),
                    score = score,
                    suppressionReason = reason,
                    recordedAtEpochMs = nowEpochMs,
                )
            )
            if (added) dirty = true
            return true
        }
        if (currentDay != today) {
            // L2 evaluations can finish out of order across midnight.
            if (currentDay?.isAfter(today) == true) {
                return RestraintVerdict.DeferredByBudget("事项属于已结算日期", bufferedForMorningBriefing = false)
            }
            currentDay = today
            pushesToday = 0
            notificationsToday = 0
            categoryCountsToday.clear()
            dirty = true
        }
        if (urgentDay != today) {
            if (urgentDay?.isAfter(today) == true) {
                return RestraintVerdict.DeferredByBudget("事项属于已结算日期", bufferedForMorningBriefing = false)
            }
            urgentDay = today
            urgentPushesToday = 0
            dirty = true
        }

        // 0A. DIGEST：只静默落盘便签并写入晨报缓冲，不扣强推预算
        if (!isScheduledBriefing && urgency == ProactiveUrgency.DIGEST) {
            val mutedUntil = mutedUntilByTopic[topicKey] ?: 0L
            if (nowEpochMs < mutedUntil) {
                if (dirty) persistToDisk()
                return RestraintVerdict.DeferredByBudget(
                    reason = "话题 $topicKey 处于用户负反馈冷却期",
                    bufferedForMorningBriefing = false,
                )
            }
            if (!noteworthy) {
                if (dirty) persistToDisk()
                return RestraintVerdict.DroppedLowScore(
                    reason = "L2 评分未达主动触达阈值 (noteworthy=false, score=$score, required=${budgetConfig.defaultMinScore})",
                    score = score,
                    requiredScore = budgetConfig.defaultMinScore,
                )
            }
            var recorded = false
            if (summary.isNotBlank()) {
                bufferForMorning(summary)
                recorded = recordSilentNote("digest")
                dirty = true
            }
            if (dirty) persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "已转入 Pulse 汇总",
                bufferedForMorningBriefing = true,
                silentDiscoveryRecorded = recorded,
            )
        }

        // 0B. URGENT：受静默（非 userRequested）、静音（非 userRequested）与当日 10 次上限约束；超限降级按 NORMAL 评估
        if (!isScheduledBriefing && urgency == ProactiveUrgency.URGENT) {
            if (quietHours.isInQuietHours(nowEpochMs) && !userRequested) {
                var recorded = false
                if (noteworthy && summary.isNotBlank()) {
                    bufferForMorning(summary)
                    recorded = recordSilentNote("quiet_hours")
                    dirty = true
                }
                if (dirty) persistToDisk()
                return RestraintVerdict.SuppressedQuietHours(
                    reason = "当前处于静默时段 (${quietHours.start}–${quietHours.end})，已暂存至次日晨间简报",
                    bufferedForMorningBriefing = true,
                    silentDiscoveryRecorded = recorded,
                )
            }
            val mutedUntil = mutedUntilByTopic[topicKey] ?: 0L
            if (nowEpochMs < mutedUntil && !userRequested) {
                if (dirty) persistToDisk()
                return RestraintVerdict.DeferredByBudget(
                    reason = "话题 $topicKey 处于用户负反馈冷却期",
                    bufferedForMorningBriefing = false,
                )
            }
            if (urgentPushesToday < MAX_DAILY_URGENT_PUSHES) {
                if (!exemptFromImplicitIgnore && cleanSignalId != null) {
                    val prevPending = pendingFeedbackByTopic[topicKey]
                    if (prevPending != null && prevPending != cleanSignalId) {
                        incrementTopicIgnoreLocked(topicKey, nowEpochMs)
                    }
                    recordPendingFeedback(topicKey, cleanSignalId)
                }
                urgentPushesToday++
                persistToDisk()
                return RestraintVerdict.AllowedToPush(
                    remainingDailyBudget = (budgetConfig.dailyMaxPushes - pushesToday).coerceAtLeast(0),
                    tier = 3,
                    silentDelivery = false,
                    urgency = ProactiveUrgency.URGENT,
                )
            }
            // urgentPushesToday >= 10：降级走下方 NORMAL 规则评估
        }

        // 1. 静默时段抑制强推（默认 23:00–08:00 严禁外发强推送，同时保留静默发现便签与晨报缓冲）
        if (!insight && quietHours.isInQuietHours(nowEpochMs)) {
            val buffered = allowMorningBuffer && noteworthy && summary.isNotBlank()
            var recorded = false
            if (buffered) {
                bufferForMorning(summary)
                recorded = recordSilentNote("quiet_hours")
                dirty = true
            }
            if (dirty) persistToDisk()
            return RestraintVerdict.SuppressedQuietHours(
                reason = "当前处于静默时段 (${quietHours.start}–${quietHours.end})，已暂存至次日晨间简报",
                bufferedForMorningBriefing = buffered,
                silentDiscoveryRecorded = recorded,
            )
        }

        // 定时晨间简报（08:30 等非静默时段）直接放行，计入通知数但不降级
        if (isScheduledBriefing) {
            notificationsToday++
            persistToDisk()
            return RestraintVerdict.AllowedToPush(
                remainingDailyBudget = (budgetConfig.dailyMaxPushes - pushesToday).coerceAtLeast(0),
                tier = 1,
                silentDelivery = false,
                urgency = ProactiveUrgency.NORMAL,
            )
        }

        // 2. 检查话题是否被手动静音
        val mutedUntil = mutedUntilByTopic[topicKey] ?: 0L
        if (nowEpochMs < mutedUntil) {
            if (dirty) persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "话题 $topicKey 处于用户负反馈冷却期",
                bufferedForMorningBriefing = false,
            )
        }

        // 3. 检查 L2 noteworthy 与评分门槛（含主题级连续忽略衰减与基于时间的自动恢复）
        val (ignores, ignoreDecayed) = computeDecayedIgnoreCountLocked(topicKey, nowEpochMs, mutate = true)
        if (ignoreDecayed) dirty = true
        val effectiveMinScore = if (ignores >= budgetConfig.consecutiveIgnoresForDecay) {
            budgetConfig.decayedMinScoreAfterIgnore
        } else {
            budgetConfig.defaultMinScore
        }

        if (!noteworthy || score < effectiveMinScore) {
            if (allowMorningBuffer && noteworthy && score >= budgetConfig.defaultMinScore && summary.isNotBlank()) {
                bufferForMorning(summary)
                recordSilentNote("topic_ignore_decay")
                dirty = true
            }
            if (dirty) persistToDisk()
            return RestraintVerdict.DroppedLowScore(
                reason = "L2 评分未达主动触达阈值 (noteworthy=$noteworthy, score=$score, required=$effectiveMinScore)",
                score = score,
                requiredScore = effectiveMinScore,
            )
        }

        fun silentInsight(reason: String): RestraintVerdict.AllowedToPush {
            if (dirty) persistToDisk()
            return RestraintVerdict.AllowedToPush(
                budgetConfig.dailyMaxPushes - pushesToday, 1, true, ProactiveUrgency.DIGEST,
                silentNoteOnly = true, insightNoteReason = reason,
            )
        }
        if (insight && quietHours.isInQuietHours(nowEpochMs)) return silentInsight("quiet_hours")

        // Tier 1 (9 <= S < 14)：如果是低紧急度事项且非即时行动项，按分级规则也可配置进入 Pulse，
        // 这里对 >= effectiveMinScore 的事项继续检查冷却与日预算桶（冷却期仅抑制强推，不阻断静默便签记录）
        val lastTopicPush = lastPushByTopic[topicKey]
        if (!hasNewFact && lastTopicPush != null && nowEpochMs - lastTopicPush < budgetConfig.topicCooldownMs) {
            if (insight) return silentInsight("topic_cooldown")
            val buffered = allowMorningBuffer && summary.isNotBlank()
            val recorded = if (buffered) {
                bufferForMorning(summary)
                recordSilentNote("topic_cooldown")
            } else false
            persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "同一话题 ($topicKey) 处于冷却间隔内",
                bufferedForMorningBriefing = buffered,
                silentDiscoveryRecorded = recorded,
            )
        }

        if (budgetConfig.globalCooldownMs > 0L &&
            lastGlobalPushEpochMs != Long.MIN_VALUE &&
            nowEpochMs - lastGlobalPushEpochMs < budgetConfig.globalCooldownMs &&
            score < 20
        ) {
            if (insight) return silentInsight("global_cooldown")
            val buffered = allowMorningBuffer && summary.isNotBlank()
            val recorded = if (buffered) {
                bufferForMorning(summary)
                recordSilentNote("global_cooldown")
            } else false
            persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "全局主动触达冷却间隔未满",
                bufferedForMorningBriefing = buffered,
                silentDiscoveryRecorded = recorded,
            )
        }

        val categoryKey = categoryKeyOf(topicKey)
        if (categoryKey != null && (categoryCountsToday[categoryKey] ?: 0) >= budgetConfig.maxPerCategoryPerDay) {
            if (insight) return silentInsight("category_cap")
            val buffered = allowMorningBuffer && summary.isNotBlank()
            val recorded = if (buffered) {
                bufferForMorning(summary)
                recordSilentNote("category_cap")
            } else false
            persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "今日该类主动提醒已达上限 (${budgetConfig.maxPerCategoryPerDay} 次/天)，已转入 Pulse 简报汇总",
                bufferedForMorningBriefing = buffered,
                silentDiscoveryRecorded = recorded,
            )
        }

        if (pushesToday >= budgetConfig.dailyMaxPushes) {
            if (insight) return silentInsight("daily_budget")
            val buffered = allowMorningBuffer && summary.isNotBlank()
            val recorded = if (buffered) {
                bufferForMorning(summary)
                recordSilentNote("daily_budget")
            } else false
            persistToDisk()
            return RestraintVerdict.DeferredByBudget(
                reason = "今日主动强触达预算已用尽 (${budgetConfig.dailyMaxPushes} 次/天)，已转入 Pulse 简报汇总",
                bufferedForMorningBriefing = buffered,
                silentDiscoveryRecorded = recorded,
            )
        }

        // 3.5 同话题隐式忽略结算：即将放行新卡片时，若上一张同 topic 卡片仍未收到任何反馈则计 1 次隐式忽略
        if (!exemptFromImplicitIgnore && cleanSignalId != null) {
            val prevPending = pendingFeedbackByTopic[topicKey]
            if (prevPending != null && prevPending != cleanSignalId) {
                val nextIgnores = incrementTopicIgnoreLocked(topicKey, nowEpochMs)
                pendingFeedbackByTopic.remove(topicKey)
                val updatedMinScore = if (nextIgnores >= budgetConfig.consecutiveIgnoresForDecay) {
                    budgetConfig.decayedMinScoreAfterIgnore
                } else {
                    budgetConfig.defaultMinScore
                }
                if (score < updatedMinScore) {
                    if (allowMorningBuffer && score >= budgetConfig.defaultMinScore && summary.isNotBlank()) {
                        bufferForMorning(summary)
                        recordSilentNote("topic_ignore_decay")
                    }
                    persistToDisk()
                    return RestraintVerdict.DroppedLowScore(
                        reason = "L2 评分未达主动触达阈值 (noteworthy=$noteworthy, score=$score, required=$updatedMinScore)",
                        score = score,
                        requiredScore = updatedMinScore,
                    )
                }
            }
            recordPendingFeedback(topicKey, cleanSignalId)
        }

        // 4. 扣减打扰预算并放行
        val tier = when {
            score >= 20 -> 3
            score >= 14 -> 2
            else -> 1
        }
        val wantsActiveDelivery = tier >= 3 || preferActiveDelivery
        val silentDelivery = if (wantsActiveDelivery) {
            if (notificationsToday >= budgetConfig.dailyMaxNotifications) {
                true
            } else {
                notificationsToday++
                false
            }
        } else {
            true
        }
        pushesToday++
        if (categoryKey != null) {
            categoryCountsToday[categoryKey] = (categoryCountsToday[categoryKey] ?: 0) + 1
        }
        lastGlobalPushEpochMs = nowEpochMs
        lastPushByTopic[topicKey] = nowEpochMs
        onNormalPush(silentDelivery)
        persistToDisk()

        return RestraintVerdict.AllowedToPush(
            remainingDailyBudget = budgetConfig.dailyMaxPushes - pushesToday,
            tier = tier,
            silentDelivery = silentDelivery,
            urgency = ProactiveUrgency.NORMAL,
        )
    }

    /** An unwritten webhook must not put its own immediate retry into topic cooldown. */
    @Synchronized
    fun refundFailedWebhook(signal: ProactiveTriggerSignal.WebhookInboundSignal, silentDelivery: Boolean) {
        val topic = signal.topicKey
        if (!pendingFeedbackByTopic.remove(topic, signal.signalId)) return
        val chargedAt = lastPushByTopic.remove(topic) ?: return
        if (lastGlobalPushEpochMs == chargedAt) {
            lastGlobalPushEpochMs = lastPushByTopic.values.maxOrNull() ?: Long.MIN_VALUE
        }
        if (currentDay == Instant.ofEpochMilli(chargedAt).atZone(budgetConfig.zoneId).toLocalDate()) {
            pushesToday--
            if (!silentDelivery) notificationsToday--
        }
        persistToDisk()
    }

    private fun recordPendingFeedback(topicKey: String, signalId: String) {
        pendingFeedbackByTopic.remove(topicKey)
        pendingFeedbackByTopic[topicKey] = signalId
        while (pendingFeedbackByTopic.size > MAX_PENDING_FEEDBACK_TOPICS) {
            val iter = pendingFeedbackByTopic.entries.iterator()
            if (!iter.hasNext()) break
            iter.next()
            iter.remove()
        }
    }

    private fun bufferForMorning(summary: String) {
        if (bufferedPulseItems.size >= MAX_PULSE_ITEMS) bufferedPulseItems.removeFirst()
        bufferedPulseItems.addLast(summary.take(400))
    }

    private fun loadFromDisk() {
        val file = persistenceFile ?: return
        if (!file.isFile) return
        val state = runCatching {
            persistenceJson.decodeFromString<PersistedRestraintState>(file.readText())
        }.getOrElse {
            System.err.println("Unreadable restraint state, heartbeat disabled")
            heartbeatConfig = heartbeatSeed.copy(intervalMinutes = 0)
            return
        }
        restoreState(state)
    }

    private fun restoreState(state: PersistedRestraintState) {
        val loadedZone = runCatching { ZoneId.of(state.zoneId) }.getOrDefault(quietHours.zoneId)
        val loadedStart = runCatching { LocalTime.parse(state.quietHoursStart) }.getOrDefault(quietHours.start)
        val loadedEnd = runCatching { LocalTime.parse(state.quietHoursEnd) }.getOrDefault(quietHours.end)
        val loadedPulseTime = runCatching { parseConfigTime(state.pulseTime) }.getOrDefault(LocalTime.of(8, 30))
        quietHours = QuietHoursConfig(
            enabled = state.quietHoursEnabled,
            start = loadedStart,
            end = loadedEnd,
            zoneId = loadedZone,
        )
        budgetConfig = budgetConfig.copy(
            dailyMaxPushes = state.dailyMaxPushes.coerceIn(1, 100),
            dailyMaxNotifications = state.dailyMaxNotifications.coerceIn(0, 20),
            zoneId = loadedZone,
        )
        currentDay = state.currentDay?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        pushesToday = state.pushesToday.coerceAtLeast(0)
        notificationsToday = state.notificationsToday.coerceAtLeast(0)
        categoryCountsToday.clear()
        state.categoryCountsToday.forEach { (k, v) ->
            if (k.isNotBlank() && v > 0) categoryCountsToday[k] = v
        }
        urgentDay = state.urgentDay?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        urgentPushesToday = state.urgentPushesToday.coerceAtLeast(0)
        pulseEnabled = state.pulseEnabled
        pulseTime = loadedPulseTime
        commitmentExtractionEnabled = state.commitmentExtractionEnabled
        autoReactionsEnabled = state.autoReactionsEnabled
        pushHidePreview = state.pushHidePreview
        lastGlobalPushEpochMs = state.lastGlobalPushEpochMs
        lastPushByTopic.clear()
        lastPushByTopic.putAll(state.lastPushByTopic)
        consecutiveIgnoresByTopic.clear()
        consecutiveIgnoresByTopic.putAll(state.consecutiveIgnoresByTopic)
        lastIgnoreEpochMsByTopic.clear()
        lastIgnoreEpochMsByTopic.putAll(state.lastIgnoreEpochMsByTopic)
        mutedUntilByTopic.clear()
        mutedUntilByTopic.putAll(state.mutedUntilByTopic)
        bufferedPulseItems.clear()
        state.bufferedPulseItems.takeLast(MAX_PULSE_ITEMS).forEach(::bufferForMorning)
        silentDiscoveryNotes.clear()
        state.silentDiscoveryNotes.takeLast(MAX_SILENT_DISCOVERY_NOTES).forEach(::recordSilentDiscoveryLocked)
        bufferedExpiredWakeupIds.clear()
        bufferedExpiredWakeupIds.addAll(state.bufferedExpiredWakeupIds.takeLast(MAX_PULSE_ITEMS))
        appliedFeedbackKeys.clear()
        appliedFeedbackKeys.addAll(state.appliedFeedbackKeys.takeLast(MAX_APPLIED_FEEDBACK_KEYS))
        pendingFeedbackByTopic.clear()
        state.pendingFeedbackByTopic.entries.forEach { (topic, sig) ->
            if (topic.isNotBlank() && sig.isNotBlank()) {
                recordPendingFeedback(topic, sig)
            }
        }
        // 旧文件缺字段时仅用 config/env 种子补齐，已持久化的用户选择在重启后绝不被种子覆盖
        val loadedInterval = state.heartbeatIntervalMinutes?.let { value ->
            if (value == 0 || value in HeartbeatConfig.MIN_ACTIVE_INTERVAL_MINUTES..HeartbeatConfig.MAX_INTERVAL_MINUTES) value
            else { System.err.println("Invalid stored heartbeat interval, disabled"); 0 }
        } ?: heartbeatSeed.intervalMinutes
        val loadedMaxDigs = state.heartbeatMaxDigsPerDay?.takeIf {
            it in 0..HeartbeatConfig.MAX_DIGS_PER_DAY
        } ?: heartbeatSeed.maxDigsPerDay
        val loadedMaxTokens = state.heartbeatMaxTokensPerDay?.takeIf {
            it in 0..HeartbeatConfig.MAX_TOKENS_PER_DAY
        } ?: heartbeatSeed.maxTokensPerDay
        val loadedMaxDeliveries = state.heartbeatMaxDeliveriesPerDay?.takeIf {
            it in 0..HeartbeatConfig.MAX_DELIVERIES_PER_DAY
        } ?: heartbeatSeed.maxDeliveriesPerDay
        heartbeatConfig = HeartbeatConfig(
            intervalMinutes = loadedInterval,
            maxDigsPerDay = loadedMaxDigs,
            maxTokensPerDay = loadedMaxTokens,
            maxDeliveriesPerDay = loadedMaxDeliveries,
        )
        heartbeatDay = state.heartbeatDay?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        heartbeatDigsToday = state.heartbeatDigsToday.coerceAtLeast(0)
        heartbeatTokensToday = state.heartbeatTokensToday.coerceAtLeast(0)
        heartbeatDeliveriesToday = state.heartbeatDeliveriesToday.coerceAtLeast(0)
        heartbeatLastCheckAtMs = state.heartbeatLastCheckAtMs
        heartbeatLastOutcome = state.heartbeatLastOutcome
        heartbeatConfigVersion = state.heartbeatConfigVersion.coerceAtLeast(0L)
        consumedHeartbeatSignalIds.clear()
        consumedHeartbeatSignalIds.addAll(state.consumedHeartbeatSignalIds.takeLast(MAX_CONSUMED_HEARTBEAT_SIGNALS))
        silentHeartbeatSignalIds.clear()
        silentHeartbeatSignalIds.addAll(state.silentHeartbeatSignalIds.intersect(consumedHeartbeatSignalIds))
    }

    private fun persistToDisk(
        quiet: QuietHoursConfig = quietHours,
        budget: InterruptionBudgetConfig = budgetConfig,
        pulseEnabledValue: Boolean = pulseEnabled,
        pulseTimeValue: LocalTime = pulseTime,
        commitmentExtractionEnabledValue: Boolean = commitmentExtractionEnabled,
        autoReactionsEnabledValue: Boolean = autoReactionsEnabled,
        pushHidePreviewValue: Boolean = pushHidePreview,
        heartbeatValue: HeartbeatConfig = heartbeatConfig,
        heartbeatConfigVersionValue: Long = heartbeatConfigVersion,
    ) {
        val file = persistenceFile ?: return
        val state = stateSnapshot(
            quiet = quiet,
            budget = budget,
            pulseEnabledValue = pulseEnabledValue,
            pulseTimeValue = pulseTimeValue,
            commitmentExtractionEnabledValue = commitmentExtractionEnabledValue,
            autoReactionsEnabledValue = autoReactionsEnabledValue,
            pushHidePreviewValue = pushHidePreviewValue,
            heartbeatValue = heartbeatValue,
            heartbeatConfigVersionValue = heartbeatConfigVersionValue,
        )
        try {
            ProactiveFilePersistence.atomicWrite0600(file, persistenceJson.encodeToString(state))
        } catch (failure: Exception) {
            committedState?.let(::restoreState)
            throw failure
        }
        committedState = state
    }

    private fun stateSnapshot(
        quiet: QuietHoursConfig = quietHours,
        budget: InterruptionBudgetConfig = budgetConfig,
        pulseEnabledValue: Boolean = pulseEnabled,
        pulseTimeValue: LocalTime = pulseTime,
        commitmentExtractionEnabledValue: Boolean = commitmentExtractionEnabled,
        autoReactionsEnabledValue: Boolean = autoReactionsEnabled,
        pushHidePreviewValue: Boolean = pushHidePreview,
        heartbeatValue: HeartbeatConfig = heartbeatConfig,
        heartbeatConfigVersionValue: Long = heartbeatConfigVersion,
    ): PersistedRestraintState = PersistedRestraintState(
        quietHoursEnabled = quiet.enabled,
        quietHoursStart = quiet.start.format(TIME_FMT),
        quietHoursEnd = quiet.end.format(TIME_FMT),
        zoneId = quiet.zoneId.id,
        dailyMaxPushes = budget.dailyMaxPushes,
        dailyMaxNotifications = budget.dailyMaxNotifications,
        currentDay = currentDay?.toString(),
        pushesToday = pushesToday,
        notificationsToday = notificationsToday,
        categoryCountsToday = categoryCountsToday.toMap(),
        lastGlobalPushEpochMs = lastGlobalPushEpochMs,
        lastPushByTopic = lastPushByTopic.toMap(),
        consecutiveIgnoresByTopic = consecutiveIgnoresByTopic.toMap(),
        lastIgnoreEpochMsByTopic = lastIgnoreEpochMsByTopic.toMap(),
        mutedUntilByTopic = mutedUntilByTopic.toMap(),
        bufferedPulseItems = bufferedPulseItems.toList(),
        silentDiscoveryNotes = silentDiscoveryNotes.toList(),
        bufferedExpiredWakeupIds = bufferedExpiredWakeupIds.toList(),
        pulseEnabled = pulseEnabledValue,
        pulseTime = pulseTimeValue.format(TIME_FMT),
        commitmentExtractionEnabled = commitmentExtractionEnabledValue,
        autoReactionsEnabled = autoReactionsEnabledValue,
        appliedFeedbackKeys = appliedFeedbackKeys.toList().takeLast(MAX_APPLIED_FEEDBACK_KEYS),
        urgentDay = urgentDay?.toString(),
        urgentPushesToday = urgentPushesToday,
        pendingFeedbackByTopic = pendingFeedbackByTopic.toMap(),
        heartbeatIntervalMinutes = heartbeatValue.intervalMinutes,
        heartbeatMaxDigsPerDay = heartbeatValue.maxDigsPerDay,
        heartbeatMaxTokensPerDay = heartbeatValue.maxTokensPerDay,
        heartbeatMaxDeliveriesPerDay = heartbeatValue.maxDeliveriesPerDay,
        heartbeatDay = heartbeatDay?.toString(),
        heartbeatDigsToday = heartbeatDigsToday,
        heartbeatTokensToday = heartbeatTokensToday,
        heartbeatDeliveriesToday = heartbeatDeliveriesToday,
        heartbeatLastCheckAtMs = heartbeatLastCheckAtMs,
        heartbeatLastOutcome = heartbeatLastOutcome,
        heartbeatConfigVersion = heartbeatConfigVersionValue,
        consumedHeartbeatSignalIds = consumedHeartbeatSignalIds.toList().takeLast(MAX_CONSUMED_HEARTBEAT_SIGNALS),
        silentHeartbeatSignalIds = silentHeartbeatSignalIds.toSet(),
        pushHidePreview = pushHidePreviewValue,
    )
}

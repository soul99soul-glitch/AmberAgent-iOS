package app.amber.cloud.proactive

import app.amber.cloud.gateway.SyncTodoItem
import app.amber.cloud.gateway.TodoSyncStore
import app.amber.cloud.security.CredentialRedactor
import java.time.Instant
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.LocalTime
import java.time.ZoneId
import java.time.temporal.ChronoUnit

/**
 * 统一待办临期提醒触发源（P0-3，轨道一确定性提醒）：
 * - 扫描 [TodoSyncStore]（`todos-sync.json`）中 `status == "open"` 且未删除的待办；
 * - 优先读取结构化 `remindAtMs` / `dueAtMs`；
 * - 无结构化时间时，对 `title` / `notes` 中的明确中文或 ISO 日期/时间提示（含「前一晚 22:00…」等准备节点）做确定性提取；
 * - 仅在距今 48 小时内且非静默时段触发一次，按 `todo:due:<todoId>:<dateKey>` 去重，不调用 L2 模型。
 */
class TodoDeadlineTriggerSource(
    private val todoSyncStore: TodoSyncStore,
    private val restraintGate: ProactiveRestraintGate,
    private val zoneIdProvider: () -> ZoneId = { restraintGate.budgetConfig.zoneId },
) : TriggerSource {

    override val id: String = "todo_deadline"
    override val category: TriggerCategory = TriggerCategory.MEMORY_COMMITMENT

    override suspend fun pollAll(nowEpochMs: Long): List<ProactiveTriggerSignal> {
        if (restraintGate.quietHours.isInQuietHours(nowEpochMs)) return emptyList()
        val zoneId = zoneIdProvider()
        val today = Instant.ofEpochMilli(nowEpochMs).atZone(zoneId).toLocalDate()
        val openTodos = todoSyncStore.listSince(0L).items
            .filter { it.deletedAtMs == null && it.status.equals("open", ignoreCase = true) }
        if (openTodos.isEmpty()) return emptyList()

        val signals = mutableListOf<ProactiveTriggerSignal>()
        for (todo in openTodos) {
            val resolved = resolveDeadline(todo, today, zoneId) ?: continue
            val shouldTrigger = when {
                resolved.remindAtMs != null -> {
                    val triggerEndMs = maxOf(resolved.dueAtMs, resolved.remindAtMs) + GRACE_AFTER_DUE_MS
                    nowEpochMs >= resolved.remindAtMs && nowEpochMs <= triggerEndMs &&
                        (!resolved.inferred || resolved.dueAtMs - nowEpochMs in 0L..DEADLINE_WINDOW_MS)
                }
                else -> {
                    val deltaMs = resolved.dueAtMs - nowEpochMs
                    deltaMs in 0L..DEADLINE_WINDOW_MS
                }
            }
            if (!shouldTrigger) continue

            val dateKey = resolved.dateKey
            val sigHash = L1DeterministicFilter.sha256Hex("${todo.id}|$dateKey").take(16)
            val safeTitle = CredentialRedactor.redact(todo.title.trim()).take(80)
            val reminderText = buildReminderText(
                safeTitle = safeTitle,
                resolved = resolved,
                notes = todo.notes,
                today = today,
                zoneId = zoneId,
            )
            signals.add(
                ProactiveTriggerSignal.TodoDeadlineSignal(
                    signalId = "td_$sigHash",
                    todoId = todo.id,
                    dateKey = dateKey,
                    todoTitle = safeTitle,
                    reminderText = reminderText,
                    dueAtMs = resolved.dueAtMs,
                    remindAtMs = resolved.remindAtMs,
                    topicKey = "todo:due:${todo.id}:$dateKey",
                    timestampEpochMs = nowEpochMs,
                )
            )
        }
        return signals
    }

    internal data class ResolvedDeadline(
        val dueAtMs: Long,
        val remindAtMs: Long?,
        val dateKey: String,
        val evePrepHint: String? = null,
        val inferred: Boolean = false,
    )

    internal fun resolveDeadline(
        todo: SyncTodoItem,
        today: LocalDate,
        zoneId: ZoneId,
    ): ResolvedDeadline? {
        val structuredDue = todo.dueAtMs
        val structuredRemind = todo.remindAtMs
        val combinedText = listOfNotNull(todo.title, todo.notes).joinToString("\n")
        val eveHint = extractEvePrepHint(combinedText)
        if (structuredDue != null || structuredRemind != null) {
            val effectiveDue = structuredDue ?: structuredRemind!!
            val dueDate = Instant.ofEpochMilli(effectiveDue).atZone(zoneId).toLocalDate()
            val eveReminder = eveReminderAt(eveHint, dueDate, zoneId)
            return ResolvedDeadline(
                dueAtMs = effectiveDue,
                remindAtMs = structuredRemind ?: eveReminder,
                dateKey = dueDate.toString(),
                evePrepHint = eveHint,
                inferred = structuredRemind == null && eveReminder != null,
            )
        }

        val extractedDate = extractExplicitDate(todo.title, today)
            ?: extractExplicitDate(todo.notes.orEmpty(), today) ?: return null
        val extractedTime = extractEventTime(EVE_PREP_REGEX.replace(todo.title, ""))
            ?: extractEventTime(EVE_PREP_REGEX.replace(todo.notes.orEmpty(), ""))
            ?: LocalTime.of(9, 0)
        val dueAtMs = LocalDateTime.of(extractedDate, extractedTime)
            .atZone(zoneId)
            .toInstant()
            .toEpochMilli()
        return ResolvedDeadline(
            dueAtMs = dueAtMs,
            remindAtMs = eveReminderAt(eveHint, extractedDate, zoneId),
            dateKey = extractedDate.toString(),
            evePrepHint = eveHint,
            inferred = true,
        )
    }

    private fun eveReminderAt(hint: String?, dueDate: LocalDate, zoneId: ZoneId): Long? {
        val prepTime = hint?.let(::extractEventTime) ?: return null
        return dueDate.minusDays(1).atTime(prepTime).minusHours(1).atZone(zoneId).toInstant().toEpochMilli()
    }

    private fun buildReminderText(
        safeTitle: String,
        resolved: ResolvedDeadline,
        notes: String?,
        today: LocalDate,
        zoneId: ZoneId,
    ): String {
        val dueZoned = Instant.ofEpochMilli(resolved.dueAtMs).atZone(zoneId)
        val dueDate = dueZoned.toLocalDate()
        val daysBetween = ChronoUnit.DAYS.between(today, dueDate)
        val whenLabel = when (daysBetween) {
            0L -> "今天"
            1L -> "明天"
            2L -> "后天"
            else -> "${dueDate.monthValue}月${dueDate.dayOfMonth}日"
        }
        val cleanNotes = notes?.let { CredentialRedactor.redact(it).replace(WHITESPACE_REGEX, " ").trim() }
            ?.takeIf { it.isNotEmpty() }
        return buildString {
            append("待办「$safeTitle」将在 $whenLabel（${resolved.dateKey}）临近")
            if (!resolved.evePrepHint.isNullOrBlank()) {
                append("，留意准备：${CredentialRedactor.redact(resolved.evePrepHint).take(80)}")
            } else if (cleanNotes != null) {
                append("：${cleanNotes.take(80)}")
            }
            append("。")
        }.take(240)
    }

    companion object {
        const val DEADLINE_WINDOW_MS: Long = 48L * 3_600_000L
        const val GRACE_AFTER_DUE_MS: Long = 24L * 3_600_000L

        private val WHITESPACE_REGEX = Regex("\\s+")
        private val FULL_DATE_REGEX = Regex("""(\d{4})\s*[年/\-.]\s*(\d{1,2})\s*[月/\-.]\s*(\d{1,2})\s*[日号]?""")
        private val MONTH_DAY_REGEX = Regex("""(?<!\d)(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]""")
        private val CLOCK_COLON_REGEX = Regex("""(?<!\d)([01]?\d|2[0-3])\s*[:：]\s*([0-5]\d)(?!\d)""")
        private val CLOCK_CN_REGEX = Regex("""(?<!\d)([01]?\d|2[0-3])\s*点(?:\s*(半)|([0-5]?\d)\s*分?)?""")
        private val EVE_PREP_REGEX = Regex("""(前一[晚天][^。；;\n]{2,60})""")

        internal fun extractExplicitDate(text: String, today: LocalDate): LocalDate? {
            FULL_DATE_REGEX.find(text)?.let { m ->
                val y = m.groupValues[1].toIntOrNull()
                val mo = m.groupValues[2].toIntOrNull()
                val d = m.groupValues[3].toIntOrNull()
                if (y != null && mo != null && d != null) {
                    runCatching { LocalDate.of(y, mo, d) }.getOrNull()?.let { return it }
                }
            }
            MONTH_DAY_REGEX.find(text)?.let { m ->
                val mo = m.groupValues[1].toIntOrNull()
                val d = m.groupValues[2].toIntOrNull()
                if (mo != null && d != null) {
                    val candidate = runCatching { LocalDate.of(today.year, mo, d) }.getOrNull() ?: return null
                    // Cross-year wrap: e.g., in December mentioning "1月5日" refers to next January.
                    return if (ChronoUnit.DAYS.between(today, candidate) < -180L) {
                        runCatching { LocalDate.of(today.year + 1, mo, d) }.getOrNull() ?: candidate
                    } else {
                        candidate
                    }
                }
            }
            return null
        }

        internal fun extractEventTime(title: String): LocalTime? {
            CLOCK_COLON_REGEX.find(title)?.let { m ->
                val h = m.groupValues[1].toIntOrNull()
                val min = m.groupValues[2].toIntOrNull()
                if (h != null && min != null) {
                    return runCatching { LocalTime.of(h, min) }.getOrNull()
                }
            }
            CLOCK_CN_REGEX.find(title)?.let { m ->
                val h = m.groupValues[1].toIntOrNull()
                val min = when {
                    m.groupValues[2] == "半" -> 30
                    m.groupValues[3].isNotEmpty() -> m.groupValues[3].toIntOrNull() ?: 0
                    else -> 0
                }
                if (h != null) {
                    return runCatching { LocalTime.of(h, min) }.getOrNull()
                }
            }
            return null
        }

        internal fun extractEvePrepHint(text: String): String? =
            EVE_PREP_REGEX.find(text)?.groupValues?.getOrNull(1)?.trim()?.takeIf { it.isNotEmpty() }
    }
}

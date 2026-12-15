package app.amber.core.ai.generative

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlin.math.roundToInt

/**
 * Turn-level owner key (blueprint §1 & §4.1):
 * shared across multiple provider rounds, tool batches, interjections, and background handoff.
 */
@Serializable
data class GenUiTurnOwnerKey(
    val conversationId: String,
    val branchNodeId: String,
    val triggeringUserMessageId: String,
)

@Serializable
enum class GenUiSurfaceSourceKind(val priority: Int) {
    TOOL_DIRECT_BINDING(1),
    LIVE_WIDGET(2),
    NATIVE_UI(3),
    REQUIRED_DELIVERY(4),
}

@Serializable
data class GenUiStagedFallback(
    val sourceId: String,
    val surfaceId: String,
    val surfaceJson: String,
    val revision: Int = 1,
)

@Serializable
enum class GenUiTurnLockPhase {
    IDLE,
    RESERVED,
    SHOWN,
    SEALED,
}

@Serializable
data class GenUiTurnCheckpoint(
    val owner: GenUiTurnOwnerKey,
    val phase: GenUiTurnLockPhase,
    val winnerKind: GenUiSurfaceSourceKind? = null,
    val winnerSourceId: String? = null,
    val surfaceId: String? = null,
    val revision: Int = 0,
    val repairCount: Int = 0,
    val stagedFallback: GenUiStagedFallback? = null,
) {
    fun toJsonString(): String = GenUiNativeContract.json.encodeToString(this)

    companion object {
        fun fromJsonString(raw: String): GenUiTurnCheckpoint? = runCatching {
            GenUiNativeContract.json.decodeFromString<GenUiTurnCheckpoint>(raw)
        }.getOrNull()
    }
}

@Serializable
data class GenUiArbitrationDecision(
    val granted: Boolean,
    val held: Boolean = false,
    val alreadyHandled: Boolean = false,
    val reason: String,
    val phase: GenUiTurnLockPhase,
    val winnerKind: GenUiSurfaceSourceKind? = null,
    val surfaceId: String? = null,
)

/**
 * Single-turn surface arbiter (Q5 delayed-fallback revision):
 * - Serializes `IDLE → RESERVED → SHOWN → SEALED`.
 * - Priority: REQUIRED_DELIVERY > NATIVE_UI > LIVE_WIDGET > TOOL_DIRECT_BINDING.
 * - Static `TOOL_DIRECT_BINDING` templates are staged as a delayed fallback instead of
 *   immediately calling `markShown`, so model-authored `NATIVE_UI` / `LIVE_WIDGET` cards
 *   can win the turn without being preempted. If the turn finishes idle with no model-authored
 *   surface, `commitStagedFallbackIfIdle()` commits the staged template as fallback.
 * - Once SHOWN, only the winning source may update; late arrivals receive `alreadyHandled = true`.
 * - Invalid pre-display reservations release the lock; post-display failures degrade in place without switching surface.
 */
class GenUiTurnArbiter(
    val owner: GenUiTurnOwnerKey,
    initialCheckpoint: GenUiTurnCheckpoint? = null,
) {
    private var phase: GenUiTurnLockPhase = initialCheckpoint?.phase ?: GenUiTurnLockPhase.IDLE
    private var winnerKind: GenUiSurfaceSourceKind? = initialCheckpoint?.winnerKind
    private var winnerSourceId: String? = initialCheckpoint?.winnerSourceId
    private var surfaceId: String? = initialCheckpoint?.surfaceId
    private var revision: Int = initialCheckpoint?.revision ?: 0
    private var repairCount: Int = initialCheckpoint?.repairCount ?: 0
    private var stagedFallback: GenUiStagedFallback? = initialCheckpoint?.stagedFallback
    private var pendingBusinessToolCount: Int = 0
    private var degradedInPlace: Boolean = false

    fun checkpoint(): GenUiTurnCheckpoint = GenUiTurnCheckpoint(
        owner = owner,
        phase = phase,
        winnerKind = winnerKind,
        winnerSourceId = winnerSourceId,
        surfaceId = surfaceId,
        revision = revision,
        repairCount = repairCount,
        stagedFallback = stagedFallback,
    )

    fun beginToolBatch(businessToolCount: Int) {
        pendingBusinessToolCount = businessToolCount.coerceAtLeast(0)
    }

    fun markBusinessToolSettled() {
        if (pendingBusinessToolCount > 0) {
            pendingBusinessToolCount--
        }
    }

    fun hasPendingBusinessTools(): Boolean = pendingBusinessToolCount > 0

    fun recordRepairAttempt() {
        repairCount++
    }

    /**
     * Stages a static `TOOL_DIRECT_BINDING` surface as a delayed fallback without locking the turn
     * as `SHOWN`. Model-authored `NATIVE_UI` / `LIVE_WIDGET` calls later in the same turn can still
     * win and supersede this fallback; otherwise `commitStagedFallbackIfIdle()` publishes it on turn end.
     */
    fun stageDirectBindingFallback(
        sourceId: String,
        candidateSurfaceId: String,
        surfaceJson: String,
        revision: Int = 1,
    ): GenUiArbitrationDecision {
        if (phase == GenUiTurnLockPhase.SEALED || phase == GenUiTurnLockPhase.SHOWN) {
            return GenUiArbitrationDecision(
                granted = false,
                alreadyHandled = true,
                reason = if (phase == GenUiTurnLockPhase.SEALED) "turn_already_sealed" else "turn_already_shown_by_winner",
                phase = phase,
                winnerKind = winnerKind,
                surfaceId = surfaceId,
            )
        }
        if (phase == GenUiTurnLockPhase.RESERVED &&
            (winnerKind?.priority ?: 0) > GenUiSurfaceSourceKind.TOOL_DIRECT_BINDING.priority
        ) {
            return GenUiArbitrationDecision(
                granted = false,
                alreadyHandled = true,
                reason = "lower_priority_than_reserved",
                phase = phase,
                winnerKind = winnerKind,
                surfaceId = surfaceId,
            )
        }
        if (stagedFallback == null || stagedFallback?.sourceId == sourceId) {
            stagedFallback = GenUiStagedFallback(
                sourceId = sourceId,
                surfaceId = candidateSurfaceId,
                surfaceJson = surfaceJson,
                revision = revision,
            )
            return GenUiArbitrationDecision(
                granted = true,
                held = true,
                alreadyHandled = false,
                reason = "staged_delayed_fallback",
                phase = phase,
                winnerKind = winnerKind,
                surfaceId = candidateSurfaceId,
            )
        }
        return GenUiArbitrationDecision(
            granted = false,
            alreadyHandled = true,
            reason = "fallback_already_staged",
            phase = phase,
            winnerKind = winnerKind,
            surfaceId = stagedFallback?.surfaceId,
        )
    }

    fun hasStagedFallback(): Boolean = stagedFallback != null

    /**
     * Commits the staged `TOOL_DIRECT_BINDING` fallback at turn completion if and only if
     * no higher-priority surface (`REQUIRED_DELIVERY` / `NATIVE_UI` / `LIVE_WIDGET`) won the turn.
     */
    fun commitStagedFallbackIfIdle(): GenUiStagedFallback? {
        val pending = stagedFallback ?: return null
        stagedFallback = null
        guardIdleForFallback() ?: return null
        phase = GenUiTurnLockPhase.SEALED
        winnerKind = GenUiSurfaceSourceKind.TOOL_DIRECT_BINDING
        winnerSourceId = pending.sourceId
        surfaceId = pending.surfaceId
        revision = pending.revision
        return pending
    }

    private fun guardIdleForFallback(): Unit? =
        if (phase == GenUiTurnLockPhase.IDLE) Unit else null

    fun discardStagedFallback() {
        stagedFallback = null
    }

    /**
     * Request reservation for a surface candidate.
     * `NATIVE_UI` and `LIVE_WIDGET` outrank `TOOL_DIRECT_BINDING` and are never blocked by
     * staged direct-binding fallbacks or pending business tools.
     */
    fun reserve(
        kind: GenUiSurfaceSourceKind,
        sourceId: String,
        candidateSurfaceId: String,
    ): GenUiArbitrationDecision {
        if (phase == GenUiTurnLockPhase.SEALED) {
            return GenUiArbitrationDecision(
                granted = false,
                alreadyHandled = true,
                reason = "turn_already_sealed",
                phase = phase,
                winnerKind = winnerKind,
                surfaceId = surfaceId,
            )
        }
        if (phase == GenUiTurnLockPhase.SHOWN) {
            val isSameOwner = winnerSourceId == sourceId && winnerKind == kind && !degradedInPlace
            return GenUiArbitrationDecision(
                granted = isSameOwner,
                alreadyHandled = !isSameOwner,
                reason = if (isSameOwner) "same_winner_update" else "turn_already_shown_by_winner",
                phase = phase,
                winnerKind = winnerKind,
                surfaceId = surfaceId,
            )
        }
        if (phase == GenUiTurnLockPhase.RESERVED) {
            val currentPriority = winnerKind?.priority ?: 0
            if (winnerSourceId == sourceId && winnerKind == kind) {
                return GenUiArbitrationDecision(
                    granted = true,
                    reason = "reservation_reconfirmed",
                    phase = phase,
                    winnerKind = winnerKind,
                    surfaceId = surfaceId,
                )
            }
            if (kind.priority <= currentPriority) {
                return GenUiArbitrationDecision(
                    granted = false,
                    alreadyHandled = true,
                    reason = "lower_or_equal_priority_than_reserved",
                    phase = phase,
                    winnerKind = winnerKind,
                    surfaceId = surfaceId,
                )
            }
        }
        phase = GenUiTurnLockPhase.RESERVED
        winnerKind = kind
        winnerSourceId = sourceId
        surfaceId = candidateSurfaceId
        return GenUiArbitrationDecision(
            granted = true,
            reason = "reserved",
            phase = phase,
            winnerKind = winnerKind,
            surfaceId = surfaceId,
        )
    }

    /** Promote a reserved (or immediately available) candidate to SHOWN. */
    fun markShown(
        kind: GenUiSurfaceSourceKind,
        sourceId: String,
        shownSurfaceId: String,
        shownRevision: Int = 1,
    ): GenUiArbitrationDecision {
        val check = reserve(kind, sourceId, shownSurfaceId)
        if (!check.granted) return check
        phase = GenUiTurnLockPhase.SHOWN
        winnerKind = kind
        winnerSourceId = sourceId
        surfaceId = shownSurfaceId
        revision = shownRevision
        if (kind != GenUiSurfaceSourceKind.TOOL_DIRECT_BINDING) {
            stagedFallback = null
        }
        return GenUiArbitrationDecision(
            granted = true,
            reason = "shown",
            phase = phase,
            winnerKind = winnerKind,
            surfaceId = surfaceId,
        )
    }

    /**
     * Release a pre-display reservation (e.g. candidate failed validation before showing).
     * Once SHOWN, failure degrades in place without freeing the turn lock for a different surface.
     */
    fun releaseOrDegrade(sourceId: String): GenUiTurnLockPhase {
        if (winnerSourceId != sourceId) return phase
        when (phase) {
            GenUiTurnLockPhase.RESERVED -> {
                phase = GenUiTurnLockPhase.IDLE
                winnerKind = null
                winnerSourceId = null
                surfaceId = null
            }
            GenUiTurnLockPhase.SHOWN -> {
                degradedInPlace = true
                phase = GenUiTurnLockPhase.SEALED
            }
            else -> Unit
        }
        return phase
    }

    /** Seal the winning surface at turn completion. */
    fun seal(sourceId: String? = null): GenUiTurnLockPhase {
        if (sourceId == null || winnerSourceId == sourceId) {
            if (phase == GenUiTurnLockPhase.SHOWN || phase == GenUiTurnLockPhase.RESERVED) {
                phase = GenUiTurnLockPhase.SEALED
            }
        }
        return phase
    }

    companion object {
        const val ALREADY_HANDLED_TOOL_OUTPUT_JSON: String =
            """{"ok":true,"status":"already_handled","note":"This turn already has an active interactive surface; keep prose concise without rendering a second card."}"""
    }
}

/**
 * Deterministic direct-binding adapters for trusted local executors (blueprint §4.2).
 *
 * Strictly checks trusted executor names, `ok == true`, non-empty valid payload,
 * and returns a validated `GenUiSurfaceSnapshot` (or `null` to fall back to prose).
 * Never executes instructions embedded inside tool output text.
 */
object GenUiToolDirectBinder {
    private val SEARCH_FILTER_CUES = listOf(
        "对比", "比较", "选", "筛选", "挑", "推荐", "哪个好", "哪家", "来源", "核对",
        "compare", "choose", "pick", "filter", "select", "sources", "which one",
    )

    fun isDirectBindableTool(toolName: String, platform: String): Boolean = when (toolName) {
        "calendar_events_list" -> platform == "ios"
        "plugin__apple_schedule__list_events" -> platform == "macos"
        "todo_list" -> platform == "ios" || platform == "macos"
        "search_web" -> platform == "ios" || platform == "macos"
        "weather_read" -> platform == "ios"
        else -> false
    }

    /**
     * Build a validated Native v2 surface snapshot from a trusted local executor's structured JSON output.
     *
     * For `search_web`, [rawJsonOutput] MUST be structured search hits JSON produced BEFORE Markdown
     * formatting (`{"ok":true,"query":"...","results":[{"title":"...","url":"https://...","source":"...","snippet":"..."}]}`).
     * Never pass Markdown text to be reverse-parsed!
     */
    fun bindToolResult(
        toolName: String,
        platform: String,
        rawJsonOutput: String,
        userPrompt: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
        enabled: Boolean = true,
    ): GenUiSurfaceSnapshot? {
        if (!enabled) return null
        if (!isDirectBindableTool(toolName, platform)) return null
        val trimmed = rawJsonOutput.trim()
        if (trimmed.isEmpty()) return null
        val root = runCatching { GenUiNativeContract.json.parseToJsonElement(trimmed) as? JsonObject }.getOrNull()
            ?: return null

        val candidate = when (toolName) {
            "calendar_events_list", "plugin__apple_schedule__list_events" ->
                bindCalendarEvents(root, surfaceId, sourceMessageId, sourceToolCallId)
            "todo_list" ->
                bindTodoList(root, surfaceId, sourceMessageId, sourceToolCallId)
            "search_web" ->
                bindSearchResults(root, userPrompt, surfaceId, sourceMessageId, sourceToolCallId)
            "weather_read" ->
                bindWeather(root, surfaceId, sourceMessageId, sourceToolCallId)
            else -> null
        } ?: return null

        val validated = GenUiValidator.validateAndAutoFix(candidate, isSealed = true)
        return if (validated.valid) validated.snapshot else null
    }

    /** Swift-friendly JSON bridge returning serialized `GenUiSurfaceSnapshot` or null. */
    fun bindToolResultJson(
        toolName: String,
        platform: String,
        rawJsonOutput: String,
        userPrompt: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
        enabled: Boolean = true,
    ): String? = bindToolResult(
        toolName = toolName,
        platform = platform,
        rawJsonOutput = rawJsonOutput,
        userPrompt = userPrompt,
        surfaceId = surfaceId,
        sourceMessageId = sourceMessageId,
        sourceToolCallId = sourceToolCallId,
        enabled = enabled,
    )?.toJsonString()

    private fun bindCalendarEvents(
        root: JsonObject,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
    ): GenUiSurfaceSnapshot? {
        if ((root["ok"] as? JsonPrimitive)?.booleanOrNull != true) return null
        val rawEvents = root["events"] as? JsonArray ?: return null
        if (rawEvents.isEmpty()) return null

        val normalizedEvents = mutableListOf<JsonObject>()
        val optionItems = mutableListOf<JsonObject>()
        val fallbackParts = mutableListOf<String>()
        val seenIds = HashSet<String>()

        for ((index, el) in rawEvents.take(12).withIndex()) {
            val ev = el as? JsonObject ?: continue
            val eventId = (ev["event_id"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: "ev_${index + 1}"
            val title = (ev["title"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val startAt = (ev["start_at"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val endAt = (ev["end_at"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: startAt
            val allDay = (ev["all_day"] as? JsonPrimitive)?.booleanOrNull ?: false
            val calendar = (ev["calendar"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?: (ev["calendar_title"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?: "日历"
            val uniqueId = if (seenIds.add(eventId)) eventId else "${eventId}_$index"

            normalizedEvents.add(
                buildJsonObject {
                    put("event_id", uniqueId)
                    put("title", title.take(120))
                    put("start_at", startAt)
                    put("end_at", endAt)
                    put("all_day", allDay)
                    put("source", calendar.take(40))
                },
            )
            optionItems.add(
                buildJsonObject {
                    put("id", uniqueId)
                    put("label", title.take(60))
                    put("detail", if (allDay) "全天" else startAt)
                },
            )
            if (fallbackParts.size < 4) {
                fallbackParts.add("$title（${if (allDay) "全天" else startAt}）")
            }
        }
        if (normalizedEvents.isEmpty()) return null

        val fallback = "共查到 ${normalizedEvents.size} 条日程：${fallbackParts.joinToString("；")}。"
        return GenUiSurfaceSnapshot(
            surfaceId = surfaceId,
            sourceMessageId = sourceMessageId,
            sourceToolCallId = sourceToolCallId,
            fallback = fallback,
            initialHeight = 280,
            nodes = linkedMapOf(
                "root" to buildJsonObject {
                    put("type", "Card")
                    put("title", "日程安排")
                    put("subtitle", "共 ${normalizedEvents.size} 项（仅确认偏好，不会自动创建日历）")
                    put("children", buildJsonArray {
                        add(JsonPrimitive("schedule"))
                        add(JsonPrimitive("focus"))
                        add(JsonPrimitive("confirm"))
                    })
                },
                "schedule" to buildJsonObject {
                    put("type", "Timeline")
                    put("label", "时间轴")
                    put("bind", "/data/events")
                },
                "focus" to buildJsonObject {
                    put("type", "Checklist")
                    put("label", "勾选需要协调或追问的日程")
                    put("bind", "/data/selectedEvents")
                    put("options", JsonArray(optionItems))
                },
                "confirm" to buildJsonObject {
                    put("type", "ActionBar")
                    put("label", "按所选继续安排")
                    put("action", "ask")
                    put("fields", buildJsonArray { add(JsonPrimitive("selectedEvents")) })
                },
            ),
            data = linkedMapOf(
                "events" to JsonArray(normalizedEvents),
                "selectedEvents" to JsonArray(emptyList()),
            ),
        )
    }

    private fun bindTodoList(
        root: JsonObject,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
    ): GenUiSurfaceSnapshot? {
        if ((root["ok"] as? JsonPrimitive)?.booleanOrNull != true) return null
        val rawTodos = root["todos"] as? JsonArray ?: return null
        if (rawTodos.isEmpty()) return null

        val options = mutableListOf<JsonObject>()
        val preChecked = mutableListOf<JsonElement>()
        val fallbackTitles = mutableListOf<String>()
        val seenIds = HashSet<String>()

        for ((index, el) in rawTodos.take(15).withIndex()) {
            val item = el as? JsonObject ?: continue
            val id = (item["id"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val title = (item["title"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val completed = (item["completed"] as? JsonPrimitive)?.booleanOrNull ?: false
            val uniqueId = if (seenIds.add(id)) id else "${id}_$index"
            options.add(
                buildJsonObject {
                    put("id", uniqueId)
                    put("label", title.take(80))
                    if (completed) put("detail", "已完成")
                },
            )
            if (completed) {
                preChecked.add(JsonPrimitive(uniqueId))
            }
            if (fallbackTitles.size < 5) {
                fallbackTitles.add(title.take(40))
            }
        }
        if (options.isEmpty()) return null

        val fallback = "共 ${options.size} 项待办：${fallbackTitles.joinToString("、")}。"
        return GenUiSurfaceSnapshot(
            surfaceId = surfaceId,
            sourceMessageId = sourceMessageId,
            sourceToolCallId = sourceToolCallId,
            fallback = fallback,
            initialHeight = 240,
            nodes = linkedMapOf(
                "root" to buildJsonObject {
                    put("type", "Card")
                    put("title", "待办清单")
                    put("subtitle", "勾选仅修改本地草稿，确认后按原流程同步")
                    put("children", buildJsonArray {
                        add(JsonPrimitive("todos"))
                        add(JsonPrimitive("countMetric"))
                        add(JsonPrimitive("submit"))
                    })
                },
                "todos" to buildJsonObject {
                    put("type", "Checklist")
                    put("label", "选择要处理的事项")
                    put("bind", "/data/checkedTodos")
                    put("options", JsonArray(options))
                },
                "countMetric" to buildJsonObject {
                    put("type", "Metric")
                    put("label", "已勾选")
                    put("bind", "/computed/checkedCount")
                    put("unit", "项")
                },
                "submit" to buildJsonObject {
                    put("type", "ActionBar")
                    put("label", "确认勾选并处理")
                    put("action", "submit")
                    put("fields", buildJsonArray { add(JsonPrimitive("checkedTodos")) })
                },
            ),
            data = linkedMapOf(
                "checkedTodos" to JsonArray(preChecked),
            ),
            computed = linkedMapOf(
                "checkedCount" to buildJsonObject {
                    put("fn", "count")
                    put("args", buildJsonArray {
                        add(buildJsonObject { put("ref", "/data/checkedTodos") })
                    })
                },
            ),
        )
    }

    private fun bindSearchResults(
        root: JsonObject,
        userPrompt: String,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
    ): GenUiSurfaceSnapshot? {
        if ((root["ok"] as? JsonPrimitive)?.booleanOrNull != true) return null
        val rawResults = root["results"] as? JsonArray ?: return null
        val lowerPrompt = userPrompt.lowercase()
        val needsFiltering = SEARCH_FILTER_CUES.any { it in lowerPrompt }
        if (!needsFiltering) return null

        val options = mutableListOf<JsonObject>()
        val seenUrls = HashSet<String>()
        val fallbackTitles = mutableListOf<String>()

        for ((index, el) in rawResults.take(8).withIndex()) {
            val item = el as? JsonObject ?: continue
            val title = (item["title"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val url = (item["url"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.startsWith("https://") || it.startsWith("http://") } ?: continue
            if (!seenUrls.add(url)) continue
            val source = (item["source"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: extractHost(url)
            options.add(
                buildJsonObject {
                    put("id", "src_${index + 1}")
                    put("label", title.take(72))
                    put("detail", source.take(48))
                    put("url", url)
                },
            )
            if (fallbackTitles.size < 4) {
                fallbackTitles.add("$title（$source）")
            }
        }
        if (options.size < 2) return null

        val query = (root["query"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
        val fallback = if (query.isNotEmpty()) {
            "「$query」找到 ${options.size} 个来源：${fallbackTitles.joinToString("；")}。"
        } else {
            "找到 ${options.size} 个参考来源：${fallbackTitles.joinToString("；")}。"
        }
        return GenUiSurfaceSnapshot(
            surfaceId = surfaceId,
            sourceMessageId = sourceMessageId,
            sourceToolCallId = sourceToolCallId,
            fallback = fallback,
            initialHeight = 260,
            nodes = linkedMapOf(
                "root" to buildJsonObject {
                    put("type", "Card")
                    put("title", "筛选参考来源")
                    put("subtitle", if (query.isNotEmpty()) "关键词：$query" else "选择要深入对比的来源")
                    put("children", buildJsonArray {
                        add(JsonPrimitive("sources"))
                        add(JsonPrimitive("confirm"))
                    })
                },
                "sources" to buildJsonObject {
                    put("type", "Checklist")
                    put("label", "可选来源（点击链接交由宿主打开）")
                    put("bind", "/data/selectedSources")
                    put("options", JsonArray(options))
                },
                "confirm" to buildJsonObject {
                    put("type", "ActionBar")
                    put("label", "仅基于所选来源深入对比")
                    put("action", "ask")
                    put("fields", buildJsonArray { add(JsonPrimitive("selectedSources")) })
                },
            ),
            data = linkedMapOf(
                "selectedSources" to JsonArray(emptyList()),
            ),
        )
    }

    private fun bindWeather(
        root: JsonObject,
        surfaceId: String,
        sourceMessageId: String,
        sourceToolCallId: String,
    ): GenUiSurfaceSnapshot? {
        if ((root["ok"] as? JsonPrimitive)?.booleanOrNull != true) return null
        val location = (root["location"] as? JsonPrimitive)?.contentOrNull?.trim()
            ?.takeIf { it.isNotEmpty() } ?: return null
        val observedAt = (root["observed_at"] as? JsonPrimitive)?.contentOrNull?.trim()
            ?.takeIf { it.isNotEmpty() } ?: return null
        val forecast = root["forecast"] as? JsonArray ?: return null
        if (forecast.size < 2) return null
        val attributionObj = root["attribution"] as? JsonObject ?: return null
        val serviceName = (attributionObj["service"] as? JsonPrimitive)?.contentOrNull?.trim()
            ?.takeIf { it.isNotEmpty() } ?: return null
        val legalText = (attributionObj["legal_text"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()

        val rainPoints = mutableListOf<JsonObject>()
        val dayOptions = mutableListOf<JsonObject>()
        val compareRows = mutableListOf<JsonObject>()
        var firstDayId: String? = null

        for ((index, el) in forecast.take(7).withIndex()) {
            val day = el as? JsonObject ?: continue
            val rawDate = (day["date"] as? JsonPrimitive)?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val shortDate = rawDate.take(10)
            val condition = (day["condition"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
            val high = (day["high_celsius"] as? JsonPrimitive)?.doubleOrNull ?: continue
            val low = (day["low_celsius"] as? JsonPrimitive)?.doubleOrNull ?: continue
            val rain = (day["precipitation_chance_percent"] as? JsonPrimitive)?.doubleOrNull ?: 0.0
            if (!high.isFinite() || !low.isFinite() || !rain.isFinite()) continue
            val dayId = "day_${index + 1}"
            if (firstDayId == null) firstDayId = dayId

            rainPoints.add(
                buildJsonObject {
                    put("x", shortDate.takeLast(5))
                    put("y", rain.roundToInt())
                },
            )
            dayOptions.add(
                buildJsonObject {
                    put("id", dayId)
                    put("label", shortDate.takeLast(5))
                    put("detail", "$condition ${low.roundToInt()}°~${high.roundToInt()}° · 降水 ${rain.roundToInt()}%")
                },
            )
            compareRows.add(
                buildJsonObject {
                    put("日期", shortDate)
                    put("天气", condition.ifEmpty { "—" })
                    put("气温", "${low.roundToInt()}° / ${high.roundToInt()}°C")
                    put("降水概率", "${rain.roundToInt()}%")
                },
            )
        }
        if (rainPoints.size < 2 || firstDayId == null) return null

        val currentTemp = (root["temperature_celsius"] as? JsonPrimitive)?.doubleOrNull?.takeIf { it.isFinite() }
        val currentCondition = (root["condition"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
        val attributionLine = buildString {
            append("数据来源：").append(serviceName)
            if (legalText.isNotEmpty()) append(" · ").append(legalText)
            append("（观测时间 ").append(observedAt.take(16)).append("）")
        }
        val fallback = "$location 天气（$currentCondition ${currentTemp?.roundToInt()?.let { "${it}°C" } ?: ""}），未来 ${rainPoints.size} 天预报。$attributionLine"

        val dataMap = linkedMapOf<String, JsonElement>(
            "currentTemp" to JsonPrimitive(currentTemp?.roundToInt() ?: 0),
            "rainChart" to JsonArray(rainPoints),
            "forecastTable" to buildJsonObject {
                put("columns", buildJsonArray {
                    add(JsonPrimitive("日期"))
                    add(JsonPrimitive("天气"))
                    add(JsonPrimitive("气温"))
                    add(JsonPrimitive("降水概率"))
                })
                put("rows", JsonArray(compareRows))
            },
            "selectedDay" to JsonPrimitive(firstDayId),
        )

        return GenUiSurfaceSnapshot(
            surfaceId = surfaceId,
            sourceMessageId = sourceMessageId,
            sourceToolCallId = sourceToolCallId,
            fallback = fallback,
            initialHeight = 320,
            nodes = linkedMapOf(
                "root" to buildJsonObject {
                    put("type", "Card")
                    put("title", "$location 多日天气与降雨对比")
                    put("subtitle", currentCondition.ifEmpty { "实时观测" })
                    put("children", buildJsonArray {
                        add(JsonPrimitive("tempMetric"))
                        add(JsonPrimitive("rainBar"))
                        add(JsonPrimitive("dayPicker"))
                        add(JsonPrimitive("table"))
                        add(JsonPrimitive("attribution"))
                        add(JsonPrimitive("askDay"))
                    })
                },
                "tempMetric" to buildJsonObject {
                    put("type", "Metric")
                    put("label", "当前气温")
                    put("bind", "/data/currentTemp")
                    put("unit", "°C")
                },
                "rainBar" to buildJsonObject {
                    put("type", "ChartBasic")
                    put("label", "未来降水概率（%）")
                    put("kind", "bar")
                    put("bind", "/data/rainChart")
                },
                "dayPicker" to buildJsonObject {
                    put("type", "Picker")
                    put("label", "选择关注日期")
                    put("bind", "/data/selectedDay")
                    put("options", JsonArray(dayOptions))
                },
                "table" to buildJsonObject {
                    put("type", "CompareTable")
                    put("label", "逐日对比")
                    put("bind", "/data/forecastTable")
                },
                "attribution" to buildJsonObject {
                    put("type", "Text")
                    put("style", "muted")
                    put("text", attributionLine)
                },
                "askDay" to buildJsonObject {
                    put("type", "ActionBar")
                    put("label", "按所选日期给出出行建议")
                    put("action", "ask")
                    put("fields", buildJsonArray { add(JsonPrimitive("selectedDay")) })
                },
            ),
            data = dataMap,
        )
    }

    private fun extractHost(url: String): String {
        val withoutScheme = url.substringAfter("://")
        return withoutScheme.substringBefore('/').substringBefore('?').ifEmpty { url }
    }
}

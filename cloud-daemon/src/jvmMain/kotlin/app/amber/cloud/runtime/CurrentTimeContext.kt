package app.amber.cloud.runtime

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.config.CloudDaemonConfig
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.TextStyle
import java.util.Locale
import kotlin.math.max

private val CURRENT_TIME_FORMATTER: DateTimeFormatter =
    DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm xxx", Locale.US)

private const val CURRENT_TIME_OPEN_TAG = "<current-time>"

/**
 * Renders the current wall-clock time at minute precision (avoiding second-level churn)
 * with explicit offset, IANA timezone ID, and weekday.
 */
fun formatCurrentTimeTag(
    nowEpochMs: Long = System.currentTimeMillis(),
    zoneId: ZoneId = CloudDaemonConfig.DEFAULT_ZONE_ID,
): String {
    val zoned = Instant.ofEpochMilli(nowEpochMs).atZone(zoneId)
    val dayOfWeek = zoned.dayOfWeek.getDisplayName(TextStyle.FULL, Locale.ENGLISH)
    val formatted = CURRENT_TIME_FORMATTER.format(zoned)
    return "$CURRENT_TIME_OPEN_TAG$formatted (${zoneId.id}, $dayOfWeek)</current-time>"
}

internal fun estimateCurrentTimeTokens(tag: String): Int =
    max(4, (tag.length + 2 + 3) / 4)

internal fun hasCurrentTimeTag(messages: List<UIMessage>): Boolean =
    messages.any { msg ->
        msg.role == MessageRole.USER && msg.parts.any { part ->
            part is UIMessagePart.Text && part.text.contains(CURRENT_TIME_OPEN_TAG)
        }
    }

/**
 * Ephemerally appends `<current-time>...</current-time>` to the last [MessageRole.USER] message
 * in [messages] without touching any [MessageRole.SYSTEM] prefix or mutating stored history.
 */
fun appendCurrentTimeToLastUserMessage(
    messages: List<UIMessage>,
    nowEpochMs: Long = System.currentTimeMillis(),
    zoneId: ZoneId = CloudDaemonConfig.DEFAULT_ZONE_ID,
): List<UIMessage> {
    val lastUserIdx = messages.indexOfLast { it.role == MessageRole.USER }
    if (lastUserIdx < 0) return messages
    val target = messages[lastUserIdx]
    if (target.parts.any { it is UIMessagePart.Text && it.text.contains(CURRENT_TIME_OPEN_TAG) }) {
        return messages
    }
    val tag = formatCurrentTimeTag(nowEpochMs = nowEpochMs, zoneId = zoneId)
    return messages.toMutableList().apply {
        this[lastUserIdx] = target.copy(
            parts = target.parts + UIMessagePart.Text("\n\n$tag"),
        )
    }
}

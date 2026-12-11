package app.amber.cloud.runtime

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.config.CloudDaemonConfig
import app.amber.core.settings.PromptRendererVersion
import app.amber.core.settings.SoulPromptV2Catalog
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.TextStyle
import java.util.Locale
import kotlin.math.max

private val CURRENT_TIME_FORMATTER: DateTimeFormatter =
    DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm xxx", Locale.US)

private const val CURRENT_TIME_OPEN_TAG = "<current-time>"
internal val cloudDynamicEnvelopeMetadata = JsonObject(
    mapOf(SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_KEY to JsonPrimitive(SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_VALUE)),
)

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
    messages.lastOrNull { it.role == MessageRole.USER }?.parts?.any(::isCurrentTimePart) == true

private fun isCurrentTimePart(part: UIMessagePart): Boolean = part is UIMessagePart.Text &&
    part.metadata == cloudDynamicEnvelopeMetadata && part.text.contains(CURRENT_TIME_OPEN_TAG)

/**
 * Ephemerally attaches `<current-time>...</current-time>` to the last [MessageRole.USER] message
 * in [messages] without touching any [MessageRole.SYSTEM] prefix or mutating stored history.
 *
 * In V2, prepends as a leading text part BEFORE the user's original text/attachments.
 */
fun appendCurrentTimeToLastUserMessage(
    messages: List<UIMessage>,
    nowEpochMs: Long = System.currentTimeMillis(),
    zoneId: ZoneId = CloudDaemonConfig.DEFAULT_ZONE_ID,
    rendererVersion: PromptRendererVersion = SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION,
): List<UIMessage> {
    val lastUserIdx = messages.indexOfLast { it.role == MessageRole.USER }
    if (lastUserIdx < 0) return messages
    val target = messages[lastUserIdx]
    if (target.parts.any(::isCurrentTimePart)) {
        return messages
    }
    val tag = formatCurrentTimeTag(nowEpochMs = nowEpochMs, zoneId = zoneId)
    return messages.toMutableList().apply {
        this[lastUserIdx] = if (rendererVersion == PromptRendererVersion.V2) {
            val part = UIMessagePart.Text(
                text = "$tag\n\n",
                metadata = cloudDynamicEnvelopeMetadata,
            )
            target.copy(parts = listOf(part) + target.parts)
        } else {
            target.copy(parts = target.parts + UIMessagePart.Text("\n\n$tag", metadata = cloudDynamicEnvelopeMetadata))
        }
    }
}

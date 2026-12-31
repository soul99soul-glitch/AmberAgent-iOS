package app.amber.cloud.orchestration

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull

const val VOICE_MESSAGE_VERSION = "voice-msg-v1"
internal const val VOICE_GUIDANCE = "想叫一声、哄人、问候、提醒或被要求发语音时，可用 voiceMessage 写一段自然口语，留出停顿，不念 Markdown、链接或代码。限 60 秒（约 240 个汉字或 140 个英文词），平时省略。"
internal const val PROACTIVE_VOICE_GUIDANCE = "觉得轻声说一句更自然亲切时，鼓励偶尔加 voiceMessage（自然口语字符串，限 60 秒，不含 Markdown、链接或代码）。pureVoice=true 只展示语音，false 搭配简短文字。始终写好独立可读的文字以便静默时使用，平时省略语音字段。"

internal fun proactiveVoiceFrom(transcript: JsonElement?, pure: JsonElement?): DialogueVoiceMessage? =
    DialogueVoiceMessage.from(
        (transcript as? JsonPrimitive)?.takeIf { it.isString }?.content,
        pureVoice = (pure as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull == true,
    )

private val structuredContent = Regex("""`|\]\(|(?m)^\s*\|.*\||\{\s*"[^"]+"\s*:|https?://\S*\?""", RegexOption.IGNORE_CASE)
private val webLink = Regex("""[a-z]{2,16}://(?:www\.)?|www\.""", RegexOption.IGNORE_CASE)
private val spokenMarkup = Regex("""(?m)^\s*(?:[-+*>]|\d+\.)\s|\*[^*]+\*|_[^_]+_|~~.+~~|(?:[\w-]+\.)+[a-zA-Z]{2,}""")

// Validate what will actually be spoken. Preserve a rich caption alongside its independent script.
internal fun DialogueVoiceMessage?.forProactiveDelivery(text: String, allowed: Boolean): DialogueVoiceMessage? {
    if (!allowed || this == null) return null
    if (webLink.containsMatchIn(transcript) || spokenMarkup.containsMatchIn(transcript) || structuredContent.containsMatchIn(transcript)) return null
    val richCaption = structuredContent.containsMatchIn(text) || webLink.findAll(text).take(2).count() > 1
    return DialogueVoiceMessage.from(transcript, pureVoice && !richCaption)
}

@Serializable
data class DialogueVoiceMessage(
    val transcript: String,
    val estimatedDurationSeconds: Int,
    val pureVoice: Boolean,
    val version: String = VOICE_MESSAGE_VERSION,
    val maxDurationSeconds: Int = 60,
    val audioAttachmentId: String? = null,
) {
    fun historyText(text: String): String {
        val spoken = "[语音消息 ~${estimatedDurationSeconds}s] $transcript"
        return if (pureVoice || text == transcript) spoken else "$text\n$spoken"
    }

    companion object {
        private val words = Regex("""\p{IsLatin}+(?:['’]\p{IsLatin}+)*|[\p{L}\p{N}]""")
        private val markup = Regex("""https?://|`|\*\*|\]\(|(?m)^\s*#{1,6}\s""", RegexOption.IGNORE_CASE)

        fun from(raw: String?, pureVoice: Boolean, forbiddenTools: Set<String> = emptySet()): DialogueVoiceMessage? {
            val text = raw?.trim()?.takeIf { it.isNotEmpty() && it.length <= 2000 } ?: return null
            if (markup.containsMatchIn(text) || text.any { it.isISOControl() && it != '\n' }) return null
            if (OutwardTextSanitizer.sanitize(text, forbiddenTools) != text) return null
            // Shared budget: one CJK character costs 7 units, one English word 12.
            // Count long unbroken Latin strings as multiple words.
            val units = words.findAll(text).sumOf {
                if (Character.UnicodeScript.of(it.value.codePointAt(0)) == Character.UnicodeScript.LATIN) 12 * ((it.value.length + 15) / 16)
                else 7
            }
            if (units !in 1..1680) return null
            return DialogueVoiceMessage(text, (units + 27) / 28, pureVoice)
        }
    }
}

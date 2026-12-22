package app.amber.cloud.orchestration

import kotlinx.serialization.Serializable

const val VOICE_MESSAGE_VERSION = "voice-msg-v1"
internal const val VOICE_GUIDANCE = "想叫一声、哄人、问候、提醒或被要求发语音时，可用 voiceMessage 写一段自然口语，留出停顿，不念 Markdown、链接或代码。限 60 秒（约 240 个汉字或 140 个英文词），平时省略。"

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

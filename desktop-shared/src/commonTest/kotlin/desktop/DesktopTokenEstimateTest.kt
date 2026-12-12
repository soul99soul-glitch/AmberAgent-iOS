package desktop

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import kotlin.test.Test
import kotlin.test.assertEquals

class DesktopTokenEstimateTest {
    @Test
    fun cjkAndSupplementaryScalarsUseTheIosWeightedCharacterRule() {
        assertEquals(4, estimateDesktopMessageTokens(UIMessage.user("abcdefgh")))
        assertEquals(9, estimateDesktopMessageTokens(UIMessage.user("中文甲乙丙丁戊己")))
        assertEquals(9, estimateDesktopMessageTokens(UIMessage.user("\uD840\uDC00".repeat(8))))
        assertEquals(4, estimateDesktopMessageTokens(UIMessage.user("😀".repeat(8))))
        assertEquals(4, estimateDesktopMessageTokens(UIMessage.user("")))
    }

    @Test
    fun mediaUsesApproximateRequestBudgetsWithoutCountingDataUrlText() {
        assertEquals(1_601, estimateDesktopMessageTokens(UIMessage(role = MessageRole.USER,
            parts = listOf(UIMessagePart.Image(canonicalInlineImageFixture())))))
        assertEquals(1_126, estimateDesktopMessageTokens(UIMessage(role = MessageRole.USER,
            parts = listOf(UIMessagePart.Audio("file:///audio.m4a")))))
        assertEquals(2_401, estimateDesktopMessageTokens(UIMessage(role = MessageRole.USER,
            parts = listOf(UIMessagePart.Video("file:///video.mp4")))))
        assertEquals(22, estimateDesktopMessageTokens(UIMessage(role = MessageRole.USER,
            parts = listOf(UIMessagePart.Document("file:///doc.txt", "doc.txt")))))
    }

    @Test
    fun audioAndVideoUseDurationAndFileSizeFormulas() {
        val videoByDuration = UIMessage(role = MessageRole.USER, parts = listOf(
            UIMessagePart.Video(
                url = "file:///clip.mp4",
                mime = "video/mp4",
                metadata = app.amber.ai.ui.mediaAttachmentMetadata(durationSeconds = 18.2),
            ),
        ))
        // ceil(18.2) * 260 = 19 * 260 = 4940 tokens; + role.name.length(4)/4 = 4941
        assertEquals(4_941, estimateDesktopMessageTokens(videoByDuration))

        val audioByDuration = UIMessage(role = MessageRole.USER, parts = listOf(
            UIMessagePart.Audio(
                url = "file:///voice.m4a",
                fileName = "voice.m4a",
                mime = "audio/mp4",
                metadata = app.amber.ai.ui.mediaAttachmentMetadata(durationSeconds = 60.0),
            ),
        ))
        // ceil(60) * 32 = 1920 tokens; + 1 = 1921
        assertEquals(1_921, estimateDesktopMessageTokens(audioByDuration))

        val videoByBytes = UIMessage(role = MessageRole.USER, parts = listOf(
            UIMessagePart.Video(
                url = "file:///big.mp4",
                mime = "video/mp4",
                metadata = app.amber.ai.ui.mediaAttachmentMetadata(fileSizeBytes = 10L * 1024 * 1024),
            ),
        ))
        // 10_485_760 / 2048 = 5120 tokens; + 1 = 5121
        assertEquals(5_121, estimateDesktopMessageTokens(videoByBytes))
    }

    @Test
    fun toolInputsAndNestedOutputsContributeAlongsideReasoning() {
        val message = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(
            UIMessagePart.Reasoning("思考"),
            UIMessagePart.Tool("outer", "lookup", "ABCD", output = listOf(
                UIMessagePart.Tool("inner", "lookup", "中", output = listOf(
                    UIMessagePart.Audio("file:///audio.m4a"), UIMessagePart.Text("东西"),
                )),
            )),
        ))
        assertEquals((9 + 8 + 4 + 4 + 4_500 + 8) / 4, estimateDesktopMessageTokens(message))
        assertEquals(message, DesktopMessage.from(message).toMessage())
        assertEquals(estimateDesktopMessageTokens(message), DesktopMessage.from(message).estimatedTokens)
    }
}

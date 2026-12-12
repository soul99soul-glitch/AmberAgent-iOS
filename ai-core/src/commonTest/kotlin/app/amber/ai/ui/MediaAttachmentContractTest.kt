package app.amber.ai.ui

import app.amber.ai.util.json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class MediaAttachmentContractTest {
    @Test
    fun videoAndAudioDeserializeLegacyJsonWithoutMimeWithDefaults() {
        val legacyVideo = json.decodeFromString<UIMessagePart>(
            """{"type":"video","url":"file:///clip.mp4"}""",
        ) as UIMessagePart.Video
        assertEquals("video/mp4", legacyVideo.mime)
        assertEquals("file:///clip.mp4", legacyVideo.url)

        val legacyAudio = json.decodeFromString<UIMessagePart>(
            """{"type":"audio","url":"file:///voice.mp3","fileName":"voice.mp3"}""",
        ) as UIMessagePart.Audio
        assertEquals("audio/mpeg", legacyAudio.mime)
        assertEquals("voice.mp3", legacyAudio.fileName)
    }

    @Test
    fun videoAndAudioRoundTripExplicitMimeAndMetadata() {
        val meta = mediaAttachmentMetadata(
            fileName = "demo.mov",
            fileSizeBytes = 3_145_728L,
            durationSeconds = 12.4,
            thumbnailPath = "file:///thumb.jpg",
        )
        val video = UIMessagePart.Video(url = "file:///demo.mov", mime = "video/quicktime", metadata = meta)
        val encoded = json.encodeToString(UIMessagePart.serializer(), video)
        val decoded = json.decodeFromString<UIMessagePart>(encoded) as UIMessagePart.Video
        assertEquals("video/quicktime", decoded.mime)
        assertEquals("demo.mov", decoded.displayFileName())
        assertEquals(3_145_728L, decoded.metadata.mediaFileSizeBytes())
        assertEquals(12.4, decoded.metadata.mediaDurationSeconds())
        assertEquals("file:///thumb.jpg", decoded.metadata.mediaThumbnailPath())
    }

    @Test
    fun tokenEstimationRespectsDurationFileSizeAndClampsNeverBase64Length() {
        val shortVideo = UIMessagePart.Video(
            url = "data:video/mp4;base64," + "A".repeat(200_000),
            metadata = mediaAttachmentMetadata(durationSeconds = 2.0),
        )
        assertEquals(1_200, shortVideo.estimateTokens())

        val longVideo = UIMessagePart.Video(
            url = "file:///long.mp4",
            metadata = mediaAttachmentMetadata(durationSeconds = 300.0),
        )
        assertEquals(32_000, longVideo.estimateTokens())

        val shortAudio = UIMessagePart.Audio(
            url = "file:///short.mp3",
            metadata = mediaAttachmentMetadata(durationSeconds = 3.0),
        )
        assertEquals(400, shortAudio.estimateTokens())

        val fallbackAudio = UIMessagePart.Audio(url = "file:///unknown.mp3")
        assertEquals(1_125, fallbackAudio.estimateTokens())

        val fallbackVideo = UIMessagePart.Video(url = "file:///unknown.mp4")
        assertEquals(2_400, fallbackVideo.estimateTokens())
        assertTrue(shortVideo.historicalPlaceholderText(earlier = true).contains("0:02"))
    }
}

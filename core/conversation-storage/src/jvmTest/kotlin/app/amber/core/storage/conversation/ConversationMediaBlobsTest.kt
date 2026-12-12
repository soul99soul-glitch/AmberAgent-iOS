package app.amber.core.storage.conversation

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.toMessageNode
import kotlin.io.encoding.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.uuid.Uuid

class ConversationMediaBlobsTest {
    @Test
    fun videoAndAudioDataUrlsExternalizeResolveAndTolerateMissingBlobsWhileFileUrlsStayUntouched() {
        val root = kotlin.io.path.createTempDirectory(prefix = "media-blobs").toFile()
        val dir = ConversationFile(root.absolutePath)
        try {
            val codec = ConversationBlobCodec(dir)
            val videoBytes = ByteArray(18 * 1024) { (it % 251).toByte() }
            val audioBytes = ByteArray(17 * 1024) { ((it * 7) % 241).toByte() }
            val videoDataUrl = "data:video/mp4;base64,${Base64.encode(videoBytes)}"
            val audioDataUrl = "data:audio/mpeg;base64,${Base64.encode(audioBytes)}"
            val localFileUrl = "file:///sandbox/ChatMedia/local.mp4"

            val conversation = Conversation(
                id = Uuid.random(),
                assistantId = DEFAULT_ASSISTANT_ID,
                title = "Media Blobs",
                messageNodes = listOf(
                    UIMessage(
                        role = MessageRole.USER,
                        parts = listOf(
                            UIMessagePart.Video(url = videoDataUrl, mime = "video/mp4"),
                            UIMessagePart.Audio(url = audioDataUrl, fileName = "clip.mp3", mime = "audio/mpeg"),
                            UIMessagePart.Video(url = localFileUrl, mime = "video/mp4"),
                        ),
                    ).toMessageNode(),
                ),
            )

            val prepared = codec.externalize(conversation, previousMemo = null)
            val diskParts = prepared.forDisk.messageNodes.single().currentMessage.parts
            val diskVideo = diskParts[0] as UIMessagePart.Video
            val diskAudio = diskParts[1] as UIMessagePart.Audio
            val diskLocal = diskParts[2] as UIMessagePart.Video

            assertTrue(diskVideo.url.startsWith(BLOB_URL_SCHEME) && diskVideo.url.endsWith(".mp4"))
            assertTrue(diskAudio.url.startsWith(BLOB_URL_SCHEME) && diskAudio.url.endsWith(".mp3"))
            assertEquals(localFileUrl, diskLocal.url)
            assertEquals(2, prepared.referenced.size)

            val resolved = codec.resolve(prepared.forDisk)
            assertFalse(resolved.hadFailures)
            val resolvedParts = resolved.conversation.messageNodes.single().currentMessage.parts
            assertEquals(videoDataUrl, (resolvedParts[0] as UIMessagePart.Video).url)
            assertEquals(audioDataUrl, (resolvedParts[1] as UIMessagePart.Audio).url)
            assertEquals(localFileUrl, (resolvedParts[2] as UIMessagePart.Video).url)

            // Delete video blob and verify graceful placeholder + ref preservation on re-save
            val blobName = diskVideo.url.removePrefix(BLOB_URL_SCHEME)
            codec.blobDirectory(conversation.id).child(blobName).delete()
            val missingResolved = codec.resolve(prepared.forDisk)
            assertTrue(missingResolved.hadFailures)
            val missingVideo = missingResolved.conversation.messageNodes.single().currentMessage.parts[0] as UIMessagePart.Video
            assertTrue(missingVideo.isMissingBlobPlaceholder())
            assertEquals(MISSING_VIDEO_BLOB_PLACEHOLDER_URL, missingVideo.url)

            val rePrepared = codec.externalize(missingResolved.conversation, previousMemo = null)
            assertTrue(rePrepared.containsPlaceholder)
            assertEquals(diskVideo.url, (rePrepared.forDisk.messageNodes.single().currentMessage.parts[0] as UIMessagePart.Video).url)
        } finally {
            root.deleteRecursively()
        }
    }
}

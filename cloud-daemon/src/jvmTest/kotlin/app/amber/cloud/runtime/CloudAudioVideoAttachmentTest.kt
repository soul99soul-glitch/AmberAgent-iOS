package app.amber.cloud.runtime

import app.amber.ai.core.MessageRole
import app.amber.ai.provider.Modality
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.ui.mediaAttachmentMetadata
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.gateway.RelayCreateOutcome
import app.amber.cloud.gateway.RelayItemCreateRequest
import app.amber.cloud.gateway.RelayStore
import app.amber.cloud.orchestration.DialogueAttachmentMeta
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.tasks.TaskProcessRunner
import app.amber.cloud.tasks.TaskWorkspace
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CloudAudioVideoAttachmentTest {
    private fun device() = PairedDevice(
        id = "dev-1",
        name = "iPhone",
        platform = "ios",
        tokenHash = "hash",
        pairedAt = 1.0,
        lastSeenAt = 1.0,
    )

    @Test
    fun relayStoreAcceptsAudioAndVideoKinds() {
        val store = RelayStore()
        val payload = Base64.getEncoder().encodeToString("fake-audio".toByteArray())
        val audioOutcome = store.create(
            device(),
            RelayItemCreateRequest(
                kind = "audio",
                mimeType = "audio/mpeg",
                filename = "voice.mp3",
                dataBase64 = payload,
            ),
        )
        assertTrue(audioOutcome is RelayCreateOutcome.Created)
        assertEquals("audio", audioOutcome.metadata.kind)
    }

    @Test
    fun dialogueAttachmentContentMapsVideoAndAudioAndRespectsUnsupportedModel() = runBlocking {
        val tmpDir = Files.createTempDirectory("cloud-av-test").toFile()
        try {
            val relay = RelayStore()
            val processes = TaskProcessRunner(java.io.File(tmpDir, "toolchain").also { it.mkdirs() })
            val workspace = TaskWorkspace(java.io.File(tmpDir, "tasks"), processes)
            val videoB64 = Base64.getEncoder().encodeToString("fake-video".toByteArray())
            val audioB64 = Base64.getEncoder().encodeToString("fake-audio".toByteArray())
            val videoMeta = (relay.create(
                device(),
                RelayItemCreateRequest(kind = "video", mimeType = "video/mp4", filename = "clip.mp4", dataBase64 = videoB64),
            ) as RelayCreateOutcome.Created).metadata
            val audioMeta = (relay.create(
                device(),
                RelayItemCreateRequest(kind = "audio", mimeType = "audio/mpeg", filename = "voice.mp3", dataBase64 = audioB64),
            ) as RelayCreateOutcome.Created).metadata

            val input = DialogueInput(
                id = "in-1",
                deviceId = "dev-1",
                requestId = "req-1",
                kind = "message",
                text = "看看和听听",
                topicId = "topic-1",
                attachments = listOf(
                    DialogueAttachmentMeta(relayId = videoMeta.id, mimeType = "video/mp4", filename = "clip.mp4", byteSize = videoMeta.byteSize),
                    DialogueAttachmentMeta(relayId = audioMeta.id, mimeType = "audio/mpeg", filename = "voice.mp3", byteSize = audioMeta.byteSize),
                ),
            )

            val supported = DialogueAttachmentContent(relay, workspace) { setOf(Modality.IMAGE, Modality.VIDEO, Modality.AUDIO) }
            val routerParts = supported.forRouter(input)
            assertTrue(routerParts.any { it is UIMessagePart.Video && it.mime == "video/mp4" })
            assertTrue(routerParts.any { it is UIMessagePart.Audio && it.mime == "audio/mpeg" && it.fileName == "voice.mp3" })

            val workerParts = supported.forWorker("work:0123456789abcdef01234567", input)
            assertTrue(workerParts.any { it is UIMessagePart.Video })
            assertTrue(workerParts.any { it is UIMessagePart.Audio })
            assertTrue(workerParts.filterIsInstance<UIMessagePart.Text>().any { it.text.contains("attachments/in-1/1-clip.mp4") })

            // Claude-only cloud model should not receive raw Video/Audio parts
            val claudeOnly = DialogueAttachmentContent(relay, workspace) { setOf(Modality.IMAGE) }
            val claudeRouterParts = claudeOnly.forRouter(input)
            assertFalse(claudeRouterParts.any { it is UIMessagePart.Video || it is UIMessagePart.Audio })
            assertTrue(claudeRouterParts.filterIsInstance<UIMessagePart.Text>().any { it.text.contains("暂不支持原生视频输入") })
            assertTrue(claudeRouterParts.filterIsInstance<UIMessagePart.Text>().any { it.text.contains("暂不支持原生音频输入") })
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun cloudContextManagerEstimatesByMetadataAndDowngradesOlderMediaTurnsPreservingLayer5() {
        val tmpDir = Files.createTempDirectory("cloud-ctx-av").toFile()
        try {
            val mgr = CloudContextManager(checkpointsDir = tmpDir)
            val hugeB64Video = UIMessagePart.Video(
                url = "data:video/mp4;base64," + "A".repeat(400_000),
                mime = "video/mp4",
                metadata = mediaAttachmentMetadata(fileName = "old.mp4", durationSeconds = 10.0),
            )
            // Must use duration formula (10 * 260 = 2600), NOT base64 string length (~100_000 tokens)!
            assertEquals(2_600, mgr.estimateTokens(UIMessage(role = MessageRole.USER, parts = listOf(hugeB64Video))))

            val turn1 = UIMessage(role = MessageRole.USER, parts = listOf(UIMessagePart.Text("t1"), hugeB64Video))
            val reply1 = UIMessage.assistant("r1")
            val turn2 = UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Text("t2"),
                    UIMessagePart.Audio(url = "data:audio/mpeg;base64,SUQzAw==", fileName = "mid.mp3", mime = "audio/mpeg"),
                ),
            )
            val reply2 = UIMessage.assistant("r2")
            val turn3 = UIMessage(
                role = MessageRole.USER,
                parts = listOf(
                    UIMessagePart.Text("t3"),
                    UIMessagePart.Video(
                        url = "data:video/mp4;base64,AAAA",
                        mime = "video/mp4",
                        metadata = mediaAttachmentMetadata(fileName = "latest.mp4", durationSeconds = 5.0),
                    ),
                ),
            )

            val prepared = mgr.prepareRequestMessages(
                systemPrompt = "sys",
                memories = emptyList(),
                conversationId = "conv-1",
                historyMessages = listOf(turn1, reply1, turn2, reply2, turn3),
                tokenBudget = 32_000,
                includeCurrentTime = true,
            )
            val userMessages = prepared.filter { it.role == MessageRole.USER }
            assertEquals(3, userMessages.size)
            // Turn 1 (older than last 2 user turns) must be downgraded to text placeholder
            assertFalse(userMessages[0].parts.any { it is UIMessagePart.Video })
            assertTrue(userMessages[0].parts.filterIsInstance<UIMessagePart.Text>().any { it.text.contains("早期视频附件: old.mp4, 0:10") })
            // Turn 2 & Turn 3 retained
            assertTrue(userMessages[1].parts.any { it is UIMessagePart.Audio })
            assertTrue(userMessages[2].parts.any { it is UIMessagePart.Video })
            // Layer 5 dynamic envelope must be the FIRST text part of latest user turn (before user text and Video)
            val latestParts = userMessages[2].parts
            assertTrue((latestParts[0] as UIMessagePart.Text).text.contains("<current-time"))
            assertEquals("t3", (latestParts[1] as UIMessagePart.Text).text)
            assertTrue(latestParts[2] is UIMessagePart.Video)
        } finally {
            tmpDir.deleteRecursively()
        }
    }
}

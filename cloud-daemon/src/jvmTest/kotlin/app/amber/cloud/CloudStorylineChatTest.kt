package app.amber.cloud

import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.orchestration.DialogueVoiceMessage
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.orchestration.OpenLoopStory
import app.amber.cloud.orchestration.PendingEvidencePayload
import app.amber.cloud.orchestration.mentionsHeldFact
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.StreamActivity
import app.amber.cloud.runtime.storylineMemo
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.nio.file.Files
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CloudStorylineChatTest {
    private val now = Instant.parse("2026-12-23T03:00:00Z").toEpochMilli()
    private val update = "董事会将提前一年启动交接"
    private val conv = PRIMARY_CONVERSATION_ID.toString()

    private fun CloudAgentKernel.hold(owner: String, topic: String, fact: String, time: Long): OpenLoopRecord {
        val store = orchestrationStore.openLoops
        val loop = assertNotNull(store.createOrUpdateLatentLoop(
            owner, conv, DEFAULT_CLOUD_ORIGIN_LEDGER_ID, "anchor-$topic", "", topic, "", OpenLoopStore.INTENT_NEWS_FOLLOWUP,
            completeness = 10, stakes = 2, searchQuery = topic, nowMs = time,
            story = OpenLoopStory(subjectKey = topic, facet = topic),
        ))
        store.savePendingEvidence(
            loop.id, conv, "fact-$topic", "1", OpenLoopRecord.SOURCE_PUBLIC,
            PendingEvidencePayload(
                signalId = "signal-$topic", title = topic, deliveryText = fact, summary = fact,
                sourceLabel = "消息社", sourceUrl = "https://example.org/report", fetchedAtMs = time,
                deliveryMode = "hold_for_chat", factFingerprint = "fp-$topic",
                claimConfigVersion = proactiveEngine.restraintGate.currentHeartbeatConfigVersion(),
            ), time + 30L * 86_400_000L, time,
        )
        return loop
    }

    private fun withKernel(model: CloudModelClient, test: suspend CloudAgentKernel.() -> Unit) = runBlocking {
        val dir = Files.createTempDirectory("held-story-chat").toFile()
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "test-held-chat", clockMs = { now })
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(
                heartbeatIntervalMinutes = 30, commitmentExtractionEnabled = false, nowEpochMs = now,
            )
            kernel.test()
        } finally {
            kernel.router.shutdown()
            kernel.nativeDialogue.closeAndJoin()
            kernel.commitmentExtractor.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
        Unit
    }

    @Test
    fun nativeRouterOffersOneOptionalFactAndAcknowledgesOnlyCommittedMention() {
        val requests = mutableListOf<List<UIMessage>>()
        val model = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit): UIMessage {
                requests += messages
                return if (requests.size == 1) UIMessage.assistant("接班人这事，我们可以慢慢聊。")
                else UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool(
                    "speak", "chat_reply", """{"reply":"有一点进展。","voiceMessage":"消息社说，$update。"}""",
                )))
            }
        }
        withKernel(model) {
            gatewayState.pairDevice(gatewayState.issuePairingTicket(), "ios", "phone")
            val owner = gatewayState.loadDevicesStrict().single()
            val loop = hold(owner.id, "接班人安排", update, now - 2)
            val unrelated = "即将启动二期改造"
            hold(owner.id, "大桥扩建", unrelated, now - 1)
            val store = orchestrationStore.openLoops
            suspend fun send(id: String): String {
                val receipt = nativeDialogue.submit(owner, id, "接班人有什么消息？")
                withTimeout(5_000) {
                    while (!orchestrationStore.dialogue.isConsumed(receipt.eventId)) delay(10)
                    router.awaitIdle()
                }
                return "reply:${receipt.eventId}:0"
            }

            send("ignored")
            val request = requests.single()
            assertFalse(update in request.first().toText())
            val user = request.last().toText()
            assertContains(user, "不合适可以完全不提")
            assertContains(user, "消息社 2026-12-23 查到")
            assertContains(user, update)
            assertFalse(unrelated in user)
            assertTrue(store.listDeliveredFacts(now).isEmpty())
            assertTrue(store.getLoop(loop.id)!!.details.story!!.knownFacts.isEmpty())

            val replyId = send("used")
            val delivered = store.listDeliveredFacts(now).single()
            assertEquals(replyId, delivered.payload.adoptedByEventId)
            assertContains(orchestrationStore.dialogue.findEvent(replyId)!!.voiceMessage!!.transcript, update)
            assertEquals(listOf(update), store.getLoop(loop.id)!!.details.story!!.knownFacts)
            assertEquals(listOf(unrelated), store.listPendingEvidence(nowMs = now, deliveryMode = "hold_for_chat").map { it.payload.summary })
            assertFalse(conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)!!.messageNodes.any {
                "不合适可以完全不提" in it.currentMessage.toText()
            })
        }
    }

    @Test
    fun scopedOffersRespectTimeContextAndRevocation() = withKernel(CloudModelClient { _, _ -> error("no model needed") }) {
        val conversation = Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList())
        conversationStorage.saveConversation(conversation)
        val loop = hold("phone", "接班人", update, now - 8 * 86_400_000L)
        val store = orchestrationStore.openLoops
        store.expireStale(now)
        assertEquals(OpenLoopRecord.STATUS_EXPIRED, store.getLoop(loop.id)!!.status)
        val chat = DialogueInput("id", "phone", "req", "message", "最近有啥？", "topic")
        val memo = assertNotNull(storylineMemo(chat))
        assertContains(memo.text, update)
        assertTrue(memo.text.length <= 150)
        val tight = contextManager.prepareRequestMessages(
            "system", emptyList(), conv, listOf(UIMessage.user(chat.text)),
            tokenBudget = 12, includeCurrentTime = false, storylineMemo = memo.text,
        )
        assertEquals(chat.text, tight.last().toText())
        assertContains(assertNotNull(storylineMemo(chat.copy(text = "陪我聊聊"))).text, update)
        listOf(
            chat.copy(text = "今天几号？"), chat.copy(text = "最近有什么好吃的？"), chat.copy(text = "天气预报有什么新消息？"),
            chat.copy(text = "最近有啥？我在忙"), chat.copy(text = "心情不好，陪我聊聊"),
            chat.copy(text = "接班人不用跟进了"), chat.copy(text = "帮我写一篇接班人分析"),
            chat.copy(parentRunId = "forward"), chat.copy(privateAudienceOnly = true), chat.copy(workItemId = "work"),
            chat.copy(deviceId = "another"), chat.copy(conversationId = "other"), chat.copy(ledgerId = "another"),
        ).forEach { assertNull(storylineMemo(it), it.toString()) }
        assertTrue(conversationStorage.updateMemoryMode(PRIMARY_CONVERSATION_ID, ConversationMemoryMode.DISABLED))
        assertNull(storylineMemo(chat))
        assertTrue(conversationStorage.updateMemoryMode(PRIMARY_CONVERSATION_ID, ConversationMemoryMode.ENABLED))
        proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 0, nowEpochMs = now)
        assertNull(storylineMemo(chat))
        proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now)
        assertNull(storylineMemo(chat))
        assertTrue(store.listPendingEvidence(nowMs = now + 6 * 86_400_000L, deliveryMode = "hold_for_chat").isEmpty())
    }

    @Test
    fun detectionRequiresTheSpokenOrWrittenFact() {
        val event = DialogueEvent("reply:input:0", DialogueEventKinds.ASSISTANT_REPLY, "assistant", "消息社说，$update。", "topic")
        assertTrue(event.mentionsHeldFact(update))
        assertFalse(event.copy(text = "消息社说董事会没有进展。").mentionsHeldFact(update))
        assertFalse(event.copy(voiceMessage = DialogueVoiceMessage.from("其他内容", true)).mentionsHeldFact(update))
        assertFalse(event.mentionsHeldFact("。"))
    }
}

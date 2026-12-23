package app.amber.cloud

import app.amber.ai.core.TokenUsage
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveWakeupStore
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.StreamActivity
import app.amber.cloud.runtime.TurnPrivacyState
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class AgentSelfWakeupTest {
    private val hour = 3_600_000L
    private var now = Instant.parse("2026-12-23T03:00:00Z").toEpochMilli()
    private val tool = "schedule_self_wakeup"
    private val note = "看看面试之后是否适合聊一聊"
    private val args = """{"delayMinutes":60,"note":"$note","topicKey":"面试","asVoice":true}"""
    private val body = "刚想起你说今天有面试，准备了这么久也挺不容易的。想聊的话我就在这儿，累了就好好歇一会儿吧。"
    private val prompts = mutableListOf<String>()
    private var decision = { """{"should_send":true,"body":"$body","as_voice":true}""" }
    private var toolOffered = false

    private fun withKernel(block: suspend CloudAgentKernel.() -> Unit) = runBlocking {
        val dir = Files.createTempDirectory("self-wakeup").toFile()
        val model = object : CloudModelClient {
            override val supportsBoundedOutput = true
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit): UIMessage {
                if (toolOffered || tools.none { it.name == tool }) return UIMessage.assistant("祝你顺利。")
                toolOffered = true
                return UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool("later", tool, args)))
            }
            override suspend fun generateReplyBounded(messages: List<UIMessage>, tools: List<Tool>, maxOutputTokens: Int): UIMessage {
                if ("你以前给自己留" !in messages.first().toText()) return UIMessage.assistant("{}")
                check(tools.isEmpty() && maxOutputTokens <= 384)
                prompts += messages.last().toText()
                return UIMessage.assistant(decision()).copy(usage = TokenUsage(80, 20, 100))
            }
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "self-wakeup-test", clockMs = { now })
        try {
            kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "phone")
            kernel.proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 30,
                commitmentExtractionEnabled = false, nowEpochMs = now)
            kernel.block()
        } finally {
            kernel.stopProactiveLoop()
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

    private suspend fun CloudAgentKernel.anchor() {
        conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
        val input = DialogueInput("source", gatewayState.loadDevicesStrict().single().id, "r", "message", "下午有个面试", "chat")
        orchestrationStore.dialogue.accept(input, "fingerprint")
        orchestrationStore.dialogue.consume(listOf(input))
    }

    private suspend fun CloudAgentKernel.schedule(json: String = args, privateSource: Boolean = false): Boolean =
        withContext(RouterTurnAuthContext(true, PRIMARY_CONVERSATION_ID.toString(),
            turnPrivacyState = TurnPrivacyState(privateSource), nativeInputId = "source")) {
            val owner = CloudPrincipal.OwnerUser(gatewayState.loadDevicesStrict().single().id, "app")
            val result = toolRegistry.executeGate(tool, Json.parseToJsonElement(json).jsonObject, principal = owner)
            assertFalse(note in result.toString())
            result.jsonObject.getValue("ok").jsonPrimitive.boolean
        }

    @Test
    fun nativeOwnerCanLeaveAPrivateNoteThenChooseOnePureVoiceAtReview() = withKernel {
        val owner = gatewayState.loadDevicesStrict().single()
        val receipt = nativeDialogue.submit(owner, "r", "下午有个面试")
        val dialogue = orchestrationStore.dialogue
        withTimeout(5_000) {
            while (!dialogue.isConsumed(receipt.eventId)) delay(10)
            router.awaitIdle()
        }
        assertTrue(toolOffered)
        val saved = proactiveWakeupStore.listPending().single()
        assertEquals(receipt.eventId, saved.selfNote?.sourceEventId)
        assertEquals(now + hour, saved.triggerAtEpochMs)
        assertEquals(note, ProactiveWakeupStore(proactiveDir).get(saved.id)?.selfNote?.note)
        assertNull(proactiveWakeupStore.listForOwner().single().selfNote)
        assertTrue(dialogue.page(0, 50).items.none { note in it.text })
        now += hour
        assertTrue(selfWakeupTriggerSource.pollAll(now).isEmpty())
        val result = assertIs<ProactiveRunResult.PushedAtL3>(runProactiveCycle(now).single())
        assertEquals(true, result.durablyRecorded)
        assertTrue(note in prompts.single())
        val event = dialogue.page(0, 50).items.single { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE }
        assertEquals("self_wakeup", event.sourceKind)
        assertTrue(event.omitOriginSuffix)
        val voice = assertNotNull(event.voiceMessage)
        assertTrue(voice.pureVoice && voice.estimatedDurationSeconds in 10..30)
        assertEquals(body, voice.transcript)
        assertFalse(note in event.toString())
        assertNull(ProactiveWakeupStore(proactiveDir).get(saved.id)?.selfNote)
        assertTrue(runProactiveCycle(now + 60_000).isEmpty())
        assertEquals(1, prompts.size)
    }

    @Test
    fun validatorRejectsPrivateOrInvalidInputAndEnforcesSharedPersistedQuota() = withKernel {
        anchor()
        assertTrue(toolRegistry.declaredTools(principal = CloudPrincipal.OwnerUser("owner", "telegram")).none { it.name == tool })
        assertFalse(schedule(privateSource = true))
        assertFalse(schedule(args.replace(note, "私密设备便签")))
        assertFalse(schedule(args.replace(note, "验证码 123456")))
        assertFalse(schedule(args.replace("60", "0")))
        assertFalse(schedule(args.replace("60", "129601")))
        assertFalse(schedule("""{"note":"$note","delayMinutes":60,"triggerAtIso":"2026-12-23T04:00:00Z"}"""))
        assertTrue(schedule("""{"note":"$note","triggerAtIso":"2026-12-23T04:00:00Z"}"""))
        assertFalse(schedule(args.replace("60", "85")))
        val first = proactiveWakeupStore.listPending().single()
        assertTrue(proactiveWakeupStore.cancel(first.id))
        assertNull(proactiveWakeupStore.get(first.id)?.selfNote)
        assertFalse(schedule())
        val limit = ProactiveWakeupStore.MAX_AGENT_DAILY_CREATES
        for (n in 2..limit) assertTrue(schedule(args.replace("60", (60 * n).toString())))
        assertFalse(schedule(args.replace("60", (60 * (limit + 1)).toString())))
        assertEquals(limit, ProactiveWakeupStore(proactiveDir).agentCreatedCountForDay(now))
    }

    @Test
    fun discussedTopicOrQuietTriggerIsConsumedWithoutPromptOrDelayedReminder() = withKernel {
        anchor()
        assertTrue(schedule())
        val dialogue = orchestrationStore.dialogue
        dialogue.append(DialogueEvent("later", DialogueEventKinds.USER_MESSAGE, "user", "面试已经结束了", "chat"))
        now += hour
        assertTrue(runProactiveCycle(now).isEmpty())
        assertTrue(proactiveWakeupStore.listPending().isEmpty())
        assertTrue(schedule(args.replace("面试", "比赛").replace("60", "720")))
        now += 12 * hour
        assertTrue(runProactiveCycle(now).isEmpty())
        assertTrue(proactiveWakeupStore.listPending().isEmpty())
        assertTrue(prompts.isEmpty())
        assertTrue(dialogue.page(0, 50).items.none { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE })
    }

    @Test
    fun internalCueAndToolNamesAreNeverAnOutwardMessage() = withKernel {
        anchor()
        for (invalid in listOf("给你的提醒是$note", "我调用了 schedule_self_wakeup。")) {
            assertTrue(schedule())
            decision = { """{"should_send":true,"body":"$invalid"}""" }
            now += hour
            assertTrue(runProactiveCycle(now).isEmpty())
        }
        assertEquals(2, prompts.size)
        assertTrue(orchestrationStore.dialogue.page(0, 50).items.none { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE })
    }

    @Test
    fun agentCanDeclineOrSwitchToTextAndNewOwnerInputWinsARace() = withKernel {
        anchor()
        assertTrue(schedule())
        decision = { """{"should_send":false}""" }
        now += hour
        assertTrue(runProactiveCycle(now).isEmpty())
        assertTrue(schedule())
        val dialogue = orchestrationStore.dialogue
        decision = {
            dialogue.append(DialogueEvent("later", DialogueEventKinds.USER_MESSAGE, "user", "我回来了", "chat"))
            """{"should_send":true,"body":"刚刚想起你来了。","as_voice":false}"""
        }
        now += hour
        assertTrue(runProactiveCycle(now).isEmpty())
        assertTrue(schedule())
        decision = { """{"should_send":true,"body":"$body","as_voice":false}""" }
        now += hour
        assertEquals(true, assertIs<ProactiveRunResult.PushedAtL3>(runProactiveCycle(now).single()).durablyRecorded)
        assertEquals(3, prompts.size)
        val event = dialogue.page(0, 50).items.single { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE }
        assertTrue(body in event.text)
        assertNull(event.voiceMessage)
    }
}

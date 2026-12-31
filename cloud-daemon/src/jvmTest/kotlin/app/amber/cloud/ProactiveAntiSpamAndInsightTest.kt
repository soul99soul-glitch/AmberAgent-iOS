package app.amber.cloud

import app.amber.ai.core.TokenUsage
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.SyncTodoItem
import app.amber.cloud.gateway.TodoSyncStore
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.DeviceContextPrepTriggerSource
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.L2EvaluationRequest
import app.amber.cloud.proactive.ProactiveFeedbackAction
import app.amber.cloud.proactive.ProactiveFollowupCandidate
import app.amber.cloud.proactive.ProactiveFollowupStore
import app.amber.cloud.proactive.ProactiveInsightCheckinSource
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveTriggerSignal
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.proactive.TriggerCategory
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.MemoryBatchOpDto
import app.amber.cloud.runtime.SyncMemoryDto
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ProactiveAntiSpamAndInsightTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val shanghai = ZoneId.of("Asia/Shanghai")

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute).atZone(shanghai).toInstant().toEpochMilli()

    private fun closeKernel(kernel: CloudAgentKernel) = runBlocking {
        kernel.stopProactiveLoop()
        kernel.nativeDialogue.closeAndJoin()
        kernel.conversationTagger.closeAndJoin()
        kernel.supertagStore.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
    }

    @Test
    fun `slow insight leaves deterministic polling running and cannot send after quiet hours start`() = runBlocking {
        val dir = Files.createTempDirectory("proactive-insight-poll").toFile()
        val now = AtomicReference(epochMsAt(2026, 12, 12, 22, 58))
        val modelStarted = CompletableDeferred<Unit>()
        val modelReply = CompletableDeferred<UIMessage>()
        val todoPush = CompletableDeferred<PushMessagePayload>()
        val kernel = CloudAgentKernel(dir, insightModel { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_insight_context>") }) {
                modelStarted.complete(Unit)
                modelReply.await()
            } else UIMessage.assistant("{}")
        }, masterSecretOverride = "insight-poll", clockMs = { now.get() })
        try {
            val paired = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(paired.deviceId)!!
            kernel.proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now.get())
            kernel.gatewayState.pushSender = PushSender { payload ->
                todoPush.complete(payload)
                Result.success(Unit)
            }
            val remindAt = epochMsAt(2026, 12, 12, 22, 59)
            kernel.gatewayState.todoSyncStore.mergeBatch(device, listOf(
                SyncTodoItem(id = "late-train", title = "带上车票", status = "open", remindAtMs = remindAt, updatedAtMs = now.get()),
            ))
            kernel.startProactiveLoop(pollIntervalMs = 20)
            withTimeout(5_000) { modelStarted.await() }
            now.set(remindAt)
            assertEquals("带上车票", withTimeout(5_000) { todoPush.await() }.title)
            now.set(epochMsAt(2026, 12, 12, 23, 0))
            modelReply.complete(UIMessage.assistant(
                """{"should_send":true,"category":"timely_care","topic_key":"慢洞察","asVoice":true,"title":"刚好想起你","body":"今天事情都办妥了，今晚早点休息。"}""",
            ))
            withTimeout(5_000) {
                while (kernel.orchestrationStore.dialogue.page(after = 0, limit = 100).items.none {
                    it.proactive?.sourceLabel == "洞察留言"
                }) delay(20)
            }
            val note = kernel.orchestrationStore.dialogue.page(after = 0, limit = 100).items.single {
                it.proactive?.sourceLabel == "洞察留言"
            }
            assertEquals("今天事情都办妥了，今晚早点休息。", note.text)
            assertNull(note.voiceMessage)
            assertEquals("digest", note.proactive?.urgency)
            assertEquals(true, note.proactive?.silent)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun disabledHeartbeatRejectsAnInflightInsightBeforeDedupAndDelivery(): Unit = runBlocking {
        val dir = Files.createTempDirectory("insight-off").toFile()
        val now = epochMsAt(2026, 12, 12, 10, 0)
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val kernel = CloudAgentKernel(dir, insightModel { _, _ ->
            started.complete(Unit)
            release.await()
            UIMessage.assistant("""{"should_send":true,"category":"unclosed_followup","topic_key":"出发",
                "title":"车票","body":"出发前记得带上车票。","followup_id":"ticket"}""")
        }, masterSecretOverride = "insight-off", clockMs = { now })
        try {
            val gate = kernel.proactiveEngine.restraintGate
            gate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now)
            kernel.proactiveFollowupStore.upsertBatch("phone", listOf(
                ProactiveFollowupCandidate("ticket", subject = "带上车票", windowStartMs = now - 1,
                    windowEndMs = now + 7_200_000L),
            ), now)
            val cycle = async { kernel.runProactiveCycle(now) }
            withTimeout(5_000) { started.await() }
            gate.updateConfig(heartbeatIntervalMinutes = 0, nowEpochMs = now)
            release.complete(Unit)
            assertTrue(cycle.await().isEmpty())
            assertEquals("ticket", kernel.proactiveFollowupStore.listDue(now).single().id)
            assertTrue(kernel.orchestrationStore.dialogue.page(0, 100).items.none { it.proactive != null })
            assertEquals(0, gate.statusSnapshot(now).pushesToday)
            gate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now)
            assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(now + 3_600_000L).single())
        } finally { release.complete(Unit); closeKernel(kernel); dir.deleteRecursively() }
    }

    private fun insightModel(reply: suspend (List<UIMessage>, List<Tool>) -> UIMessage) = object : CloudModelClient {
        override val supportsBoundedOutput = true
        override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>): UIMessage =
            error("Unexpected unbounded insight request")
        override suspend fun generateReplyBounded(
            messages: List<UIMessage>, tools: List<Tool>, maxOutputTokens: Int,
        ): UIMessage {
            check(maxOutputTokens == 512 && tools.isEmpty())
            return reply(messages, tools)
        }
    }

    @Test
    fun spontaneousVoiceReachesChatOnceAfterSilenceAndRespectsMuteAcrossRestart() = runBlocking {
        val dir = Files.createTempDirectory("insight-spontaneous").toFile()
        val morning = epochMsAt(2026, 12, 12, 9, 0)
        val hour = 3_600_000L
        var now = morning
        val prompts = mutableListOf<List<UIMessage>>()
        val body = "早啊，刚才突然有点想你，就想留两句话在这儿。你醒了慢慢听，今天也不用急着赶路，先给自己一点时间。"
        val model = insightModel { messages, _ ->
            prompts += messages
            UIMessage.assistant("""{"should_send":true,"category":"spontaneous_checkin","body":"$body","as_voice":true}""")
        }
        fun open() = CloudAgentKernel(dir, model, masterSecretOverride = "checkin-test", clockMs = { now })
        var kernel = open()
        val pushes = CopyOnWriteArrayList<PushMessagePayload>()
        try {
            pairIosWithPush(kernel)
            kernel.gatewayState.pushSender = PushSender { payload -> pushes.add(payload); Result.success(Unit) }
            val dialogue = kernel.orchestrationStore.dialogue
            dialogue.append(DialogueEvent("private", DialogueEventKinds.USER_MESSAGE, "user", "私密邮件内容", "mail",
                createdAtMs = morning - 13 * hour, privateAudienceOnly = true, audienceOwnerId = "phone"))
            dialogue.append(DialogueEvent("evening", DialogueEventKinds.USER_MESSAGE, "user", "今天聊得很开心", "chat",
                createdAtMs = morning - 12 * hour, conversationId = PRIMARY_CONVERSATION_ID.toString()))
            // No calendar, memory, notification, follow-up or task. Quiet hours still mean no check-in.
            now = epochMsAt(2026, 12, 12, 4, 0)
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertTrue(prompts.isEmpty())
            now = morning
            val result = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(now).single())
            assertEquals(true, result.durablyRecorded)
            assertFalse(result.restraintVerdict.silentNoteOnly)
            assertFalse(result.restraintVerdict.silentDelivery)
            assertTrue("spontaneous_checkin" in prompts.single().first().toText())
            assertTrue("\"as_voice\"" in prompts.single().first().toText())
            assertTrue("2026-12-12T09:00" in prompts.single().last().toText())
            assertTrue("今天聊得很开心" in prompts.single().last().toText())
            assertFalse("私密邮件内容" in prompts.single().last().toText())
            val event = dialogue.page(0, 50).items.single { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE }
            assertEquals("spontaneous_checkin", event.sourceKind)
            assertTrue(event.omitOriginSuffix)
            val voice = assertNotNull(event.voiceMessage)
            assertTrue(voice.pureVoice)
            assertTrue(voice.estimatedDurationSeconds in 10..30)
            assertEquals(body, voice.transcript)
            assertTrue(kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)!!.currentMessages.single().toText().contains(body))
            assertEquals(1, pushes.size)
            assertEquals("点击查看提醒详情", pushes.single().body)
            assertTrue(kernel.proactiveEngine.restraintGate.listSilentDiscoveries().isEmpty())
            now += 10 * hour
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            closeKernel(kernel)
            kernel = open()
            assertTrue(kernel.runProactiveCycle(now + hour).isEmpty())
            kernel.applyProactiveFeedback(event.proactive!!.signalId, ProactiveFeedbackAction.MUTE_TOPIC, nowEpochMs = now)
            now = morning + 24 * hour
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertEquals(1, prompts.size)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun silentReviewBacksOffAcrossRestartWithoutConsumingTheDailyGreeting() = runBlocking {
        val dir = Files.createTempDirectory("greeting-review").toFile()
        val hour = 3_600_000L
        var now = epochMsAt(2026, 12, 12, 9, 0)
        var calls = 0
        val model = insightModel { messages, _ ->
            assertTrue("过去 24 小时主动语音 0 条" in messages.first().toText())
            calls++
            UIMessage.assistant(if (calls == 1) "SILENT" else
                """{"should_send":true,"category":"spontaneous_checkin","body":"今早忽然想起你来啦。"}""")
        }
        fun open() = CloudAgentKernel(dir, model, masterSecretOverride = "greeting-review", clockMs = { now })
        var kernel = open()
        try {
            kernel.orchestrationStore.dialogue.append(DialogueEvent("old", DialogueEventKinds.USER_MESSAGE,
                "user", "晚安", "chat", createdAtMs = now - 10 * hour))
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertEquals(0, kernel.proactiveEngine.restraintGate.statusSnapshot(now).pushesToday)
            closeKernel(kernel)
            kernel = open()
            now += hour
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertEquals(1, calls)
            now += hour
            assertEquals(true, assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(now).single()).durablyRecorded)
            now += 8 * hour
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertEquals(2, calls)
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun freshVenueChangeWithAnImminentDeadlineCanReachDeliveryWithinAnHour() = runBlocking {
        val dir = Files.createTempDirectory("early-insight").toFile()
        var now = epochMsAt(2026, 12, 12, 9, 0)
        val by = epochMsAt(2026, 12, 12, 10, 0)
        var calls = 0
        val kernel = CloudAgentKernel(dir, insightModel { _, _ ->
            calls++
            UIMessage.assistant(if (calls == 1)
                """{"should_send":true,"category":"unclosed_followup","title":"项目彩排","body":"彩排在1号楼。","followup_id":"original"}"""
            else
                """{"should_send":true,"category":"unclosed_followup","title":"彩排改期","body":"彩排提前到十点，记得去2号楼。","followup_id":"changed","evidence_id":"changed","impact":"schedule_change","action_by_ms":$by}""")
        }, masterSecretOverride = "early-insight", clockMs = { now })
        try {
            fun post(id: String, hint: String) {
                kernel.proactiveFollowupStore.upsertBatch("phone", listOf(
                    ProactiveFollowupCandidate(id, subject = "项目彩排", contextHint = hint,
                        windowStartMs = now, windowEndMs = by, createdAtMs = now)
                ), now)
            }
            post("original", "1号楼")
            val first = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(now).single())
            now += 45 * 60_000L
            post("changed", "改地点，换到2号楼，改期到今天 10 点，请确认参加")
            val result = kernel.runProactiveCycle(now)
            assertEquals(2, calls)
            val second = assertIs<ProactiveRunResult.PushedAtL3>(result.single())
            assertEquals(first.l1Delta.topicKey, second.l1Delta.topicKey)
            assertTrue(first.l1Delta.signalId != second.l1Delta.signalId)
            assertEquals(true, second.durablyRecorded)
            assertFalse(second.restraintVerdict.silentDelivery)
            assertTrue(kernel.proactiveFollowupStore.listDue(now).isEmpty())
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun ordinaryOrStaleEvidenceCannotOpenTheThreeHourReviewWindow() = runBlocking {
        val dir = Files.createTempDirectory("ordinary-insight").toFile()
        val start = epochMsAt(2026, 12, 12, 9, 0)
        var now = start
        var calls = 0
        val kernel = CloudAgentKernel(dir, insightModel { _, _ ->
            calls++
            UIMessage.assistant(if (calls == 1)
                """{"should_send":true,"category":"unclosed_followup","title":"彩排","body":"带上资料。","followup_id":"original"}"""
            else
                """{"should_send":true,"category":"cross_source","title":"无关提醒","body":"记得准备车票。"}""")
        }, masterSecretOverride = "ordinary-insight", clockMs = { now })
        try {
            fun candidate(id: String, hint: String, at: Long) = ProactiveFollowupCandidate(
                id, subject = id, contextHint = hint, windowStartMs = now, windowEndMs = now + 3_600_000L, createdAtMs = at)
            kernel.proactiveFollowupStore.upsertBatch("phone", listOf(candidate("original", "带资料", now)), now)
            assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(now).single())
            now += 45 * 60_000L
            kernel.proactiveFollowupStore.upsertBatch("phone", listOf(
                candidate("review", "1号楼", now), candidate("stale", "改地点到2号楼", start - 1)
            ), now)
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            assertEquals(1, calls)
            now += 45 * 60_000L
            kernel.proactiveFollowupStore.upsertBatch("phone", listOf(candidate("new", "换到3号楼", now)), now)
            // A fresh candidate cannot lend the exception to an unrelated, unreferenced draft.
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(now).isEmpty())
            assertEquals(2, calls)
            now = start + 179 * 60_000L
            kernel.proactiveFollowupStore.upsertBatch("phone", listOf(candidate("regular", "带上车票", now)), now)
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(now).isEmpty())
            assertEquals(2, calls)
            now += 60_000L
            assertEquals(1, kernel.proactiveInsightCheckinSource.pollAll(now).size)
            assertEquals(3, calls)
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun changedFollowupGetsANewDeliveryKeyButKeepsTheMutedTopic() = runBlocking {
        val dir = Files.createTempDirectory("followup-change").toFile()
        val hour = 3_600_000L
        var now = epochMsAt(2026, 12, 12, 9, 0)
        var revision = 1
        val kernel = CloudAgentKernel(dir, insightModel { _, _ ->
            UIMessage.assistant("""{"should_send":true,"category":"unclosed_followup","title":"项目彩排","body":"项目彩排在${revision}号楼。","followup_id":"f$revision"}""")
        }, masterSecretOverride = "followup-change", clockMs = { now })
        try {
            suspend fun post(hint: String): List<ProactiveRunResult> {
                val candidate = ProactiveFollowupCandidate("f$revision", subject = "项目彩排", contextHint = hint,
                    windowStartMs = now, windowEndMs = now + hour, createdAtMs = now)
                kernel.proactiveFollowupStore.upsertBatch("phone", listOf(candidate), now)
                return kernel.runProactiveCycle(now)
            }
            val first = assertIs<ProactiveRunResult.PushedAtL3>(post("1号楼").single())
            now += 4 * hour
            revision++
            val second = assertIs<ProactiveRunResult.PushedAtL3>(post("改地点，换到2号楼").single())
            assertTrue(second.l1Delta.signalId != first.l1Delta.signalId)
            assertEquals(first.l1Delta.topicKey, second.l1Delta.topicKey)
            assertEquals(true, second.durablyRecorded)
            kernel.proactiveEngine.restraintGate.muteTopicForDays(second.l1Delta.topicKey, now)
            now += 24 * hour
            revision++
            assertTrue(post("改地点，换到3号楼").isEmpty())
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun recentReplyBlocksGreetingsAndDecliningAllowsSameDayReviewAfterTwoHours() = runBlocking {
        val dir = Files.createTempDirectory("insight-leave-space").toFile()
        val morning = epochMsAt(2026, 12, 12, 9, 0)
        val hour = 3_600_000L
        var calls = 0
        val kernel = CloudAgentKernel(dir, insightModel { _, _ ->
            calls++
            UIMessage.assistant(if (calls == 1) """{"should_send":false}""" else
                """{"should_send":true,"category":"spontaneous_checkin","body":"忽然想起上次聊天，忍不住笑了。","as_voice":false}""")
        }, masterSecretOverride = "checkin-no", clockMs = { morning })
        try {
            val dialogue = kernel.orchestrationStore.dialogue
            dialogue.append(DialogueEvent("old", DialogueEventKinds.USER_MESSAGE, "user", "上次的话题", "chat", createdAtMs = morning - 10 * hour))
            dialogue.append(DialogueEvent("recent", DialogueEventKinds.ASSISTANT_REPLY, "assistant", "先歇会儿吧", "chat", createdAtMs = morning - hour))
            assertTrue(kernel.runProactiveCycle(morning).isEmpty())
            assertEquals(0, calls)
            assertTrue(kernel.runProactiveCycle(morning + 7 * hour).isEmpty())
            assertTrue(kernel.runProactiveCycle(morning + 8 * hour).isEmpty())
            assertEquals(1, calls)
            val gate = kernel.proactiveEngine.restraintGate
            assertEquals(0, gate.statusSnapshot(morning + 8 * hour).pushesToday)
            val later = morning + 9 * hour
            val delivered = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(later).single())
            assertEquals(true, delivered.durablyRecorded)
            assertEquals(2, calls)
            assertEquals(1, gate.statusSnapshot(later).pushesToday)
            // The next morning is a new date, but only 15 hours after delivery.
            assertTrue(kernel.runProactiveCycle(morning + 24 * hour).isEmpty())
            assertEquals(2, calls)
            val event = dialogue.page(0, 50).items.single { it.proactive != null }
            assertTrue(event.omitOriginSuffix)
            assertNull(event.voiceMessage)
            assertEquals("忽然想起上次聊天，忍不住笑了。", event.text)
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun unsolicitedDraftExpiresIfChatResumesOrQuietHoursBeginDuringInference() = runBlocking {
        for (change in listOf("chat", "quiet", "stale", "no_evidence")) {
            val dir = Files.createTempDirectory("insight-draft").toFile()
            val start = epochMsAt(2026, 12, 12, if (change == "stale") 14 else 22, 58)
            var now = start
            var calls = 0
            lateinit var kernel: CloudAgentKernel
            val model = insightModel { _, _ ->
                calls++
                when (change) {
                    "chat" -> kernel.orchestrationStore.dialogue.append(
                        DialogueEvent("new", DialogueEventKinds.USER_MESSAGE, "user", "在吗", "chat", createdAtMs = start + 1),
                    )
                    "quiet" -> now = start + 120_000
                    "stale" -> now = start + 16 * 60_000
                }
                val category = if (change == "no_evidence") "cross_source" else "spontaneous_checkin"
                UIMessage.assistant("""{"should_send":true,"category":"$category","body":"有点想你，就来留句话。","as_voice":false}""")
            }
            kernel = CloudAgentKernel(dir, model, masterSecretOverride = "checkin-race", clockMs = { now })
            try {
                val dialogue = kernel.orchestrationStore.dialogue
                dialogue.append(DialogueEvent("last", DialogueEventKinds.USER_MESSAGE, "user", "回头聊", "chat",
                    createdAtMs = start - 8 * 3_600_000L))
                assertTrue(kernel.runProactiveCycle().isEmpty(), change)
                assertEquals(1, calls)
                assertTrue(dialogue.page(0, 50).items.none { it.proactive != null }, change)
                val gate = kernel.proactiveEngine.restraintGate
                assertEquals(0, gate.statusSnapshot(now).pushesToday, change)
                assertTrue(gate.listSilentDiscoveries().isEmpty(), change)
            } finally { closeKernel(kernel); dir.deleteRecursively() }
        }
    }

    @Test
    fun insightSkipsZeroAndExhaustedBudgetsAndSettlesSilentOrFailedCalls() = runBlocking {
        val dir = Files.createTempDirectory("insight-budget").toFile()
        val t = epochMsAt(2026, 12, 12, 9, 0)
        var calls = 0
        val prompts = mutableListOf<String>()
        val kernel = CloudAgentKernel(dir, insightModel { messages, _ ->
            prompts += messages.last().toText()
            if (++calls == 2) throw java.net.SocketTimeoutException()
            UIMessage.assistant("""{"should_send":false}""").copy(
                usage = TokenUsage(promptTokens = 99, completionTokens = 1, totalTokens = 100),
            )
        }, masterSecretOverride = "insight-budget", clockMs = { t })
        try {
            val gate = kernel.proactiveEngine.restraintGate
            val source = kernel.proactiveInsightCheckinSource
            kernel.memoryStore.upsertMemory("本周五记得查看行程")
            val expired = SyncMemoryDto("expired", scope = "core", kind = "user", content = "过期置顶行程",
                pinned = true, expiresAt = t, createdAtMs = t - 1, updatedAtMs = t - 1)
            kernel.memoryStore.applySyncBatch(
                listOf(MemoryBatchOpDto("expire", expired.uid, op = "upsert", record = expired)), "phone",
            )
            assertTrue(kernel.memoryStore.listMemories(includeArchived = true).any { it.content == expired.content })
            gate.updateConfig(heartbeatIntervalMinutes = 30, heartbeatMaxTokensPerDay = 0, nowEpochMs = t)
            assertTrue(source.pollAll(t).isEmpty())
            assertEquals(0, calls)
            gate.updateConfig(heartbeatMaxTokensPerDay = 60_000, nowEpochMs = t)
            assertTrue(source.pollAll(t + 3_600_000L).isEmpty())
            assertEquals(100, gate.statusSnapshot(t).heartbeatTokensUsedToday)
            assertTrue(prompts.single().contains("本周五记得查看行程"))
            assertFalse(prompts.single().contains(expired.content))
            gate.updateConfig(heartbeatMaxTokensPerDay = 100, nowEpochMs = t)
            assertTrue(source.pollAll(t + 7_200_000L).isEmpty())
            assertEquals(1, calls)
            gate.updateConfig(heartbeatMaxTokensPerDay = 60_000, nowEpochMs = t)
            assertTrue(source.pollAll(t + 10_800_000L).isEmpty())
            assertEquals(2, calls)
            assertTrue(gate.statusSnapshot(t).heartbeatTokensUsedToday > 100)
            assertEquals(0, gate.statusSnapshot(t).heartbeatTokensReservedToday)
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun insightRechecksOnlyRelevantNotificationAfterInference() = runBlocking {
        val now = epochMsAt(2026, 12, 12, 13, 0)
        val id = "a".repeat(64)
        val otherId = "b".repeat(64)
        for (evidence in listOf(id, null)) {
            val dir = Files.createTempDirectory("notice-refresh").toFile()
            val kernel = CloudAgentKernel(dir, insightModel { messages, _ ->
                assertTrue(messages.last().toText().contains(otherId))
                UIMessage.assistant("""{"should_send":true,"category":"cross_source","topic_key":"评审","title":"评审提前","body":"确认一下能不能参加。","impact":"schedule_change","evidence_id":"${evidence.orEmpty()}","action_by_ms":${now + 3_600_000}}""")
            }, masterSecretOverride = "refresh-test", clockMs = { now })
            try {
                val state = kernel.gatewayState
                val pair = state.pairDevice(state.issuePairingTicket(), "android", "phone") as CloudGatewayState.PairResult.Success
                val device = state.findDeviceById(pair.deviceId)!!
                val frame = """{"capturedAtEpochMs":$now,"platform":"android","foregroundState":"active","networkType":"wifi","notificationBatch":[
                    {"id":"$id","packageName":"com.example.calendar","postedAtMs":${now + 2000},"title":"项目评审改期","text":"今天 15 点改至 14 点，请确认"},
                    {"id":"$otherId","packageName":"com.example.other","postedAtMs":${now - 21_599_000},"title":"其他事项","text":""}]}"""
                state.deviceContextStore.putRawJson(device, frame.toByteArray(), now)
                val source = kernel.proactiveInsightCheckinSource
                val signal = source.pollAll(now).single()
                assertTrue(source.evidenceCurrent(signal, now + 5000))
                val result = kernel.proactiveEngine.processSignal(signal, "", null, now + 5000)
                assertEquals(evidence == null, assertIs<ProactiveRunResult.PushedAtL3>(result).restraintVerdict.silentDelivery)
            } finally { closeKernel(kernel); dir.deleteRecursively() }
        }
    }

    @Test
    fun notificationInsightDeliveryUsesEvidenceAndLocalTime() = runBlocking {
        for (mode in listOf("active", "passive", "quiet", "revoked")) {
            val dir = Files.createTempDirectory("notice-insight").toFile()
            val now = epochMsAt(2026, 12, 12, if (mode == "quiet") 23 else 13, 0)
            val id = "a".repeat(64)
            val by = if (mode == "active") now + 3_600_000L else null
            val pushes = CopyOnWriteArrayList<PushMessagePayload>()
            lateinit var revoke: () -> Unit
            val kernel = CloudAgentKernel(dir, insightModel { messages, tools ->
                assertTrue(tools.isEmpty())
                assertTrue(messages.last().toText().contains("项目评审改期"))
                if (mode == "revoked") revoke()
                UIMessage.assistant("""{"should_send":true,"category":"cross_source","topic_key":"评审变更","title":"评审提前了","body":"评审提前一小时，记得确认能否参加。","voiceMessage":"评审提早啦，记得确认一下。","pureVoice":true,"impact":"schedule_change","evidence_id":"$id","action_by_ms":$by}""")
            }, masterSecretOverride = "notice-test", clockMs = { now })
            try {
                val state = kernel.gatewayState
                pairIosWithPush(kernel)
                fun pair(platform: String) = state.pairDevice(state.issuePairingTicket(), platform, platform) as CloudGatewayState.PairResult.Success
                val android = pair("android")
                val harmony = pair("harmony")
                assertEquals(200, state.registerPushToken(state.findDeviceById(harmony.deviceId)!!, "hms-test", "production", "hms").first)
                state.pushSender = PushSender { pushes.add(it); Result.success(Unit) }
                revoke = { state.deviceContextStore.delete(android.deviceId) }
                val frame = """{"capturedAtEpochMs":$now,"platform":"android","foregroundState":"active","networkType":"wifi","notificationBatch":[{"id":"$id","packageName":"com.example.calendar","postedAtMs":$now,"title":"项目评审改期","text":"今天 15 点改至 14 点，请确认"}]}"""
                val device = state.findDeviceById(android.deviceId)!!
                repeat(2) { state.deviceContextStore.putRawJson(device, frame.toByteArray(), now) }
                val results = kernel.runProactiveCycle(now)
                assertTrue(kernel.runProactiveCycle(now + 1_800_000L).isEmpty())
                val events = kernel.orchestrationStore.dialogue.page(after = 0, limit = 100).items.filter { it.proactive != null }
                if (mode == "revoked") {
                    assertTrue(events.isEmpty() && pushes.isEmpty())
                    continue
                }
                val pushed = assertIs<ProactiveRunResult.PushedAtL3>(results.single())
                assertTrue(pushed.l1Delta.includesNotificationContext)
                assertEquals(mode == "quiet", pushed.restraintVerdict.silentNoteOnly)
                assertEquals(mode != "active", events.single().proactive?.silent)
                val voice = events.single().voiceMessage
                if (mode == "active") {
                    assertEquals("评审提早啦，记得确认一下。", voice?.transcript)
                    assertEquals(true, voice?.pureVoice)
                } else {
                    assertNull(voice)
                    assertEquals("评审提前一小时，记得确认能否参加。", events.single().text)
                }
                assertEquals(if (mode == "quiet") "digest" else "normal", events.single().proactive?.urgency)
                assertEquals(when (mode) { "active" -> 2; "quiet" -> 0; else -> 1 }, pushes.size)
                for (push in pushes) {
                    assertEquals("Amber 主动提醒", push.title)
                    assertEquals("点击查看提醒详情", push.body)
                    assertEquals(mode, push.interruptionLevel)
                }
            } finally { closeKernel(kernel); dir.deleteRecursively() }
        }
    }

    private fun pairIosWithPush(
        kernel: CloudAgentKernel,
        name: String = "Owner iPhone",
        pushToken: String = "apns-token-p0-001",
    ): CloudGatewayState.PairResult.Success {
        val paired = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", name) as CloudGatewayState.PairResult.Success
        val device = kernel.gatewayState.findDeviceById(paired.deviceId)!!
        val (status, _) = kernel.gatewayState.registerPushToken(device, pushToken, "production")
        assertEquals(200, status)
        return paired
    }

    @Test
    fun `P0-2 routine meeting zero spam CJK bigram recall template rejection single-line no-memory reminder and 7d dismiss mute`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p02-antispam").toFile()
        val l2Calls = AtomicInteger(0)
        val l2SummaryResponse = AtomicReference(
            """{"noteworthy":true,"urgency":4,"importance":4,"actionable":true,"recommended_channel":"im_direct","summary":"记得带上发布会演示机和翻页笔，提前确认电量。"}"""
        )
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val model = CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_signal>") }) {
                l2Calls.incrementAndGet()
            }
            UIMessage.assistant(l2SummaryResponse.get())
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p02-secret")
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(pulseEnabled = false)
            val ios = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(ios.deviceId)!!
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            // 1. CJK 2-gram tokenization correctly matches Chinese title without whitespace
            val terms = DeviceContextPrepTriggerSource.tokenizeQueryTerms("「一彩预占，12月8日科技园篮球馆」12月手机新品发布会 - 内容彩排")
            assertTrue("发布" in terms && "布会" in terms, "CJK 2-gram 必须拆出 '发布' 与 '布会': $terms")
            assertTrue(DeviceContextPrepTriggerSource.isRelevantMemory("发布会前记得检查演示机和翻页笔", terms))
            assertFalse(DeviceContextPrepTriggerSource.isRelevantMemory("今天中午吃牛肉面", terms))

            // 2. Recurring routine meeting across Day 1 and Day 2 with no agenda/material change -> 0 output, 0 L2 calls
            val day1Now = epochMsAt(2026, 12, 8, 13, 40)
            val day1Start = day1Now + 20 * 60_000L
            val day2Now = epochMsAt(2026, 12, 9, 13, 40)
            val day2Start = day2Now + 20 * 60_000L
            val routineSeries = "abcdef0123456789"
            for ((now, start) in listOf(day1Now to day1Start, day2Now to day2Start)) {
                val payload = """
                    {
                      "capturedAtEpochMs": $now,
                      "ttlSeconds": 86400,
                      "domains": {
                        "calendarUpcoming": {
                          "items": [
                            {"title":"玄戒x 影像专项讨论","startMs":$start,"endMs":${start + 30 * 60_000L},"allDay":false,"routine":true,"seriesKey":"$routineSeries","notesSummary":"例行确认本周进度"}
                          ]
                        }
                      }
                    }
                """.trimIndent()
                assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                    kernel.gatewayState.deviceContextStore.putRawJson(device, payload.toByteArray(), now)
                )
                assertTrue(kernel.runProactiveCycle(nowOverrideMs = now).isEmpty())
            }
            assertEquals(0, l2Calls.get(), "常规周期例会无变化连续两天必须 0 产出、0 L2 调用")

            val revisedAt = day2Now + 60_000L
            val revisedAgenda = """
                {"capturedAtEpochMs":$revisedAt,"ttlSeconds":86400,"domains":{"calendarUpcoming":{"items":[
                    {"title":"玄戒x 影像专项讨论","startMs":$day2Start,"endMs":${day2Start + 30 * 60_000L},"allDay":false,"routine":true,"seriesKey":"$routineSeries","notesSummary":"确认延期的联调窗口"}
                ]}}}
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, revisedAgenda.toByteArray(), revisedAt),
            )
            val revised = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(nowOverrideMs = revisedAt).single())
            assertTrue(revised.card.markdownBody.contains("确认延期的联调窗口"))
            assertEquals(0, l2Calls.get())

            // 3. Non-routine Chinese title WITH memory -> CJK 2-gram recalls memory, calls L2 once, active APNs push with readable title
            kernel.memoryStore.upsertMemory("12月手机新品发布会前记得检查演示机、翻页笔和备用电源")
            val rehearsalNow = epochMsAt(2026, 12, 9, 17, 40)
            val rehearsalStart = rehearsalNow + 20 * 60_000L
            val rehearsalPayload = """
                {
                  "capturedAtEpochMs": $rehearsalNow,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"「一彩预占」12月手机新品发布会 - 内容彩排","startMs":$rehearsalStart,"endMs":${rehearsalStart + 60 * 60_000L},"allDay":false,"routine":false,"location":"科技园篮球馆"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, rehearsalPayload.toByteArray(), rehearsalNow)
            )
            val rehearsalSignals = kernel.deviceContextPrepTriggerSource.pollAll(rehearsalNow)
            val rehearsalSig = assertIs<ProactiveTriggerSignal.UpcomingEventPrepSignal>(rehearsalSignals.single())
            assertEquals(1, rehearsalSig.recalledMemories.size, "中文长标题应通过 CJK 2-gram 召回含发布会记忆")

            val rehearsalCycle = kernel.runProactiveCycle(nowOverrideMs = rehearsalNow)
            val pushedWithMem = assertIs<ProactiveRunResult.PushedAtL3>(rehearsalCycle.single())
            assertEquals(1, l2Calls.get())
            assertFalse(pushedWithMem.restraintVerdict.silentDelivery, "轨道一非例会临近提醒应默认 active 推送")
            assertEquals("active", capturedPushes.last().interruptionLevel)
            assertTrue(capturedPushes.last().title.contains("发布会"))

            // Duplicate poll 2 minutes later -> dropped by prep:v2 14d rolling dedup, 0 extra L2 calls
            val dupCycle = kernel.runProactiveCycle(nowOverrideMs = rehearsalNow + 120_000L)
            assertIs<ProactiveRunResult.DroppedAtL1>(dupCycle.single())
            assertEquals(1, l2Calls.get())

            // 4. Non-routine event WITHOUT memory -> 1-line deterministic light reminder (skipL2=true, 0 L2 calls, no 1/2/3 template)
            val dentistNow = epochMsAt(2026, 12, 10, 14, 40)
            val dentistStart = dentistNow + 20 * 60_000L
            val dentistPayload = """
                {
                  "capturedAtEpochMs": $dentistNow,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"牙科复查预约","startMs":$dentistStart,"endMs":${dentistStart + 45 * 60_000L},"allDay":false,"routine":false,"location":"望京口腔医院"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, dentistPayload.toByteArray(), dentistNow)
            )
            val dentistCycle = kernel.runProactiveCycle(nowOverrideMs = dentistNow)
            val pushedLight = assertIs<ProactiveRunResult.PushedAtL3>(dentistCycle.single())
            assertTrue(pushedLight.l1Delta.skipL2)
            assertEquals(1, l2Calls.get(), "无记忆非例会只发 1 行确定性轻提醒，不调用 L2")
            assertTrue(pushedLight.card.markdownBody.contains("望京口腔医院"))
            assertFalse(pushedLight.card.markdownBody.contains("1. 明确目标"))
            assertFalse(pushedLight.restraintVerdict.silentDelivery)

            // 5. L2 judge deterministically blocks template padding ("1. 明确目标 2. 列出卡点 3. 会后出纪要")
            val templateJudge = CloudProactiveL2Judge(CloudModelClient { _, _ ->
                UIMessage.assistant(
                    """{"noteworthy":true,"urgency":4,"importance":4,"actionable":true,"recommended_channel":"im_direct","summary":"1. 明确目标 2. 列出卡点 3. 会后出纪要"}"""
                )
            })
            val templateScore = templateJudge.evaluate(
                L2EvaluationRequest("sig-tpl", TriggerCategory.EXTERNAL_SENSOR, "prep:event:abc", "会前")
            )
            assertFalse(templateScore.noteworthy, "模板凑数回复必须被强制拦截为 noteworthy=false")

            // 6. Clicking DISMISS ("忽略") on a starred recurring series mutes its topicKey for 7 days
            val starredSeries = "1122334455667788"
            val sDay1 = epochMsAt(2026, 12, 11, 10, 40)
            val sDay2 = epochMsAt(2026, 12, 12, 10, 40)
            val starred1Payload = """
                {
                  "capturedAtEpochMs": $sDay1,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"标星项目同步","startMs":${sDay1 + 20 * 60_000L},"endMs":${sDay1 + 50 * 60_000L},"allDay":false,"routine":true,"important":true,"seriesKey":"$starredSeries"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, starred1Payload.toByteArray(), sDay1)
            )
            val starredPushed = assertIs<ProactiveRunResult.PushedAtL3>(kernel.runProactiveCycle(nowOverrideMs = sDay1).single())
            val fb = kernel.applyProactiveFeedback(
                signalId = starredPushed.l1Delta.signalId,
                action = ProactiveFeedbackAction.DISMISS,
                nowEpochMs = sDay1 + 60_000L,
            )
            assertIs<CloudAgentKernel.ProactiveFeedbackResult.Applied>(fb)
            assertNotNull(fb.mutedUntilEpochMs, "会前主题点忽略必须按 seriesKey 静音 7 天")

            val starred2Payload = """
                {
                  "capturedAtEpochMs": $sDay2,
                  "ttlSeconds": 86400,
                  "domains": {
                    "calendarUpcoming": {
                      "items": [
                        {"title":"标星项目同步","startMs":${sDay2 + 20 * 60_000L},"endMs":${sDay2 + 50 * 60_000L},"allDay":false,"routine":true,"important":true,"seriesKey":"$starredSeries"}
                      ]
                    }
                  }
                }
            """.trimIndent()
            assertIs<DeviceContextSnapshotStore.PutResult.Stored>(
                kernel.gatewayState.deviceContextStore.putRawJson(device, starred2Payload.toByteArray(), sDay2)
            )
            val starred2Suppressed = assertIs<ProactiveRunResult.SuppressedAtGate>(kernel.runProactiveCycle(nowOverrideMs = sDay2).single())
            assertIs<RestraintVerdict.DeferredByBudget>(starred2Suppressed.restraintVerdict)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P0-3 TodoDeadlineTriggerSource extracts Chinese date and eve prep fires once active and honors quiet hours`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p03-todo").toFile()
        val l2Calls = AtomicInteger(0)
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val model = CloudModelClient { messages, _ ->
            if (messages.any { it.toText().contains("<untrusted_signal>") }) {
                l2Calls.incrementAndGet()
            }
            UIMessage.assistant("{}")
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p03-secret")
        try {
            val ios = pairIosWithPush(kernel)
            val device = kernel.gatewayState.findDeviceById(ios.deviceId)!!
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            val merge = kernel.gatewayState.todoSyncStore.mergeBatch(
                device,
                listOf(
                    SyncTodoItem(
                        id = "todo-checkup-1",
                        title = "12月13日（周日）京东门诊体检",
                        notes = "前一晚 22:00 后禁食禁水；带身份证和医保卡",
                        status = "open",
                        dueAtMs = null,
                        updatedAtMs = epochMsAt(2026, 12, 8, 10, 0),
                    ),
                    SyncTodoItem(
                        id = "todo-done-1",
                        title = "12月13日已完成事项",
                        status = "done",
                        updatedAtMs = epochMsAt(2026, 12, 8, 10, 0),
                    ),
                ),
            )
            assertIs<TodoSyncStore.BatchOutcome.Merged>(merge)

            // More than 48h ahead (Dec 10 10:00) -> 0 signals
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 10, 10, 0)).isEmpty())

            // Quiet hours inside 48h window (Dec 12 01:00) -> 0 signals
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 12, 1, 0)).isEmpty())

            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 12, 20, 59)).isEmpty())
            // The 22:00 prep starts the night before. Remind at 21:00, and retry inside the window after a budget deferral.
            val triggerNow = epochMsAt(2026, 12, 12, 21, 0)
            val gate = kernel.proactiveEngine.restraintGate
            gate.updateConfig(dailyMaxPushes = 1, nowEpochMs = triggerNow)
            assertIs<RestraintVerdict.AllowedToPush>(gate.evaluateAndConsume(
                topicKey = "test:earlier-reminder", summary = "另一条提醒", score = 20, noteworthy = true, nowEpochMs = triggerNow,
            ))
            val deferred = assertIs<ProactiveRunResult.SuppressedAtGate>(kernel.runProactiveCycle(nowOverrideMs = triggerNow).single())
            assertIs<RestraintVerdict.DeferredByBudget>(deferred.restraintVerdict)
            assertTrue(capturedPushes.isEmpty())
            gate.updateConfig(dailyMaxPushes = 5, nowEpochMs = triggerNow)
            val cycle1 = kernel.runProactiveCycle(nowOverrideMs = triggerNow)
            val pushed = assertIs<ProactiveRunResult.PushedAtL3>(cycle1.single())
            assertEquals(0, l2Calls.get(), "Todo 临期提醒走轨道一确定性链路，0 L2 调用")
            assertEquals(0, kernel.proactiveEngine.metrics().l2ModelCallCount, "ProactiveEngine L2 调用计数必须为 0")
            assertEquals("todo:due:todo-checkup-1:2026-12-13", pushed.l1Delta.topicKey)
            assertFalse(pushed.restraintVerdict.silentDelivery, "Todo 临期提醒必须默认 active 推送")
            assertTrue(pushed.card.markdownBody.contains("前一晚 22:00 后禁食禁水"))
            assertEquals(1, capturedPushes.size)

            assertIs<TodoSyncStore.BatchOutcome.Merged>(kernel.gatewayState.todoSyncStore.mergeBatch(device, listOf(
                SyncTodoItem(id = "todo-evening", title = "12月15日交稿", notes = "18:00截止", status = "open", updatedAtMs = triggerNow),
            )))
            assertTrue(kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 13, 17, 59)).none())
            val evening = assertIs<ProactiveTriggerSignal.TodoDeadlineSignal>(
                kernel.todoDeadlineTriggerSource.pollAll(epochMsAt(2026, 12, 13, 18, 0)).single(),
            )
            assertEquals(epochMsAt(2026, 12, 15, 18, 0), evening.dueAtMs)
            assertEquals("active", capturedPushes.single().interruptionLevel)
            assertTrue(capturedPushes.single().title.contains("京东门诊体检"))

            // Subsequent cycle -> deduplicated at L1, never repeats
            val cycle2 = kernel.runProactiveCycle(nowOverrideMs = triggerNow + 10 * 60_000L)
            assertIs<ProactiveRunResult.DroppedAtL1>(cycle2.single())
            assertEquals(1, capturedPushes.size)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `P0-4 P0-5 P0-6 followups route insight 4D gate caps cooldown pushHidePreview and heartbeat no_due_loop observability`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-p04-insight").toFile()
        val modelCalls = AtomicInteger(0)
        val modelReply = AtomicReference(
            """{"should_send":true,"category":"unclosed_followup","topic_key":"体检禁食提醒","title":"明儿体检别忘禁食","body":"明早要去京东门诊体检啦，今晚十点后别再吃喝，身份证顺手装包里。","followup_id":"fu_checkup_1"}"""
        )
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val nowRef = AtomicReference(epochMsAt(2026, 12, 12, 10, 0))
        val model = insightModel { _, tools ->
            assertTrue(tools.isEmpty(), "洞察留言模型调用不得携带外部工具")
            modelCalls.incrementAndGet()
            UIMessage.assistant(modelReply.get())
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "p04-secret", clockMs = { nowRef.get() })
        try {
            val ios = pairIosWithPush(kernel)
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }
            kernel.proactiveEngine.restraintGate.updateConfig(
                heartbeatIntervalMinutes = 30,
                nowEpochMs = nowRef.get(),
            )

            // 1. POST /v2/proactive/followups enforces auth + stores bounded candidates; PATCH pushHidePreview persists
            testApplication {
                application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }

                assertEquals(401, client.post("/v2/proactive/followups") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"candidates":[]}""")
                }.status.value)

                val beyondTtl = nowRef.get() + 31L * 86_400_000L
                assertEquals(400, client.post("/v2/proactive/followups") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"candidates":[{"id":"too-far","subject":"确认时间","windowStartMs":$beyondTtl,"windowEndMs":$beyondTtl,"expiresAtMs":$beyondTtl}]}""")
                }.status.value)

                val winStart = epochMsAt(2026, 12, 12, 9, 0)
                val winEnd = epochMsAt(2026, 12, 12, 22, 0)
                val uploadRes = client.post("/v2/proactive/followups") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody(
                        """
                        {
                          "candidates": [
                            {
                              "id": "fu_checkup_1",
                              "kind": "care_checkin",
                              "subject": "12月13日京东门诊体检",
                              "contextHint": "前一晚22点后禁食禁水，带身份证",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd,
                              "needsWebCheck": false,
                              "sourceEpisodeId": "ep_001"
                            },
                            {
                              "id": "fu_trip_2",
                              "kind": "commitment",
                              "subject": "下周出差机票确认",
                              "contextHint": "需要确认周二早班机时间",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd
                            },
                            {
                              "id": "fu_extra_3",
                              "kind": "care_checkin",
                              "subject": "补充第三条线索",
                              "contextHint": "测试单日 2 条上限",
                              "windowStartMs": $winStart,
                              "windowEndMs": $winEnd
                            }
                          ]
                        }
                        """.trimIndent()
                    )
                }
                assertEquals(200, uploadRes.status.value)
                val uploadJson = json.parseToJsonElement(uploadRes.bodyAsText()).jsonObject
                assertEquals(true, uploadJson["ok"]!!.jsonPrimitive.boolean)
                assertEquals(3, uploadJson["accepted"]!!.jsonPrimitive.int)

                val listRes = client.get("/v2/proactive/followups") { bearerAuth(ios.token) }
                assertEquals(200, listRes.status.value)
                assertEquals(3, json.parseToJsonElement(listRes.bodyAsText()).jsonObject["candidates"]!!.jsonArray.size)
                assertEquals(3, ProactiveFollowupStore(dir.resolve("proactive")).listDue(nowRef.get()).size)

                // Toggle pushHidePreview via PATCH /v2/proactive/restraint
                val patchHide = client.patch("/v2/proactive/restraint") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"pushHidePreview":true}""")
                }
                assertEquals(200, patchHide.status.value)
                assertEquals(true, json.parseToJsonElement(patchHide.bodyAsText()).jsonObject["restraint"]!!.jsonObject["pushHidePreview"]!!.jsonPrimitive.boolean)

                // Reset back to false for readable title verification first
                assertEquals(200, client.patch("/v2/proactive/restraint") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"pushHidePreview":false}""")
                }.status.value)
            }

            // 3. Banned template phrase ("我注意到...") -> dropped silently
            modelReply.set("""{"should_send":true,"category":"timely_care","topic_key":"模板测试","title":"温馨提醒","body":"我注意到您明天有体检，希望对你有帮助。"}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(epochMsAt(2026, 12, 12, 9, 0)).isEmpty())
            assertEquals(1, modelCalls.get())

            // 4. should_send=false -> silent leave blank (after 30m heartbeat interval)
            modelReply.set("""{"should_send":false,"category":"timely_care","topic_key":"","title":"","body":""}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(epochMsAt(2026, 12, 12, 9, 30)).isEmpty())
            assertEquals(2, modelCalls.get())

            // 5. Valid natural insight #1 at 10:00 -> pushed, sourceLabel="洞察留言", followup consumed
            modelReply.set("""{"should_send":true,"category":"unclosed_followup","topic_key":"体检禁食提醒","title":"明儿体检别忘禁食","body":"明早要去京东门诊体检啦，今晚十点后别再吃喝，身份证顺手装包里。","followup_id":"fu_checkup_1"}""")
            val t1 = epochMsAt(2026, 12, 12, 10, 0)
            nowRef.set(t1)
            val res1 = kernel.runProactiveCycle(nowOverrideMs = t1)
            val pushed1 = assertIs<ProactiveRunResult.PushedAtL3>(res1.single())
            assertEquals("明儿体检别忘禁食", pushed1.card.title)
            val stored1 = assertNotNull(kernel.orchestrationStore.dialogue.findEvent("proactive:${pushed1.l1Delta.signalId}"))
            assertEquals("洞察留言", stored1.proactive?.sourceLabel)
            assertFalse(kernel.proactiveFollowupStore.listDue(t1).any { it.id == "fu_checkup_1" }, "已消费的 followup 必须标记 consumed")

            // 6. Within 3h cooldown (11:30, +1.5h) -> 0 output, 0 additional model calls
            val callsAfterFirst = modelCalls.get()
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(t1 + 90 * 60_000L).isEmpty())
            assertEquals(callsAfterFirst, modelCalls.get(), "3 小时冷却期内不得调用模型或发射第二条洞察")

            // 7. After 3h cooldown (13:30) with pushHidePreview=true -> insight #2 pushes with generic lockscreen fallback
            kernel.proactiveEngine.restraintGate.updateConfig(pushHidePreview = true, nowEpochMs = t1 + 210 * 60_000L)
            modelReply.set("""{"should_send":true,"category":"cross_source","topic_key":"出差机票确认","title":"周二航班早点定","body":"下周二早班机时间还没落定，趁今天有空顺手确认下舱位。","followup_id":"fu_trip_2"}""")
            val t2 = t1 + 210 * 60_000L
            nowRef.set(t2)
            val res2 = kernel.runProactiveCycle(nowOverrideMs = t2)
            assertIs<ProactiveRunResult.PushedAtL3>(res2.single())
            assertEquals("Amber 主动提醒", capturedPushes.last().title)
            assertEquals("点击查看提醒详情", capturedPushes.last().body)

            // 8. After 2 insights today, even +4h later (17:30) -> blocked by <= 2/day cap with 0 model calls!
            val callsAfterSecond = modelCalls.get()
            modelReply.set("""{"should_send":true,"category":"timely_care","topic_key":"第三条洞察","title":"第三条","body":"不应触发。"}""")
            assertTrue(kernel.proactiveInsightCheckinSource.pollAll(t2 + 4 * 3_600_000L).isEmpty())
            assertEquals(callsAfterSecond, modelCalls.get(), "达到每日 2 条洞察上限后不得再调用模型")

            // 9. P0-6: HeartbeatDigOrchestrator updates heartbeatLastCheckAtMs & heartbeatLastOutcome even on no_due_loop (0 digs consumed)
            val hbCheckAt = t2 + 4 * 3_600_000L
            val hbOutcome = assertIs<HeartbeatTickOutcome.Skipped>(kernel.runHeartbeatDigTick(hbCheckAt))
            assertEquals("no_due_loop", hbOutcome.reason)
            val gateSnap = kernel.proactiveEngine.restraintGate.statusSnapshot(hbCheckAt)
            assertEquals(hbCheckAt, gateSnap.heartbeatLastCheckAtMs, "即使 no_due_loop 也必须更新 heartbeatLastCheckAtMs")
            assertEquals("no_due_loop", gateSnap.heartbeatLastOutcome)
            assertEquals(0, gateSnap.heartbeatDigsToday, "no_due_loop 不得消耗 dig 额度")

            // 10. P0-6: SLF4J provider is active (not NOP) and CommitmentExtractor errors persist to diagnostic_events
            val slf4jProvider = org.slf4j.LoggerFactory.getILoggerFactory()::class.java.name
            assertFalse(slf4jProvider.contains("NOPLoggerFactory"), "cloud-daemon 必须绑定真实 SLF4J provider，实际: $slf4jProvider")
            val brokenDir = Files.createTempDirectory("proactive-p06-diag").toFile()
            val brokenKernel = CloudAgentKernel(
                dataDir = brokenDir,
                modelClient = CloudModelClient { _, _ -> error("simulated_upstream_503") },
                masterSecretOverride = "p06-secret",
                clockMs = { hbCheckAt },
            )
            try {
                val conv = app.amber.core.model.Conversation(
                    id = app.amber.cloud.channel.PRIMARY_CONVERSATION_ID,
                    assistantId = app.amber.core.model.DEFAULT_ASSISTANT_ID,
                    title = "主时间线",
                    messageNodes = emptyList(),
                )
                brokenKernel.conversationStorage.saveConversation(conv)
                assertTrue(
                    brokenKernel.commitmentExtractor.enqueue(
                        conversationId = app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                        userText = "明天上午10点提醒我交周报",
                        assistantText = "好的，我记下了",
                    )
                )
                brokenKernel.commitmentExtractor.awaitIdle()
                val diagEvents = brokenKernel.orchestrationStore.listSqliteDiagnosticEvents(
                    app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                    limit = 50,
                )
                assertTrue(
                    diagEvents.any { it.kind == "commitment_extractor_error" && it.detail.contains("IllegalStateException") },
                    "CommitmentExtractor 异常必须写入 diagnostic_events，实际: $diagEvents",
                )
                assertFalse(diagEvents.any { it.detail.contains("simulated_upstream_503") })
            } finally {
                closeKernel(brokenKernel)
                brokenDir.deleteRecursively()
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `insight checkin injects recent history with hidden tags and blocks paraphrased duplicates`(): Unit = runBlocking {
        val dir = Files.createTempDirectory("proactive-insight-dedup").toFile()
        val t1 = epochMsAt(2026, 12, 8, 8, 30)
        val nowRef = AtomicReference(t1)
        val capturedPrompts = mutableListOf<String>()
        val modelReply = AtomicReference(
            """{"should_send":true,"category":"cross_source","topic_key":"彩排与体检提醒A","topic_tags":["彩排","体检","13号"],"title":"彩排连轴，周日还得体检","body":"宝宝，今黑儿18点内容彩排，明晚全流程再来一遍，这周是连轴转咧。可甭忘了周日13号京东门诊体检。","followup_id":null}"""
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = insightModel { messages, _ ->
                capturedPrompts.add(messages.joinToString("\n") { it.toText() })
                UIMessage.assistant(modelReply.get())
            },
            masterSecretOverride = "dedup-secret",
            clockMs = { nowRef.get() },
        )
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(
                heartbeatIntervalMinutes = 30,
                nowEpochMs = t1,
            )
            val upsertRes = kernel.proactiveFollowupStore.upsertBatch(
                sourceDeviceId = "ios-1",
                incoming = listOf(
                    ProactiveFollowupCandidate(
                        id = "fu_rehearsal_1",
                        kind = ProactiveFollowupCandidate.KIND_CARE_CHECKIN,
                        subject = "13号京东门诊体检",
                        contextHint = "周日早上空腹，这周还要连续彩排",
                        windowStartMs = t1 - 3_600_000L,
                        windowEndMs = t1 + 72L * 3_600_000L,
                    )
                ),
                nowMs = t1,
            )
            assertIs<ProactiveFollowupStore.UpsertResult.Accepted>(upsertRes)

            // 1. First insight at 08:30 pushes normally
            val res1 = kernel.runProactiveCycle(nowOverrideMs = t1)
            val pushed1 = assertIs<ProactiveRunResult.PushedAtL3>(res1.single())
            assertEquals("彩排连轴，周日还得体检", pushed1.card.title)

            // 2. 3.5 hours later (12:00): LLM paraphrases the same rehearsal + checkup topic with a brand-new topic_key
            val t2 = t1 + 210 * 60_000L
            nowRef.set(t2)
            modelReply.set(
                """{"should_send":true,"category":"timely_care","topic_key":"彩排连轴别硬扛B","topic_tags":["内容彩排","空腹体检"],"title":"彩排连轴，甭硬扛","body":"宝宝，今晚内容彩排、明早关键一夜、明晚全流程，三场连轴转。嗓子腿都省着点用，别硬扛。13号还得空腹体检呢。","followup_id":null}"""
            )
            val signals2 = kernel.proactiveInsightCheckinSource.pollAll(t2)
            assertTrue(signals2.isEmpty(), "同一批彩排+13号体检换个措辞和 topic_key 后必须被隐形标签与正文去重拦下")
            val lastPrompt = capturedPrompts.last()
            assertTrue(lastPrompt.contains("近期已发过的洞察留言"), "Prompt 必须向模型展示近期已发过的洞察记录")
            assertTrue(lastPrompt.contains("彩排连轴，周日还得体检"), "Prompt 必须包含刚发过的洞察标题")
            assertTrue(lastPrompt.contains("彩排") && lastPrompt.contains("体检"), "Prompt 必须包含隐形标签锚点")

            // 3. Even if LLM outputs empty topic_tags, pure unit check verifies content + prefix + anchor dedup still catches it
            val sentRecord = ProactiveInsightCheckinSource.RecentSentInsight(
                topicHash = "h1",
                title = "彩排连轴，周日还得体检",
                bodyExcerpt = "宝宝，今黑儿18点内容彩排，明晚全流程再来一遍，这周是连轴转咧。可甭忘了周日13号京东门诊体检。",
                tags = listOf("彩排", "体检", "13号"),
                sentAtMs = t1,
            )
            assertTrue(
                ProactiveInsightCheckinSource.isNearDuplicateInsight(
                    candidateTitle = "彩排连轴，甭硬扛",
                    candidateBody = "宝宝，今晚内容彩排、明早关键一夜、明晚全流程，三场连轴转。嗓子腿都省着点用，别硬扛。13号还得空腹。",
                    candidateTags = emptyList(),
                    existing = sentRecord,
                )
            )

            // 4. Genuine unrelated topic passes cleanly (no false positive)
            assertFalse(
                ProactiveInsightCheckinSource.isNearDuplicateInsight(
                    candidateTitle = "周二航班早点定",
                    candidateBody = "下周二早班机时间还没落定，趁今天有空顺手确认下舱位。",
                    candidateTags = listOf("航班", "出差"),
                    existing = sentRecord,
                )
            )
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `cross-day entity dedup blocks 13th checkup re-angles across 7d window without blocking distinct same-day topics`(): Unit = runBlocking {
        // 1. extractHiddenTags captures day anchor, salient event entities, date-adjacent entities, and recentMemories phrases
        val extracted1 = ProactiveInsightCheckinSource.extractHiddenTags(
            llmTags = emptyList(),
            rawTopic = "今晚连轴提醒",
            title = "今晚连轴，13号体检别耽误",
            body = "宝宝，今儿个18点彩排、19点还有影像专项，两场连着下来，怕是要熬到后半夜。恁那犯困乏力也得顾着点。",
            referenceTitles = listOf("12月13日周日京东门诊体检，前一晚22点后禁食禁水，最近下午犯困乏力在吃苏糖酸镁"),
        )
        assertTrue("13号" in extracted1, "必须提取日期锚点 13号: $extracted1")
        assertTrue("体检" in extracted1 && "彩排" in extracted1, "必须提取核心事件词 体检/彩排: $extracted1")
        assertTrue(extracted1.any { it.contains("犯困乏力") }, "必须从 recentMemories 提取共现核心词 犯困乏力: $extracted1")

        // 2. Real-device leak: 2 days ago (rehearsal + 13号体检) vs today (13号体检 + fasting/ID/magnesium), even with empty tags
        val twoDaysAgo = ProactiveInsightCheckinSource.RecentSentInsight(
            topicHash = "h_rehearsal_checkup",
            title = "今晚连轴，13号体检别耽误",
            bodyExcerpt = "宝宝，今儿个18点彩排、19点还有影像专项，两场连着下来，怕是要熬到后半夜。恁那犯困乏力、心里容易发急也得顾着点。",
            tags = listOf("13号"),
            sentAtMs = epochMsAt(2026, 12, 9, 10, 0),
        )
        assertTrue(
            ProactiveInsightCheckinSource.isNearDuplicateInsight(
                candidateTitle = "13号体检，有两样甭忘",
                candidateBody = "宝宝，13号周日京东门诊体检，就剩两天了。头天晚上22点往后甭吃东西喝水，身份证得揣上。见着医生把下午犯困乏力、心里容易发急、在吃苏糖酸镁这几样都摆出来，别漏。",
                candidateTags = emptyList(),
                existing = twoDaysAgo,
            ),
            "同为 13号体检 换角度提醒（即便 LLM 未返回 tags）必须判为近重复拦截",
        )

        // 3. Real-device leak: weekday anchor (周日还得体检) vs date+weekday (13号周日京东门诊体检)
        val weekdayCheckup = ProactiveInsightCheckinSource.RecentSentInsight(
            topicHash = "h_sunday_checkup",
            title = "彩排连轴，周日还得体检",
            bodyExcerpt = "宝宝，今黑儿18点内容彩排，明晚全流程再来一遍，这周是连轴转咧。",
            tags = emptyList(),
            sentAtMs = epochMsAt(2026, 12, 8, 9, 0),
        )
        assertTrue(
            ProactiveInsightCheckinSource.isNearDuplicateInsight(
                candidateTitle = "13号体检，有两样甭忘",
                candidateBody = "宝宝，13号周日京东门诊体检，就剩两天了。头天晚上22点往后甭吃东西喝水，身份证得揣上。",
                candidateTags = emptyList(),
                existing = weekdayCheckup,
            ),
            "共享周日锚点与体检实体词必须判为近重复拦截",
        )

        // 4. Genuine substantive change (reschedule/cancel) is NOT blocked
        assertFalse(
            ProactiveInsightCheckinSource.isNearDuplicateInsight(
                candidateTitle = "13号体检改期通知",
                candidateBody = "刚确认13号京东门诊体检改期到下周三上午了，明晚不用空腹，可以正常吃晚饭。",
                candidateTags = listOf("13号", "体检"),
                existing = twoDaysAgo,
            ),
            "明确改期/取消等实质变化不得被拦截",
        )

        // 5. Distinct topics on the SAME day (13号项目会 vs 13号妈妈生日礼物) must NOT false-positive
        val sameDayMeeting = ProactiveInsightCheckinSource.RecentSentInsight(
            topicHash = "h_day13_meeting",
            title = "13号下午开项目会",
            bodyExcerpt = "下午两点产品方案评审，记得把最新原型图和排期表带进会议室。",
            tags = listOf("13号"),
            sentAtMs = epochMsAt(2026, 12, 10, 10, 0),
        )
        assertFalse(
            ProactiveInsightCheckinSource.isNearDuplicateInsight(
                candidateTitle = "13号晚上给妈妈买生日礼物",
                candidateBody = "下班顺路去商场挑条羊绒围巾，别耽误周末回家送。",
                candidateTags = listOf("13号"),
                existing = sameDayMeeting,
            ),
            "同一天但不同主题（13号开项目会 vs 13号给妈妈买生日礼物）不得误杀",
        )
        assertFalse(
            ProactiveInsightCheckinSource.isNearDuplicateInsight(
                candidateTitle = "13号晚上给妈妈买生日礼物",
                candidateBody = "下班顺路去商场挑条羊绒围巾，别耽误周末回家送。",
                candidateTags = emptyList(),
                existing = sameDayMeeting.copy(tags = emptyList()),
            ),
            "同一天不同主题且无 tags 时同样不得误杀",
        )

        // 6. End-to-end 4-day span (> 72h, < 7d): prompt history still includes Day-1 insight and blocks Day-5 re-angle
        val dir = Files.createTempDirectory("proactive-insight-7d-dedup").toFile()
        val day1 = epochMsAt(2026, 12, 7, 10, 0)
        val day5 = epochMsAt(2026, 12, 11, 10, 0) // 4 days later (> 72h, inside 7d)
        val nowRef = AtomicReference(day1)
        val capturedPrompts = mutableListOf<String>()
        val modelReply = AtomicReference(
            """{"should_send":true,"category":"cross_source","topic_key":"今晚连轴别耽误体检","topic_tags":["13号"],"title":"今晚连轴，13号体检别耽误","body":"宝宝，今儿个18点彩排、19点还有影像专项，两场连着下来，怕是要熬到后半夜。恁那犯困乏力也得顾着点。","followup_id":null}"""
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = insightModel { messages, _ ->
                capturedPrompts.add(messages.joinToString("\n") { it.toText() })
                UIMessage.assistant(modelReply.get())
            },
            masterSecretOverride = "dedup-7d-secret",
            clockMs = { nowRef.get() },
        )
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(
                heartbeatIntervalMinutes = 30,
                nowEpochMs = day1,
            )
            kernel.memoryStore.upsertMemory("12月13日周日京东门诊体检，头天晚上22点后禁食禁水，最近下午犯困乏力在吃苏糖酸镁")

            val res1 = kernel.runProactiveCycle(nowOverrideMs = day1)
            assertIs<ProactiveRunResult.PushedAtL3>(res1.single())

            // 4 days later (> 72h): LLM sees the 4-day-old checkup insight in prompt history, and even if it tries again, dedup blocks it
            nowRef.set(day5)
            modelReply.set(
                """{"should_send":true,"category":"unclosed_followup","topic_key":"体检空腹和身份证提醒","topic_tags":[],"title":"13号体检，有两样甭忘","body":"宝宝，13号周日京东门诊体检，就剩两天了。头天晚上22点往后甭吃东西喝水，身份证得揣上。见着医生把下午犯困乏力、心里容易发急、在吃苏糖酸镁这几样都摆出来，别漏。","followup_id":null}"""
            )
            val signalsDay5 = kernel.proactiveInsightCheckinSource.pollAll(day5)
            assertTrue(signalsDay5.isEmpty(), "4 天后对同一场 13号体检 换角度提醒必须被拦下")
            val day5Prompt = capturedPrompts.last()
            assertTrue(day5Prompt.contains("今晚连轴，13号体检别耽误"), "7 天历史窗口必须把 4 天前的洞察注入 prompt")
            assertTrue(day5Prompt.contains("体检"), "7 天历史记录必须携带自动提取的 体检 隐形标签")
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}

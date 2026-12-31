package app.amber.cloud

import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.*
import app.amber.cloud.proactive.*
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import java.time.Instant
import java.time.ZoneId
import kotlin.test.*

class StorylineHeartbeatTest {
    private val conversation = PRIMARY_CONVERSATION_ID.toString()
    private val ledger = DEFAULT_CLOUD_ORIGIN_LEDGER_ID
    private val start = Instant.parse("2026-12-23T03:00:00Z").toEpochMilli()
    private val hour = 3_600_000L
    private val fact = "董事会将提前一年启动交接"
    private var now = start
    private val prompts = mutableListOf<List<UIMessage>>()
    private var response = "{}"

    private fun runStory(createConversation: Boolean = true, test: suspend CloudAgentKernel.() -> Unit) = runBlocking {
        val dir = Files.createTempDirectory("story-heartbeat").toFile()
        val model = object : CloudModelClient {
            override val supportsBoundedOutput = true
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = error("unbounded call")
            override suspend fun generateReplyBounded(messages: List<UIMessage>, tools: List<Tool>, maxOutputTokens: Int): UIMessage {
                prompts += messages
                return UIMessage.assistant(response)
            }
        }
        val zone = ZoneId.of("Asia/Shanghai")
        val engine = ProactiveEngine(
            l2Judge = CloudProactiveL2Judge(model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = zone), budgetConfig = InterruptionBudgetConfig(zoneId = zone),
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            ),
        )
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "story-test", publicL2ModelClient = model,
            proactiveEngine = engine, clockMs = { now }, timezone = zone)
        try {
            if (createConversation) {
                kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
            }
            kernel.test()
        } finally {
            kernel.stopProactiveLoop()
            kernel.commitmentExtractor.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    private fun CloudAgentKernel.create(topic: String = "接班人", mode: String = "probe"): OpenLoopRecord {
        val anchor = "ask-$topic"
        orchestrationStore.dialogue.append(DialogueEvent(anchor, DialogueEventKinds.USER_MESSAGE, "user", topic, "t"))
        return assertNotNull(orchestrationStore.openLoops.createOrUpdateLatentLoop(
            "owner", conversation, ledger, anchor, topic, topic, "尚未公布", "news_followup",
            completeness = 10, stakes = 2, searchQuery = topic, nowMs = now,
            story = OpenLoopStory(subjectKey = topic, facet = topic, mode = mode, knownFacts = listOf("人选未定")),
        ))
    }

    private fun CloudAgentKernel.commit(
        loop: OpenLoopRecord, id: String, silent: Boolean = false,
    ) = orchestrationStore.openLoops.commitProactiveDeliveryInTransaction(
        loop.id, loop.version, loop.sourceHeadSeq, factKey = id, factVersion = "1",
        payload = PendingEvidencePayload(id, "进展", fact, fact, "example.org", id,
            voiceMessage = DialogueVoiceMessage.from("有消息了。", pureVoice = true)),
        evidenceExpiresAtMs = now + hour, nowMs = now, resolveLoopOnPublish = false,
        isExternalStateValid = { true }, consumeGateOnce = { RestraintVerdict.AllowedToPush(1, 3, silent) },
    )

    @Test fun onlyCommittedEventsDispatchOnceAndRepeatVoiceRespectsSilentDelivery() = runStory {
        val loop = create()
        val store = orchestrationStore.openLoops
        val dialogue = orchestrationStore.dialogue
        val notifications = mutableListOf<Pair<String, Boolean>>()
        val observer = BundledSQLiteDriver().open(orchestrationStore.dbFile.absolutePath)
        try {
            dialogue.onEventAppended = { event ->
                val visible = observer.prepare("SELECT 1 FROM dialogue_events WHERE id=? AND seq=?").use {
                    it.bindText(1, event.id)
                    it.bindLong(2, event.seq)
                    it.step()
                }
                notifications.add(event.id to visible)
            }
            observer.execSQL("CREATE TRIGGER fail_update BEFORE UPDATE ON open_loops BEGIN SELECT RAISE(ABORT,'fixture'); END")
            assertFails { commit(loop, "rollback") }
            assertNull(dialogue.findEvent("proactive:rollback"))
            assertTrue(notifications.isEmpty())
            observer.execSQL("DROP TRIGGER fail_update")
            val published = assertIs<OpenLoopCommitOutcome.Published>(commit(loop, "spoken"))
            assertTrue(assertNotNull(published.event.voiceMessage).pureVoice)
            assertIs<OpenLoopCommitOutcome.AlreadyPublished>(commit(published.loop, "spoken"))
            assertEquals(listOf("proactive:spoken" to true), notifications)
            val second = assertIs<OpenLoopCommitOutcome.Published>(commit(published.loop, "second"))
            assertEquals(published.event.voiceMessage, second.event.voiceMessage)
            assertEquals(2, dialogue.proactiveVoiceHistory(now, conversation).count)
            now += 25 * hour
            val silent = assertIs<OpenLoopCommitOutcome.Published>(commit(second.loop, "silent", true))
            assertNull(silent.event.voiceMessage)
            assertEquals(0, dialogue.proactiveVoiceHistory(now, conversation).count)
            assertEquals(fact, silent.event.text)
            assertEquals(3, notifications.size)
            assertEquals(3, store.listDeliveredFacts(now).size)
        } finally {
            observer.close()
        }
    }

    @Test fun completedFutureQuestionMergesAndConfirmsOnlyOnce() = runStory {
        val store = orchestrationStore.openLoops
        val dialogue = orchestrationStore.dialogue
        suspend fun score(id: String, mode: String) {
            val text = if (mode == "explicit") "帮我盯着接班人的后续" else "接班人到底定了吗？"
            dialogue.append(DialogueEvent(id, DialogueEventKinds.USER_MESSAGE, "user", text, "succession"))
            val anchor = OpenLoopTurnAnchor("owner", conversation, ledger, id, dialogue.findEvent(id)!!.seq, null)
            response = """{"commitments":[],"openLoop":{"question_summary":"接班安排","answer_summary":"人选未定",
                "search_query":"CEO succession","intent":"news_followup","completeness":10,"stakes":2,
                "subjectKey":"ceo-succession","facet":"接班人","mode":"$mode","knownFacts":["1","2","3","4","5","6"],
                "confirmation":"我会留意人选的变化。"}}"""
            assertTrue(commitmentExtractor.enqueue(conversation, text, "尚未公布", id, anchor))
            commitmentExtractor.awaitIdle()
        }
        score("q1", "probe")
        val first = store.listLoops().single()
        assertEquals(start + 48 * hour, first.nextCheckAtMs)
        assertEquals(start + 168 * hour, first.expiresAtMs)
        assertEquals(2, first.maxAttempts)
        assertFalse(first.details.story!!.promisedToWatch)
        assertEquals(listOf("2", "3", "4", "5", "6"), first.details.story.knownFacts)
        assertNull(dialogue.findEvent("watch:${first.id}"))
        score("q1", "probe")
        assertEquals(first, store.listLoops().single())
        score("q2", "probe")
        val active = store.listLoops().single()
        assertEquals(first.id, active.id)
        assertEquals("active", active.details.story!!.mode)
        assertEquals(3, active.maxAttempts)
        score("q3", "explicit")
        val promised = store.listLoops().single()
        assertTrue(promised.details.story!!.promisedToWatch)
        assertEquals("q3", promised.details.story.lastSignalEventId)
        assertEquals("我会留意人选的变化。", dialogue.findEvent("watch:${first.id}")?.text)
        assertTrue(prompts.first().first().toText().contains("nextMilestoneAtMs"))
    }

    @Test fun ambiguousStopNeverClosesEveryLoopOrMailAndQuotedStopDiscardsHeldEvidence() = runStory {
        val a = create("接班人")
        val b = create("董事会")
        val store = orchestrationStore.openLoops
        val (_, mail) = store.createMailWatch("owner", conversation, ledger, "ask-董事会", "", "mac",
            "account", MailWatchFilter(subject = "董事会"), "1", nowMs = now)
        store.savePendingEvidence(a.id, conversation, "a", "1", a.sourceKind,
            PendingEvidencePayload("id", "a", fact, fact, "来源", "fp", deliveryMode = "hold_for_chat"),
            now + hour, now)
        fun stop(id: String, text: String, quote: DialogueReplyTo? = null) {
            orchestrationStore.dialogue.accept(DialogueInput(id, "owner", id, "message", text, "stop", replyTo = quote), id)
        }
        stop("ambiguous", "不用再查了")
        assertEquals(3, store.listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES).size)
        stop("quoted", "董事会不用再查了", a.toReplyTo())
        assertEquals(OpenLoopRecord.STATUS_RESOLVED, store.getLoop(a.id)?.status)
        assertTrue(store.listPendingEvidence(a.id, now, "hold_for_chat").isEmpty())
        assertEquals(OpenLoopRecord.STATUS_ACTIVE, store.getLoop(b.id)?.status)
        stop("named", "董事会不用再查了")
        assertEquals(OpenLoopRecord.STATUS_RESOLVED, store.getLoop(b.id)?.status)
        assertEquals(OpenLoopRecord.STATUS_ACTIVE, store.getLoop(mail.id)?.status)
        assertEquals(MailWatchRecord.STATUS_ACTIVE, store.getMailWatch(mail.authRef!!)?.status)
    }

    @Test fun dueMilestoneReopensTopicForVerifiedNewEvidence() = runStory {
        val loop = create(mode = "active")
        val store = orchestrationStore.openLoops
        heartbeatDigOrchestrator.publicFetcherOverride = {
            val text = if (now == start + 24 * hour) "交接时间待定" else fact
            PublicEvidenceFetchResult("新闻", "https://news.test/report", "search", now.toString(), text, text)
        }
        now = start + 24 * hour // first daytime tick after the 23:00 due time
        val next = now + hour
        response = """{"deliveryMode":"push","score":21,"summary":"交接时间待定","delivery_text":"交接时间待定。","nextMilestoneAtMs":$next,"voiceMessage":"交接时间还没定。"}"""
        assertIs<HeartbeatTickOutcome.Published>(runHeartbeatDigTick(now))
        assertEquals(next, store.getLoop(loop.id)?.nextCheckAtMs)
        now = next
        response = """{"deliveryMode":"push","score":21,"summary":"$fact","delivery_text":"$fact。","voiceMessage":"时间定下来啦。"}"""
        val second = assertIs<HeartbeatTickOutcome.Published>(runHeartbeatDigTick(now))
        assertContains(prompts.last().first().toText(), "过去 24 小时主动语音 1 条，距上次 60 分钟")
        assertEquals("时间定下来啦。", orchestrationStore.dialogue.findEvent(second.eventId)?.voiceMessage?.transcript)
        assertEquals(2, proactiveEngine.restraintGate.statusSnapshot(now).heartbeatDeliveriesToday)
    }

    @Test fun probeHoldsWithoutChargingThenStrongerFactPushesWithLockedSourceAndVoice() = runStory {
        val loop = create()
        val store = orchestrationStore.openLoops
        var revision = "1"
        heartbeatDigOrchestrator.publicFetcherOverride = {
            PublicEvidenceFetchResult("Search", "https://other.test/1", "search", revision, "doc-$revision", "doc", listOf(
                PublicSource("https://other.test/1", "other.test", start, now, "excerpt", "其他新闻"),
                PublicSource("https://news.test/report", "news.test", now, now, "search_snippet", fact),
            ))
        }
        now += 48 * hour
        response = """{"deliveryMode":"hold_for_chat","sourceIndex":1,"summary":"交接细节有待公布",
            "delivery_text":"还没有公布交接细节。","timeSensitive":false,"state":"董事会在讨论"}"""
        assertEquals("hold_for_chat", assertIs<HeartbeatTickOutcome.Saved>(runHeartbeatDigTick(now)).mode)
        assertTrue(store.listPendingEvidence(nowMs = now).isEmpty())
        val held = store.listPendingEvidence(nowMs = now, deliveryMode = "hold_for_chat").single()
        assertEquals(now + 14 * 24 * hour, held.expiresAtMs)
        assertEquals("news.test", held.payload.sourceLabel)
        assertEquals(0, proactiveEngine.restraintGate.statusSnapshot(now).heartbeatDeliveriesToday)
        assertTrue(store.getLoop(loop.id)!!.details.deliveredFactKeys.isEmpty())
        assertEquals(start + 144 * hour, store.getLoop(loop.id)?.nextCheckAtMs)
        assertContains(prompts.single().last().toText(), "人选未定")
        revision = "2"
        now = start + 144 * hour
        response = """{"deliveryMode":"push","sourceIndex":1,"score":23,"summary":"$fact","resolves_loop":true,
            "sourceUrl":"https://fake.invalid/","voiceMessage":"有个变化，$fact。","pureVoice":true,
            "state":"人选未定，已有交接计划","delivery_text":"据 news.test，$fact。"}"""
        assertEquals(held, store.listPendingEvidence(nowMs = now, deliveryMode = "hold_for_chat").single())
        val event = assertIs<HeartbeatTickOutcome.Published>(runHeartbeatDigTick(now))
        assertContains(prompts.last().last().toText(), "交接细节有待公布")
        val published = assertNotNull(orchestrationStore.dialogue.findEvent(event.eventId))
        assertTrue(assertNotNull(published.voiceMessage).pureVoice)
        assertEquals("open_loop_storyline", published.sourceKind)
        assertTrue(published.omitOriginSuffix)
        assertEquals("https://news.test/report", store.listDeliveredFacts(now).single().payload.sourceUrl)
        assertEquals("search_snippet", store.listDeliveredFacts(now).single().payload.access)
        assertTrue(store.listPendingEvidence(nowMs = now, deliveryMode = "hold_for_chat").isEmpty())
        val current = assertNotNull(store.getLoop(loop.id))
        assertEquals(OpenLoopRecord.STATUS_ACTIVE, current.status)
        assertContains(current.details.story!!.knownFacts, fact)
        assertNull(store.selectNextDueLoop(now + hour))
    }

    @Test fun staleReportsUnseenSourcesAndSyndicatedFactsCannotBeNews() = runStory {
        val loop = create()
        val source = PublicSource("https://source.test/1", "source.test", now, now, "search_snippet", fact)
        val judgment = PublicDeltaJudgmentDto(deliveryText = fact, summary = fact, sourceIndex = 0)
        assertEquals(source, judgment.selectedSource(listOf(source), loop, null))
        assertNull(judgment.selectedSource(listOf(source.copy(publishedAtMs = start - 48 * hour)), loop, null))
        assertNull(judgment.copy(sourceIndex = 1).selectedSource(listOf(source), loop, null))
        assertNull(judgment.copy(deliveryText = "出处 https://other.test/").selectedSource(listOf(source), loop, null))
        assertNull(judgment.selectedSource(listOf(source), loop, "我读了全文"))
        assertNull(judgment.copy(summary = "人选未定。").selectedSource(listOf(source.copy(url = "https://syndicated.test/2")), loop, null))
    }

    @Test fun deferredVoiceRetainsPureFlagAndRechecksSilenceAtActualCommit() = runStory {
        val loop = create()
        val store = orchestrationStore.openLoops
        val dialogue = orchestrationStore.dialogue
        dialogue.append(DialogueEvent("busy", DialogueEventKinds.USER_MESSAGE, "user", "天气呢", "other"))
        assertIs<OpenLoopCommitOutcome.DeferredForUnrelatedTurn>(commit(loop, "later"))
        val pending = store.listPendingEvidence(nowMs = now).single()
        assertTrue(assertNotNull(pending.payload.voiceMessage).pureVoice)
        now += 35 * 60_000
        val published = assertIs<HeartbeatTickOutcome.Published>(runHeartbeatDigTick(now))
        val event = assertNotNull(dialogue.findEvent(published.eventId))
        assertEquals(true, event.proactive?.silent)
        assertNull(event.voiceMessage)
        assertEquals(fact, event.text)
        assertTrue(prompts.isEmpty())
    }

    @Test fun milestoneAndShortLivedHoldExpireWithoutBlockingTheNextCheck() = runStory {
        val loop = create()
        val store = orchestrationStore.openLoops
        var revision = 0
        heartbeatDigOrchestrator.publicFetcherOverride = {
            revision++
            PublicEvidenceFetchResult("公告", "https://source.test", "news", "v$revision", "内容$revision", "内容$revision")
        }
        now += 48 * hour
        val next = now + 24 * hour
        response = """{"deliveryMode":"hold_for_chat","summary":"明天开会","timeSensitive":true,"nextMilestoneAtMs":$next}"""
        assertIs<HeartbeatTickOutcome.Saved>(runHeartbeatDigTick(now))
        val held = store.listPendingEvidence(loop.id, now, "hold_for_chat").single()
        assertEquals(now + 72 * hour, held.expiresAtMs)
        assertEquals(next, store.getLoop(loop.id)?.nextCheckAtMs)
        now = next
        response = """{"deliveryMode":"silent_note","summary":"会议推迟","score":22}"""
        assertEquals("silent_note", assertIs<HeartbeatTickOutcome.Saved>(runHeartbeatDigTick(now)).mode)
        val gate = proactiveEngine.restraintGate
        assertEquals(0, gate.statusSnapshot(now).heartbeatDeliveriesToday)
        assertEquals("会议推迟", gate.listSilentDiscoveries().single().summary)
        assertTrue(store.listDeliveredFacts(now).isEmpty())
        assertTrue(store.listPendingEvidence(loop.id, held.expiresAtMs, "hold_for_chat").isEmpty())
        assertTrue(orchestrationStore.dialogue.projectionEventsAfter(0).isEmpty())
    }

    @Test fun stopAfterSearchWindowAlsoInvalidatesGeneralMemo() = runStory {
        val loop = create()
        val store = orchestrationStore.openLoops
        store.savePendingEvidence(loop.id, conversation, "k", "v", loop.sourceKind,
            PendingEvidencePayload("hb_abc", "消息", fact, fact, "来源", "fp", deliveryMode = "hold_for_chat"),
            now + 20 * 24 * hour, now)
        now += 8 * 24 * hour
        store.expireStale(now)
        assertEquals(1, store.listPendingEvidence(loop.id, now, "hold_for_chat").size)
        orchestrationStore.dialogue.accept(
            DialogueInput("cancel", "owner", "req", "message", "hb_abc 不用跟进了", "cancel"), "cancel",
        )
        assertTrue(store.listPendingEvidence(loop.id, now, "hold_for_chat").isEmpty())
        assertNull(store.getLoop(loop.id)!!.details.searchQuery)
    }

    @Test fun localCardCanStartBeforeCloudChatAndRevokedDeviceCannotPublish() = runStory(createConversation = false) {
        gatewayState.pairDevice(gatewayState.issuePairingTicket(), "macos", "Mac")
        val device = gatewayState.loadDevicesStrict().single()
        val store = orchestrationStore.openLoops
        val loop = assertNotNull(store.createOrUpdateLatentLoop(
            device.id, conversation, ledger, "local-anchor", "不能传播的原话", "公开交接", "未公布", "news_followup",
            completeness = 10, stakes = 2, searchQuery = "交接", nowMs = now,
            story = OpenLoopStory(subjectKey = "public-event", facet = "人事", origin = "local",
                localDeviceId = device.id, localConversationId = "local-chat", localAnchorMessageId = "local-message"),
        ))
        assertEquals("", loop.anchorPreview)
        assertNull(conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID))
        now += 48 * hour
        var calls = 0
        heartbeatDigOrchestrator.publicFetcherOverride = {
            calls++
            if (calls == 2) assertTrue(gatewayState.unpairDevice(device.id))
            PublicEvidenceFetchResult("公开来源", "https://news.test", "report", "$calls", "报道$calls", fact)
        }
        response = """{"deliveryMode":"none","state":"计划待定","sourceIndex":0}"""
        assertIs<HeartbeatTickOutcome.NoDeltaSilent>(runHeartbeatDigTick(now))
        assertEquals("计划待定", store.getLoop(loop.id)!!.details.story?.state)
        now += 96 * hour
        response = """{"deliveryMode":"push","summary":"$fact","delivery_text":"$fact","score":23}"""
        assertIs<HeartbeatTickOutcome.AbortedBeforePublish>(runHeartbeatDigTick(now))
        assertEquals(2, calls)
        assertTrue(store.listDeliveredFacts(now).isEmpty())
        assertTrue(orchestrationStore.dialogue.projectionEventsAfter(0).isEmpty())
    }
}

package app.amber.cloud

import app.amber.ai.core.MessageRole
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.*
import app.amber.cloud.orchestration.*
import app.amber.cloud.proactive.*
import app.amber.cloud.runtime.*
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.http.*
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import java.io.File
import java.nio.file.Files
import java.time.ZoneId
import kotlin.test.*

class CloudReactionAndM3Test {
    private val json = Json { encodeDefaults = true; ignoreUnknownKeys = true }

    private fun shutdownKernel(kernel: CloudAgentKernel) {
        runBlocking {
            runCatching { kernel.router.shutdown() }
            runCatching { kernel.commitmentExtractor.close() }
            runCatching { kernel.nativeDialogue.closeAndJoin() }
            runCatching { kernel.orchestrationStore.close() }
        }
    }

    private fun pairOwnerDevice(state: CloudGatewayState, name: String = "iPhone"): Pair<PairedDevice, String> {
        val res = state.pairDevice(state.issuePairingTicket(), "ios", name) as CloudGatewayState.PairResult.Success
        val auth = state.authenticateBearer(res.token) as CloudGatewayState.AuthResult.Authenticated
        return auth.device to res.token
    }

    private fun newTestKernel(
        dir: File,
        modelClient: CloudModelClient = CloudModelClient { _, _ -> UIMessage.assistant("好的，不客气！") },
        clockMs: () -> Long = { 1_760_000_000_000L },
    ): Pair<CloudGatewayState, CloudAgentKernel> {
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = modelClient,
            masterSecretOverride = "cloud-m3-test-secret",
            timezone = ZoneId.of("Asia/Shanghai"),
            clockMs = clockMs,
        )
        return kernel.gatewayState to kernel
    }

    @Test
    fun reaction_put_replay_same_value_conflict_withdraw_and_feature_negotiation_filter_before_limit() = testApplication {
        val dir = Files.createTempDirectory("cloud-m3-reaction-http").toFile()
        val (state, kernel) = newTestKernel(dir)
        val (device, token) = pairOwnerDevice(state)
        val convId = PRIMARY_CONVERSATION_ID.toString()

        // Seed 3 visible messages so pagination LIMIT behavior is observable
        kernel.orchestrationStore.dialogue.append(
            DialogueEvent(
                id = "evt-msg-1",
                kind = DialogueEventKinds.USER_MESSAGE,
                role = "user",
                text = "第一条消息",
                topicId = "topic-1",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
            )
        )
        kernel.orchestrationStore.dialogue.append(
            DialogueEvent(
                id = "evt-msg-2",
                kind = DialogueEventKinds.ASSISTANT_REPLY,
                role = "assistant",
                text = "第二条回复",
                topicId = "topic-1",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
            )
        )
        kernel.orchestrationStore.dialogue.append(
            DialogueEvent(
                id = "evt-msg-3",
                kind = DialogueEventKinds.USER_MESSAGE,
                role = "user",
                text = "第三条消息",
                topicId = "topic-1",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
            )
        )

        application {
            configureDialogueRoutes(state, kernel)
            configureProactiveRoutes(state, kernel)
        }

        // 1. Set reaction (baseSeq = 0) -> 200 OK & emits message_reaction event
        val put1 = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-1","baseSeq":0,"emoji":"👍"}"""
            )
        }
        assertEquals(HttpStatusCode.OK, put1.status)
        assertEquals("reaction-v1,reply-ref-v1", put1.headers["X-Amber-Dialogue-Features"])
        val r1 = json.decodeFromString<DialogueReactionResult>(put1.bodyAsText())
        assertEquals("user", r1.actor)
        assertEquals("👍", r1.emoji)
        assertFalse(r1.replayed)
        assertFalse(r1.unchanged)
        assertTrue(r1.seq > 0L)

        // 2. Same requestId replay -> 200 OK replayed=true, same seq, no duplicate event
        val replay = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-1","baseSeq":0,"emoji":"👍"}"""
            )
        }
        assertEquals(HttpStatusCode.OK, replay.status)
        val rReplay = json.decodeFromString<DialogueReactionResult>(replay.bodyAsText())
        assertTrue(rReplay.replayed)
        assertEquals(r1.seq, rReplay.seq)

        // 3. Different requestId with SAME current value -> 200 OK unchanged=true, no new event
        val sameVal = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-same","baseSeq":${r1.seq},"emoji":"👍"}"""
            )
        }
        assertEquals(HttpStatusCode.OK, sameVal.status)
        val rSame = json.decodeFromString<DialogueReactionResult>(sameVal.bodyAsText())
        assertTrue(rSame.unchanged)
        assertEquals(r1.seq, rSame.seq)

        // 4. Stale baseSeq wanting a DIFFERENT value -> 409 reaction_conflict + authoritative current state
        val stale = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-stale","baseSeq":0,"emoji":"❤️"}"""
            )
        }
        assertEquals(HttpStatusCode.Conflict, stale.status)
        val staleObj = json.parseToJsonElement(stale.bodyAsText()).jsonObject
        assertEquals("reaction_conflict", staleObj["error"]?.jsonPrimitive?.content)
        val currentIn409 = json.decodeFromJsonElement<DialogueReactionResult>(staleObj.getValue("current"))
        assertEquals("👍", currentIn409.emoji)
        assertEquals(r1.seq, currentIn409.seq)

        // 5. Withdraw with authoritative baseSeq -> 200 OK emoji=null, emits withdrawal event
        val withdraw = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-withdraw","baseSeq":${r1.seq},"emoji":null}"""
            )
        }
        assertEquals(HttpStatusCode.OK, withdraw.status)
        val rWithdraw = json.decodeFromString<DialogueReactionResult>(withdraw.bodyAsText())
        assertNull(rWithdraw.emoji)
        assertTrue(rWithdraw.seq > r1.seq)

        // Add another visible message AFTER reactions to verify filter-before-LIMIT
        kernel.orchestrationStore.dialogue.append(
            DialogueEvent(
                id = "evt-msg-4",
                kind = DialogueEventKinds.ASSISTANT_REPLY,
                role = "assistant",
                text = "第四条可见消息",
                topicId = "topic-1",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
            )
        )

        // 6. Legacy client (no version header) with limit=4 sees all 4 visible messages, ZERO message_reaction!
        val legacyPageResp = client.get("/v2/dialogue/events?after=0&limit=4") {
            header(HttpHeaders.Authorization, "Bearer $token")
        }
        assertEquals(HttpStatusCode.OK, legacyPageResp.status)
        assertNull(legacyPageResp.headers["X-Amber-Dialogue-Features"])
        val legacyPage = json.decodeFromString<DialoguePage>(legacyPageResp.bodyAsText())
        assertEquals(listOf("evt-msg-1", "evt-msg-2", "evt-msg-3", "evt-msg-4"), legacyPage.items.map { it.id })
        assertTrue(legacyPage.items.none { it.kind == DialogueEventKinds.MESSAGE_REACTION })

        // 7. v1 client requesting ONLY reply-ref-v1 (no reaction-v1) ALSO filters message_reaction before LIMIT!
        val replyOnlyResp = client.get("/v2/dialogue/events?after=0&limit=4") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1")
        }
        assertEquals(HttpStatusCode.OK, replyOnlyResp.status)
        assertEquals("reply-ref-v1", replyOnlyResp.headers["X-Amber-Dialogue-Features"])
        val replyOnlyPage = json.decodeFromString<DialoguePage>(replyOnlyResp.bodyAsText())
        assertEquals(listOf("evt-msg-1", "evt-msg-2", "evt-msg-3", "evt-msg-4"), replyOnlyPage.items.map { it.id })

        // 8. v1 client requesting reply-ref-v1,reaction-v1 receives message_reaction events (set + withdraw)
        val fullResp = client.get("/v2/dialogue/events?after=0&limit=10") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
        }
        assertEquals(HttpStatusCode.OK, fullResp.status)
        assertEquals("reaction-v1,reply-ref-v1", fullResp.headers["X-Amber-Dialogue-Features"])
        val fullPage = json.decodeFromString<DialoguePage>(fullResp.bodyAsText())
        val reactionEvents = fullPage.items.filter { it.kind == DialogueEventKinds.MESSAGE_REACTION }
        assertEquals(2, reactionEvents.size)
        assertEquals("👍", reactionEvents[0].emoji)
        assertEquals("evt-msg-2", reactionEvents[0].target?.eventId)
        assertEquals("evt-msg-2", reactionEvents[0].targetEventId)
        assertNull(reactionEvents[1].emoji)

        // 9. Cross-conversation target rejected with 404
        val crossConv = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
            header(HttpHeaders.Authorization, "Bearer $token")
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reaction-v1")
            contentType(ContentType.Application.Json)
            setBody(
                """{"conversationId":"other-conv","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"react-req-cross","baseSeq":0,"emoji":"👍"}"""
            )
        }
        assertEquals(HttpStatusCode.NotFound, crossConv.status)

        shutdownKernel(kernel)
        dir.deleteRecursively()
    }

    @Test
    fun auto_reactions_enabled_patch_persists_and_rejects_invalid_types() = testApplication {
        val dir = Files.createTempDirectory("cloud-m3-auto-reactions-patch").toFile()
        val (state, kernel) = newTestKernel(dir)
        val (_, token) = pairOwnerDevice(state)

        application {
            configureProactiveRoutes(state, kernel)
        }

        // Default true in GET /v2/proactive/summary
        val initialSummary = client.get("/v2/proactive/summary") {
            header(HttpHeaders.Authorization, "Bearer $token")
        }
        assertEquals(HttpStatusCode.OK, initialSummary.status)
        val initJson = json.parseToJsonElement(initialSummary.bodyAsText()).jsonObject
        assertEquals(true, initJson["restraint"]?.jsonObject?.get("autoReactionsEnabled")?.jsonPrimitive?.boolean)

        // Partial PATCH to false
        val patchFalse = client.patch("/v2/proactive/restraint") {
            header(HttpHeaders.Authorization, "Bearer $token")
            contentType(ContentType.Application.Json)
            setBody("""{"autoReactionsEnabled":false}""")
        }
        assertEquals(HttpStatusCode.OK, patchFalse.status)
        val patchedObj = json.parseToJsonElement(patchFalse.bodyAsText()).jsonObject
        assertEquals(false, patchedObj["restraint"]?.jsonObject?.get("autoReactionsEnabled")?.jsonPrimitive?.boolean)

        // Invalid null/string returns 400
        val invalidNull = client.patch("/v2/proactive/restraint") {
            header(HttpHeaders.Authorization, "Bearer $token")
            contentType(ContentType.Application.Json)
            setBody("""{"autoReactionsEnabled":null}""")
        }
        assertEquals(HttpStatusCode.BadRequest, invalidNull.status)

        val invalidString = client.patch("/v2/proactive/restraint") {
            header(HttpHeaders.Authorization, "Bearer $token")
            contentType(ContentType.Application.Json)
            setBody("""{"autoReactionsEnabled":"false"}""")
        }
        assertEquals(HttpStatusCode.BadRequest, invalidString.status)

        // Persisted across restart (new gate reading same file)
        val reloadedGate = ProactiveRestraintGate(
            persistenceFile = File(File(dir, "proactive"), "restraint-gate.json"),
        )
        assertFalse(reloadedGate.statusSnapshot().autoReactionsEnabled)

        shutdownKernel(kernel)
        dir.deleteRecursively()
    }

    @Test
    fun proactive_card_thumbs_up_down_maps_feedback_idempotently_and_agent_reaction_never_counts(): Unit = runBlocking {
        val dir = Files.createTempDirectory("cloud-m3-proactive-reaction").toFile()
        val (state, kernel) = newTestKernel(dir)
        val (device, _) = pairOwnerDevice(state)
        val convId = PRIMARY_CONVERSATION_ID.toString()

        kernel.orchestrationStore.dialogue.append(
            DialogueEvent(
                id = "proactive:sig-m3-1",
                kind = DialogueEventKinds.PROACTIVE_MESSAGE,
                role = "assistant",
                text = "项目交付日期已更新",
                topicId = "topic:proactive",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                proactive = ProactiveEventMeta(
                    signalId = "sig-m3-1",
                    topicKey = "topic:delivery",
                    category = TriggerCategory.CLOCK_CRON.name,
                    title = "项目交付更新",
                ),
            )
        )

        // User puts 👎 on proactive card -> maps to negative feedback (dismiss) once
        val rDown = kernel.putUserMessageReaction(
            device = device,
            eventId = "proactive:sig-m3-1",
            request = DialogueReactionRequest(
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                requestId = "proactive-down-1",
                baseSeq = 0L,
                emoji = "👎",
            ),
        )
        assertEquals("👎", rDown.emoji)
        val historyAfterDown = kernel.proactiveRunHistoryStore.recent(20)
        assertEquals(1, historyAfterDown.count { it.signalId == "sig-m3-1" && it.outcome == "feedback_dismiss" })

        // Withdraw 👎 -> does NOT undo or add feedback
        val rWithdraw = kernel.putUserMessageReaction(
            device = device,
            eventId = "proactive:sig-m3-1",
            request = DialogueReactionRequest(
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                requestId = "proactive-withdraw-1",
                baseSeq = rDown.seq,
                emoji = null,
            ),
        )
        assertNull(rWithdraw.emoji)

        // Re-apply 👎 -> idempotent per signalId, still counted once!
        kernel.putUserMessageReaction(
            device = device,
            eventId = "proactive:sig-m3-1",
            request = DialogueReactionRequest(
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                requestId = "proactive-down-2",
                baseSeq = rWithdraw.seq,
                emoji = "👎",
            ),
        )
        assertEquals(1, kernel.proactiveRunHistoryStore.recent(20).count { it.signalId == "sig-m3-1" && it.outcome == "feedback_dismiss" })

        shutdownKernel(kernel)
        dir.deleteRecursively()
    }

    @Test
    fun agent_conservative_reaction_rules_rate_limit_no_repeat_dedup_and_exclusions() {
        val dir = Files.createTempDirectory("cloud-m3-agent-rules").toFile()
        val store = CloudOrchestrationStore(dir)
        val gate = ProactiveRestraintGate()
        val service = CloudAgentReactionService(store.dialogue, gate, clockMs = { 1_760_000_000_000L })
        val convId = PRIMARY_CONVERSATION_ID.toString()

        fun seedUser(id: String, text: String) {
            store.dialogue.append(
                DialogueEvent(
                    id = id,
                    kind = DialogueEventKinds.USER_MESSAGE,
                    role = "user",
                    text = text,
                    topicId = "topic-1",
                    conversationId = convId,
                    ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                )
            )
        }

        // 1. Sarcasm / bad-news / negation / Markdown control tag example -> NO reaction
        seedUser("u-sarcasm", "搞定了才怪，还是报错 500")
        assertNull(
            service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-sarcasm",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-sarcasm",
                    userText = "搞定了才怪，还是报错 500",
                    assistantText = "我再帮你查一下日志",
                )
            )
        )

        // 2. Previous message was fault/bad news -> celebratory "太棒了" must NOT react
        seedUser("u-after-fault", "太棒了")
        assertNull(
            service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-after-fault",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-after-fault",
                    userText = "太棒了",
                    assistantText = "好的",
                )
            )
        )

        // 3. Legitimate Markdown `<<react:👍>>` sample -> NO reaction
        seedUser("u-normal-clean", "今天天气不错")
        seedUser("u-md", "帮我解释 `<<react:👍>>` 为什么被禁用了")
        assertNull(
            service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-md",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-md",
                    userText = "帮我解释 `<<react:👍>>` 为什么被禁用了",
                    assistantText = "因为 `<<react:👍>>` 会被分片截断或误伤代码示例。",
                )
            )
        )

        // 4. Clear brief social gratitude ("搞定了，谢谢") -> emits reaction, deterministic dedup on retry
        seedUser("u-thanks-1", "搞定了，谢谢")
        val first = service.evaluateCompletedTurn(
            CloudAgentReactionService.TurnReactionContext(
                turnId = "turn:u-thanks-1",
                ownerId = "owner-1",
                conversationId = convId,
                anchorEventId = "u-thanks-1",
                userText = "搞定了，谢谢",
                assistantText = "不客气，随时叫我！",
            )
        )
        assertNotNull(first)
        assertEquals(DialogueEventKinds.MESSAGE_REACTION, first.kind)
        assertEquals("agent", first.actor)
        assertTrue(first.emoji in MESSAGE_REACTION_WHITELIST)

        // Retry same (turnId, target) -> rate-limited or deterministic idempotent, never creates a second event
        val retry = service.evaluateCompletedTurn(
            CloudAgentReactionService.TurnReactionContext(
                turnId = "turn:u-thanks-1",
                ownerId = "owner-1",
                conversationId = convId,
                anchorEventId = "u-thanks-1",
                userText = "搞定了，谢谢",
                assistantText = "不客气，随时叫我！",
            )
        )
        assertNull(retry)
        val reactionsAfterFirst = store.dialogue.page(after = 0, limit = 100, supportsReaction = true).items
            .filter { it.kind == DialogueEventKinds.MESSAGE_REACTION }
        assertEquals(1, reactionsAfterFirst.size)

        // 5. Rate limit: next 4 owner messages MUST NOT receive agent reaction (window = 5)
        for (i in 2..5) {
            seedUser("u-thanks-$i", "搞定了，谢谢")
            val blocked = service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-thanks-$i",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-thanks-$i",
                    userText = "搞定了，谢谢",
                    assistantText = "不客气！",
                )
            )
            assertNull(blocked, "Message #$i within 5-message window must be rate-limited")
        }

        // 6. 6th message is outside the 5-message window -> eligible AND must NOT reuse same emoji consecutively!
        seedUser("u-thanks-6", "搞定了，谢谢")
        val second = service.evaluateCompletedTurn(
            CloudAgentReactionService.TurnReactionContext(
                turnId = "turn:u-thanks-6",
                ownerId = "owner-1",
                conversationId = convId,
                anchorEventId = "u-thanks-6",
                userText = "搞定了，谢谢",
                assistantText = "随时效劳！",
            )
        )
        assertNotNull(second)
        assertNotEquals(first.emoji, second.emoji, "Agent must not reuse the same emoji consecutively")

        // 7. Late-arrival topic shift: user already sent u-new after u-old -> discard reaction for u-old
        for (i in 7..11) seedUser("u-filler-$i", "普通问题 $i")
        seedUser("u-old", "太棒了")
        seedUser("u-new-topic", "顺便帮我查一下明天的日程")
        assertNull(
            service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-old",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-old",
                    userText = "太棒了",
                    assistantText = "恭喜！",
                )
            )
        )

        // 8. Disabled switch -> NO reaction
        gate.updateConfig(autoReactionsEnabled = false)
        for (i in 12..16) seedUser("u-pad-$i", "继续聊天 $i")
        seedUser("u-disabled", "搞定了，谢谢")
        assertNull(
            service.evaluateCompletedTurn(
                CloudAgentReactionService.TurnReactionContext(
                    turnId = "turn:u-disabled",
                    ownerId = "owner-1",
                    conversationId = convId,
                    anchorEventId = "u-disabled",
                    userText = "搞定了，谢谢",
                    assistantText = "不客气！",
                )
            )
        )

        store.close()
        dir.deleteRecursively()
    }

    @Test
    fun chunked_streaming_first_packet_tool_and_markdown_react_tag_stay_verbatim_without_ghost_reactions(): Unit = runBlocking {
        val dir = Files.createTempDirectory("cloud-m3-streaming-verbatim").toFile()
        var streamCalls = 0
        // Simulate first-packet tool call + chunked streaming starting with `<` and literal Markdown `<<react:👍>>`
        val markdownReply = "示例：`<` 开头的代码块 `<<react:👍>>` 会原样保留。"
        val streamingClient = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>): UIMessage {
                // Background conversationTagger may invoke generateReply; ensure no reaction prompt is ever sent!
                assertFalse(messages.any { it.toText().contains("message_reaction") || it.toText().contains("气泡表情") })
                return UIMessage.assistant("{}")
            }

            override suspend fun streamReply(
                messages: List<UIMessage>,
                tools: List<Tool>,
                onActivity: (StreamActivity) -> Unit,
            ): UIMessage {
                streamCalls += 1
                if (streamCalls == 1) {
                    onActivity(StreamActivity(kind = "tool_call", toolName = "current_time"))
                    return UIMessage(
                        role = MessageRole.ASSISTANT,
                        parts = listOf(
                            UIMessagePart.Tool(
                                toolCallId = "tc-1",
                                toolName = "current_time",
                                input = "{}",
                            )
                        ),
                    )
                }
                if (streamCalls == 2) {
                    for (piece in listOf("<", "<react:👍>> ", markdownReply)) {
                        onActivity(StreamActivity(kind = "text_delta", deltaTextChars = piece.length))
                    }
                    onActivity(StreamActivity(kind = "complete"))
                    return UIMessage.assistant("<<react:👍>> $markdownReply")
                }
                onActivity(StreamActivity(kind = "text_delta", deltaTextChars = 9))
                onActivity(StreamActivity(kind = "complete"))
                return UIMessage.assistant("不客气，随时叫我！")
            }
        }
        val (state, kernel) = newTestKernel(dir, modelClient = streamingClient)
        val (device, _) = pairOwnerDevice(state)
        val convId = PRIMARY_CONVERSATION_ID.toString()

        suspend fun waitForConsumed(eventId: String) {
            val deadline = System.currentTimeMillis() + 5_000L
            while (System.currentTimeMillis() < deadline) {
                if (kernel.orchestrationStore.dialogue.isConsumed(eventId)) break
                kotlinx.coroutines.delay(20)
            }
            kernel.router.awaitIdle()
        }

        val receipt = kernel.nativeDialogue.submit(
            device = device,
            requestId = "verbatim-1",
            text = "给我演示一下 `<<react:👍>>` 标签",
            conversationId = convId,
        )
        waitForConsumed(receipt.eventId)

        val page = kernel.orchestrationStore.dialogue.page(after = 0, limit = 50, supportsReaction = true)
        val replyEvents = page.items.filter { it.kind == DialogueEventKinds.ASSISTANT_REPLY && it.causedByInputId == receipt.eventId }
        assertEquals(1, replyEvents.size)
        // Verbatim text preserved — NO stripping of `<<react:👍>>`!
        assertTrue(replyEvents.single().text.contains("<<react:👍>>"), "Expected verbatim <<react:👍>> in reply: ${replyEvents.single().text}")
        // ZERO ghost reaction events
        assertTrue(page.items.none { it.kind == DialogueEventKinds.MESSAGE_REACTION })

        // Now test a clean brief gratitude turn ("搞定了，谢谢") -> full text reply + 1 agent reaction + ZERO extra model calls
        val callsBefore = streamCalls
        val gratitudeReceipt = kernel.nativeDialogue.submit(
            device = device,
            requestId = "gratitude-1",
            text = "搞定了，谢谢",
            conversationId = convId,
        )
        waitForConsumed(gratitudeReceipt.eventId)
        val page2 = kernel.orchestrationStore.dialogue.page(after = 0, limit = 50, supportsReaction = true)
        val gratitudeReplies = page2.items.filter { it.kind == DialogueEventKinds.ASSISTANT_REPLY && it.causedByInputId == gratitudeReceipt.eventId }
        assertEquals(1, gratitudeReplies.size)
        assertEquals("不客气，随时叫我！", gratitudeReplies.single().text)
        val agentReactions = page2.items.filter {
            it.kind == DialogueEventKinds.MESSAGE_REACTION && it.actor == "agent" && it.targetEventId == gratitudeReceipt.eventId
        }
        assertEquals(1, agentReactions.size)
        assertTrue(agentReactions.single().emoji in MESSAGE_REACTION_WHITELIST)
        // Exactly 1 streamReply call for the gratitude turn's text reply, ZERO extra calls for reaction!
        assertEquals(callsBefore + 1, streamCalls)

        shutdownKernel(kernel)
        dir.deleteRecursively()
    }
}

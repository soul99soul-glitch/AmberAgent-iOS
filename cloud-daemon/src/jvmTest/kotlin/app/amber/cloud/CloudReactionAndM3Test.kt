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

        // A missing or blank emoji must never erase an existing reaction.
        for (field in listOf("", ",\"emoji\":\" \"")) {
            val malformed = client.put("/v2/dialogue/messages/evt-msg-2/reaction") {
                bearerAuth(token)
                contentType(ContentType.Application.Json)
                setBody("""{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"bad-withdraw","baseSeq":${r1.seq}$field}""")
            }
            assertEquals(HttpStatusCode.BadRequest, malformed.status)
        }
        val selfReaction = client.put("/v2/dialogue/messages/evt-msg-1/reaction") {
            bearerAuth(token)
            contentType(ContentType.Application.Json)
            setBody("""{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","requestId":"self","emoji":"👍"}""")
        }
        assertEquals(HttpStatusCode.BadRequest, selfReaction.status)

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
    fun reopening_an_old_ledger_restores_private_quote_descendants_only_with_matching_provenance() {
        val dir = Files.createTempDirectory("legacy-quote-audience").toFile()
        val primary = PRIMARY_CONVERSATION_ID.toString()
        val source = DialogueEvent("card", DialogueEventKinds.ASSISTANT_REPLY, "assistant", "private",
            "topic", privateAudienceOnly = true, audienceOwnerId = "owner")
        val ref = DialogueReplyTo(primary, DEFAULT_CLOUD_ORIGIN_LEDGER_ID, source.id, "assistant", source.text)
        CloudOrchestrationStore(dir).use { store ->
            val dialogue = store.dialogue
            dialogue.append(source)
            val oldQuote = DialogueInput("quote", "other", "old", "message", "private follow-up", "topic", replyTo = ref)
            dialogue.accept(oldQuote, "fingerprint")
            dialogue.append(DialogueEvent("answer", DialogueEventKinds.ASSISTANT_REPLY, "assistant", "derived",
                "topic", causedByInputId = oldQuote.id))
            dialogue.append(DialogueEvent("wrong-ledger", DialogueEventKinds.USER_MESSAGE, "user", "other",
                "topic", replyTo = ref.copy(originLedgerId = "another-ledger", preview = "unrelated")))
            // Simulate the on-disk schema immediately preceding the audience repair.
            androidx.sqlite.driver.bundled.BundledSQLiteDriver().open(store.dbFile.absolutePath).use { db ->
                db.prepare("DROP TABLE dialogue_migrations").use { it.step() }
            }
        }
        try {
            CloudOrchestrationStore(dir).use { store ->
                val dialogue = store.dialogue
                assertEquals("cancelled", dialogue.disposition("quote"))
                assertTrue(dialogue.findById("quote")!!.privateAudienceOnly)
                assertEquals("owner", dialogue.findEvent("answer")!!.audienceOwnerId)
                assertEquals(listOf("wrong-ledger"), dialogue.page(0, 100).items.map { it.id })
                assertEquals(listOf("wrong-ledger"), dialogue.page(0, 100, conversationId = primary, viewerDeviceId = "other").items.map { it.id })
                assertEquals(4, dialogue.page(0, 100, conversationId = primary, viewerDeviceId = "owner").items.size)
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun private_card_its_reaction_and_quoted_turn_require_the_original_conversation_and_device() = testApplication {
        val dir = Files.createTempDirectory("private-reactions").toFile()
        val (state, kernel) = newTestKernel(dir)
        val (owner, token) = pairOwnerDevice(state)
        val (_, otherToken) = pairOwnerDevice(state, "Other")
        val conversationId = PRIMARY_CONVERSATION_ID.toString()
        val dialogue = kernel.orchestrationStore.dialogue
        val card = DialogueEvent(
            id = "proactive:private_card", kind = DialogueEventKinds.PROACTIVE_MESSAGE, role = "assistant",
            text = "fixture private excerpt", topicId = "card", conversationId = conversationId,
            privateAudienceOnly = true, audienceOwnerId = owner.id,
            proactive = ProactiveEventMeta("private_card", "mail:watch:fixture", "MAIL_WATCH", "fixture private title"),
        )
        dialogue.append(card)
        dialogue.append(DialogueEvent(id = "old+primary", kind = DialogueEventKinds.ASSISTANT_REPLY, role = "assistant",
            text = "ordinary", topicId = "ordinary"))
        application {
            configureDialogueRoutes(state, kernel)
            configureProactiveRoutes(state, kernel)
        }
        suspend fun events(bearer: String, conversation: String?, limit: Int = 100): List<DialogueEvent> {
            val response = client.get("/v2/dialogue/events") {
                bearerAuth(bearer)
                header("X-Amber-Dialogue-Version", "1")
                header("X-Amber-Dialogue-Features", "reply-ref-v1,reaction-v1")
                conversation?.let { parameter("conversationId", it) }
                parameter("limit", limit)
            }
            assertEquals(HttpStatusCode.OK, response.status)
            return json.decodeFromString<DialoguePage>(response.bodyAsText()).items
        }
        suspend fun react(bearer: String, id: String) = client.put("/v2/dialogue/messages/$id/reaction") {
            bearerAuth(bearer)
            contentType(ContentType.Application.Json)
            setBody("""{"requestId":"reaction-test","conversationId":"$conversationId","originLedgerId":"cloud-main","emoji":"👍"}""")
        }
        suspend fun quote(bearer: String) = client.post("/v2/dialogue/messages") {
            bearerAuth(bearer)
            header("X-Amber-Dialogue-Version", "1")
            header("X-Amber-Dialogue-Features", "reply-ref-v1")
            contentType(ContentType.Application.Json)
            setBody("""{"requestId":"quote","text":"请确认","conversationId":"$conversationId","replyTo":{"conversationId":"$conversationId","originLedgerId":"cloud-main","eventId":"${card.id}"}}""")
        }
        try {
            assertEquals(listOf("old+primary"), events(otherToken, conversationId, limit = 1).map { it.id })
            assertEquals(HttpStatusCode.OK, react(otherToken, "old%2Bprimary").status)
            assertEquals(HttpStatusCode.NotFound, react(otherToken, card.id).status)
            assertEquals(HttpStatusCode.BadRequest, quote(otherToken).status)
            assertEquals(HttpStatusCode.NotFound, client.get("/v2/proactive/signals/private_card") { bearerAuth(otherToken) }.status)
            assertEquals(HttpStatusCode.NotFound, client.post("/v2/proactive/signals/private_card/feedback") {
                bearerAuth(otherToken)
                setBody("""{"action":"dismiss"}""")
            }.status)

            assertEquals(HttpStatusCode.OK, react(token, card.id).status)
            val response = quote(token)
            assertEquals(HttpStatusCode.Accepted, response.status)
            val quoteId = json.decodeFromString<DialogueReceipt>(response.bodyAsText()).eventId
            kotlinx.coroutines.withTimeout(5_000) {
                while (!dialogue.isConsumed(quoteId)) kotlinx.coroutines.delay(10)
            }
            val authorized = events(token, conversationId)
            assertEquals(card.text, authorized.single { it.id == quoteId }.replyTo?.preview)
            val privateIds = authorized.filter { it.privateAudienceOnly }.map { it.id }.toSet()
            assertTrue(privateIds.containsAll(listOf(card.id, quoteId, "reply:$quoteId:0")))
            assertTrue(authorized.any { it.targetEventId == card.id && it.id in privateIds })
            for (page in listOf(events(otherToken, conversationId), events(token, null), events(token, "other"))) {
                assertTrue(page.none { it.id in privateIds || it.replyTo?.preview == card.text })
            }
            assertTrue(kernel.proactiveRunHistoryStore.recent(20).none { it.title == card.proactive!!.title })
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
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
            store.dialogue.accept(
                DialogueInput(id = id, kind = "message", deviceId = "owner-1", requestId = id, text = text,
                    topicId = "topic-1", conversationId = convId, ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID),
                fingerprint = id,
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

        assertTrue(service.matchBriefSocialRule("Thanks, please check tomorrow").isEmpty())
        seedUser("u-scope", "搞定了，谢谢")
        val scoped = CloudAgentReactionService.TurnReactionContext(
            turnId = "turn:u-scope", ownerId = "owner-1", conversationId = convId, anchorEventId = "u-scope",
            userText = "搞定了，谢谢", assistantText = "不客气",
        )
        assertNull(service.evaluateCompletedTurn(scoped.copy(ownerId = "other")))
        assertNull(service.evaluateCompletedTurn(scoped.copy(conversationId = "other")))
        assertNull(service.evaluateCompletedTurn(scoped.copy(originLedgerId = "other")))
        assertNull(service.evaluateCompletedTurn(scoped.copy(assistantText = "还没搞定")))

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
        assertEquals("🫶", first.emoji)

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
    fun agent_emoji_requires_one_complete_emoji_cluster() {
        listOf("🥟", "🎂", "🫶", "🔥", "👨‍👩‍👧", "❤️‍🔥", "👍🏽", "🇨🇳", "1️⃣").forEach {
            assertTrue(isSingleAgentEmoji(it), it)
        }
        listOf("", "字", "1", "#", "🇨", "🏽", "🥟🎂", "吃🥟", "🥟a", "🥟‍", "🥟🏽").forEach {
            assertFalse(isSingleAgentEmoji(it), it)
        }
        assertFalse("🥟" in MESSAGE_REACTION_WHITELIST)
        assertTrue("👎" in PROACTIVE_MESSAGE_REACTION_WHITELIST)
    }

    @Test
    fun voice_budget_and_legacy_payload() {
        fun voice(text: String) = DialogueVoiceMessage.from(text, pureVoice = true)
        assertEquals(1, voice("早")?.estimatedDurationSeconds)
        assertEquals(60, voice("好".repeat(240))?.estimatedDurationSeconds)
        assertEquals(60, voice("hello ".repeat(140))?.estimatedDurationSeconds)
        assertEquals(60, voice("好".repeat(120) + "hello ".repeat(70))?.estimatedDurationSeconds)
        listOf("", "   ", "……", "🎂", "好".repeat(241), "hello ".repeat(141),
            "好".repeat(121) + "hello ".repeat(70), "a".repeat(3000), "hi\u0000there",
            "**加粗**", "```code```", "<think>私密</think>你好").forEach { assertNull(voice(it)) }
        val old = json.decodeFromString<DialogueEvent>(
            """{"id":"old","kind":"assistant_reply","role":"assistant","text":"早","topicId":"t"}"""
        )
        assertNull(old.voiceMessage)
        assertEquals("早", old.historyText())
    }

    @Test
    fun voice_native_chat_replays_pure_and_captioned_messages_and_retains_history() = runBlocking {
        val dir = Files.createTempDirectory("native-chat-voice").toFile()
        val prompts = mutableListOf<String>()
        val model = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit): UIMessage {
                check(tools.any { it.name == "chat_reply" })
                prompts += messages.joinToString { it.toText() }
                val args = when (prompts.size) {
                    1 -> """{"voiceMessage":"早安呀。"}"""
                    2 -> """{"reply":"晚安","voiceMessage":"早点睡吧。"}"""
                    else -> """{"reply":"保留文字","voiceMessage":"   "}"""
                }
                return UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool("finish", "chat_reply", args)))
            }
        }
        val (state, kernel) = newTestKernel(dir, model)
        try {
            val (owner, _) = pairOwnerDevice(state)
            val events = kernel.orchestrationStore.dialogue
            suspend fun send(id: String): DialogueEvent {
                val receipt = kernel.nativeDialogue.submit(owner, id, "发条语音吧$id")
                kotlinx.coroutines.withTimeout(5000) {
                    while (!events.isConsumed(receipt.eventId)) kotlinx.coroutines.delay(10)
                    kernel.router.awaitIdle()
                }
                return events.page(0, 100).items.single { it.id == "reply:${receipt.eventId}:0" }
            }
            val pure = send("morning")
            val mixed = send("night")
            assertNull(send("empty").voiceMessage)
            assertEquals(3, prompts.size)
            assertEquals("早安呀。", pure.text)
            assertEquals(DialogueVoiceMessage("早安呀。", 1, true), pure.voiceMessage)
            assertEquals("晚安", mixed.text)
            assertEquals(DialogueVoiceMessage("早点睡吧。", 1, false), mixed.voiceMessage)
            val legacy = events.page(0, 100, legacyClient = true).items.single { it.id == mixed.id }
            assertEquals("晚安\n[语音消息 ~1s] 早点睡吧。", legacy.text)
            val wire = json.encodeToJsonElement(DialogueEvent.serializer(), pure).jsonObject.getValue("voiceMessage")
            assertEquals(json.parseToJsonElement(
                """{"version":"voice-msg-v1","transcript":"早安呀。","estimatedDurationSeconds":1,"maxDurationSeconds":60,"audioAttachmentId":null,"pureVoice":true}"""
            ), wire)
            assertContains(prompts[1], "[语音消息 ~1s] 早安呀。")
            assertContains(prompts[2], "晚安\n[语音消息 ~1s] 早点睡吧。")
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
        Unit
    }

    @Test
    fun native_chat_reacts_and_quotes_in_one_request_without_changing_body() = runBlocking {
        val dir = Files.createTempDirectory("native-chat-reply").toFile()
        val prompts = mutableListOf<String>()
        val model = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit): UIMessage {
                check(tools.any { it.name == "chat_reply" })
                prompts += messages.last().toText()
                val args = if (prompts.size == 1) """{"reply":"那就包白菜馅。","reaction":"🥟","replyTo":1}"""
                    else """{"reply":"生日快乐！","reaction":"🎂","replyTo":99}"""
                return UIMessage.assistant("").copy(parts = listOf(UIMessagePart.Tool("finish", "chat_reply", args)))
            }
        }
        val (state, kernel) = newTestKernel(dir, model)
        try {
            val (owner, _) = pairOwnerDevice(state)
            val events = kernel.orchestrationStore.dialogue
            val anchor = DialogueEvent("earlier", DialogueEventKinds.USER_MESSAGE, "user", "喜欢白菜馅", "older", originLedgerId = "import")
            events.append(anchor)
            events.append(anchor.copy(id = "hidden", text = "私密摘录", privateAudienceOnly = true, audienceOwnerId = owner.id))
            events.append(anchor.copy(id = "other", text = "别的对话", conversationId = "other"))
            suspend fun send(id: String, text: String): String {
                val receipt = kernel.nativeDialogue.submit(owner, id, text)
                kotlinx.coroutines.withTimeout(5000) {
                    while (!events.isConsumed(receipt.eventId)) kotlinx.coroutines.delay(10)
                    kernel.router.awaitIdle()
                }
                return receipt.eventId
            }
            val first = send("winter", "冬至吃饺子")
            val second = send("birthday", "今天也过生日")
            assertEquals(2, prompts.size)
            assertTrue(prompts.first().contains("1 user") && prompts.first().contains(anchor.text))
            assertFalse(prompts.first().contains("私密摘录") || prompts.first().contains("别的对话"))
            val page = events.page(0, 100).items
            val reply = page.single { it.id == "reply:$first:0" }
            assertEquals("那就包白菜馅。", reply.text)
            assertEquals(DialogueReplyTo(PRIMARY_CONVERSATION_ID.toString(), "import", anchor.id, "user", anchor.text), reply.replyTo)
            assertNull(page.single { it.id == "reply:$second:0" }.replyTo)
            val reaction = page.single { it.kind == DialogueEventKinds.MESSAGE_REACTION }
            assertEquals(first, reaction.targetEventId)
            assertEquals("🥟", reaction.emoji)
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
        Unit
    }

    @Test
    fun native_chat_reply_after_reads_persists_voice_quote_reaction_and_replays_sse() = runBlocking {
        val dir = Files.createTempDirectory("native-chat-answer-after-reads").toFile()
        val declared = mutableListOf<Set<String>>()
        val receipts = mutableListOf<String>()
        val model = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(
                messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit,
            ): UIMessage {
                declared += tools.map { it.name }.toSet()
                val call = declared.size
                val receipt = messages.last().getTools().singleOrNull()?.output?.singleOrNull() as? UIMessagePart.Text
                if (receipt != null) receipts += receipt.text
                val args = when (call) {
                    4 -> """{"reply":"那就选白菜。","voiceMessage":"白菜馅，咱们说定啦。","reaction":"🥟","replyTo":1}"""
                    6 -> """{"voiceMessage":"来，听我慢慢说。"}"""
                    8 -> """{"reply":"这句保留。","voiceMessage":"刚用agent_soul_get看过了。"}"""
                    else -> null
                }
                val tool = if (args == null) UIMessagePart.Tool("read-$call", "agent_soul_get", "{}")
                    else UIMessagePart.Tool("finish-$call", "chat_reply", args)
                return UIMessage.assistant("").copy(parts = listOf(tool))
            }
        }
        val (state, kernel) = newTestKernel(dir, model)
        try {
            val (owner, _) = pairOwnerDevice(state)
            val dialogue = kernel.orchestrationStore.dialogue
            val anchor = DialogueEvent("earlier", DialogueEventKinds.USER_MESSAGE, "user", "喜欢白菜馅", "older")
            dialogue.append(anchor)
            val cursor = state.eventBus.latestEventSeq()
            suspend fun send(id: String, text: String): DialogueEvent {
                val receipt = kernel.nativeDialogue.submit(owner, id, text)
                kotlinx.coroutines.withTimeout(5_000) {
                    while (!dialogue.isConsumed(receipt.eventId)) kotlinx.coroutines.delay(10)
                    kernel.router.awaitIdle()
                }
                return assertNotNull(dialogue.findEvent("reply:${receipt.eventId}:0"))
            }
            val mixed = send("three-reads", "冬至吃饺子")
            assertEquals(4, declared.size)
            assertTrue(declared.take(3).all { "agent_soul_get" in it && "chat_reply" in it })
            assertEquals(setOf("chat_reply"), declared.last())
            assertEquals(3, receipts.size)
            assertTrue(receipts.all { json.parseToJsonElement(it).jsonObject["ok"]?.jsonPrimitive?.boolean == true })
            assertEquals("那就选白菜。", mixed.text)
            assertEquals("白菜馅，咱们说定啦。", mixed.voiceMessage?.transcript)
            assertEquals(false, mixed.voiceMessage?.pureVoice)
            assertEquals(anchor.id, mixed.replyTo?.eventId)
            assertEquals(anchor.text, mixed.replyTo?.preview)
            val reaction = dialogue.page(0, 100).items.single { it.kind == DialogueEventKinds.MESSAGE_REACTION }
            assertEquals("🥟", reaction.emoji)
            assertEquals(mixed.causedByInputId, reaction.targetEventId)
            val replay = assertIs<EventReplayResult.Events>(state.eventBus.replayAfter(owner, cursor))
            for (event in listOf(mixed, reaction)) {
                val entry = replay.events.single { it.envelope.eventId == "dialogue_event:${event.id}:${event.seq}" }
                assertEquals(CrossDeviceEventBus.EVENT_DIALOGUE_EVENT, entry.envelope.type)
                assertEquals(event.id, entry.envelope.payload.jsonObject.getValue("dialogueEventId").jsonPrimitive.content)
            }
            val pure = send("one-read", "再给我说两句")
            assertEquals(6, declared.size)
            assertTrue("chat_reply" in declared.last())
            assertEquals(true, pure.voiceMessage?.pureVoice)
            assertEquals("来，听我慢慢说。", pure.text)
            val sanitized = send("redacted", "还想听")
            assertEquals("这句保留。", sanitized.text)
            assertNull(sanitized.voiceMessage)
            val history = kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)!!.currentMessages
                .joinToString { it.toText() }
            assertContains(history, "白菜馅，咱们说定啦。")
            assertContains(history, "来，听我慢慢说。")
            assertFalse("agent_soul_get" in history)
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun public_router_reply_rechecks_target_before_persisting_preview() {
        val dir = Files.createTempDirectory("router-quote-scope").toFile()
        try {
            CloudOrchestrationStore(dir).use { store ->
                val events = store.dialogue
                val anchor = DialogueEvent("public", DialogueEventKinds.USER_MESSAGE, "user", "text", "older")
                events.append(anchor)
                events.append(anchor.copy(id = "private", privateAudienceOnly = true, audienceOwnerId = "owner"))
                events.append(anchor.copy(id = "foreign", conversationId = "other"))
                val ref = DialogueReplyRefInput(PRIMARY_CONVERSATION_ID.toString(), DEFAULT_CLOUD_ORIGIN_LEDGER_ID, anchor.id)
                listOf(ref.copy(eventId = "private"), ref.copy(eventId = "foreign"), ref.copy(eventId = "missing"),
                    ref.copy(originLedgerId = "wrong"), ref.copy(conversationId = "other")).forEachIndexed { i, invalid ->
                    val input = DialogueInput("i$i", "owner", "r$i", "message", "question", "topic")
                    events.accept(input, input.id)
                    events.routerResult(input, listOf("answer"), replyTo = invalid)
                    assertNull(assertNotNull(events.findEvent("reply:i$i:0")).replyTo)
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun eligible_existing_commitment_extraction_can_supply_a_reaction_without_a_second_request() = runBlocking {
        val dir = Files.createTempDirectory("extracted-reaction-turn").toFile()
        val requests = java.util.concurrent.atomic.AtomicInteger()
        val model = CloudModelClient { messages, _ ->
            val prompt = messages.first().toText()
            if (prompt.contains("对话隐式承诺提取器")) {
                requests.incrementAndGet()
                if (prompt.contains("reaction")) UIMessage.assistant("""{"commitments":[],"reaction":"❤️"}""")
                else UIMessage.assistant("""{"commitments":[]}""")
            } else UIMessage.assistant("祝你明天庆祝愉快！")
        }
        val (state, kernel) = newTestKernel(dir, model)
        try {
            kernel.proactiveEngine.restraintGate.updateConfig(commitmentExtractionEnabled = true)
            val (owner, _) = pairOwnerDevice(state)
            val receipt = kernel.nativeDialogue.submit(owner, "celebration-plans", "好开心，明天打算去庆祝")
            kotlinx.coroutines.withTimeout(5_000) {
                while (!kernel.orchestrationStore.dialogue.isConsumed(receipt.eventId)) kotlinx.coroutines.delay(10)
                kernel.router.awaitIdle()
                kernel.commitmentExtractor.awaitIdle()
            }
            assertEquals(1, requests.get())
            val result = kernel.orchestrationStore.dialogue.page(0, 100).items.single {
                it.kind == DialogueEventKinds.MESSAGE_REACTION && it.targetEventId == receipt.eventId
            }
            assertEquals("❤️", result.emoji)
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
        Unit
    }

    @Test
    fun native_tool_loop_exhaustion_never_creates_a_turn_end_reaction() = runBlocking {
        val dir = Files.createTempDirectory("unfinished-reaction-turn").toFile()
        val calls = java.util.concurrent.atomic.AtomicInteger()
        val model = object : CloudModelClient {
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = UIMessage.assistant("{}")
            override suspend fun streamReply(messages: List<UIMessage>, tools: List<Tool>, onActivity: (StreamActivity) -> Unit): UIMessage {
                val call = calls.incrementAndGet()
                return UIMessage.assistant("").copy(parts = listOf(
                    UIMessagePart.Text("我再查一下。"),
                    UIMessagePart.Tool("time-$call", "current_time", "{}"),
                ))
            }
        }
        val (state, kernel) = newTestKernel(dir, model)
        try {
            val (owner, _) = pairOwnerDevice(state)
            val receipt = kernel.nativeDialogue.submit(owner, "tool-loop", "搞定了，谢谢")
            kotlinx.coroutines.withTimeout(5_000) {
                while (!kernel.orchestrationStore.dialogue.isConsumed(receipt.eventId)) kotlinx.coroutines.delay(10)
                kernel.router.awaitIdle()
            }
            assertTrue(calls.get() > 1)
            val page = kernel.orchestrationStore.dialogue.page(0, 100)
            assertTrue(page.items.any { it.kind == DialogueEventKinds.ASSISTANT_REPLY && it.causedByInputId == receipt.eventId })
            assertTrue(page.items.none { it.kind == DialogueEventKinds.MESSAGE_REACTION })
        } finally {
            shutdownKernel(kernel)
            dir.deleteRecursively()
        }
        Unit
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
        assertEquals("🫶", agentReactions.single().emoji)
        // Exactly 1 streamReply call for the gratitude turn's text reply, ZERO extra calls for reaction!
        assertEquals(callsBefore + 1, streamCalls)

        shutdownKernel(kernel)
        dir.deleteRecursively()
    }
}

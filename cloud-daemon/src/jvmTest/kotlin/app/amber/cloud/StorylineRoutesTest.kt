package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CrossDeviceEventBus
import app.amber.cloud.gateway.EventReplayResult
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.OpenLoopCommitOutcome
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStory
import app.amber.cloud.orchestration.PendingEvidencePayload
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.proactive.SilentDiscoveryNote
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.header
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.patch
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.server.testing.testApplication
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class StorylineRoutesTest {
    private val path = "/v2/proactive/storylines"
    private val now = 1_800_000_000_000L

    private fun card(device: String, conversation: String = "chat-1", anchor: String = "message-1") = """
        {
          "subjectKey":"public-succession","facet":"接班安排","questionSummary":"下任人选",
          "searchQuery":"公开接任安排","knownFacts":["尚未公布人选"],"mode":"probe",
          "localDeviceId":"$device","localConversationId":"$conversation","localAnchorMessageId":"$anchor",
          "anchorPreview":"原话禁止上云","rawText":"原话禁止上云","answerSummary":"原话禁止上云",
          "story":{"origin":"cloud","state":"原话禁止上云"},"targetUrl":"https://invalid.test"
        }
    """.trimIndent()

    @Test
    fun authorizedCardIsIdempotentAndNeverStoresUtterances() = testApplication {
        val dir = Files.createTempDirectory("storyline-rest").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> UIMessage.assistant("{}") },
            masterSecretOverride = "storyline-tests", clockMs = { now })
        val state = kernel.gatewayState
        val store = kernel.orchestrationStore.openLoops
        fun pair(platform: String) =
            state.pairDevice(state.issuePairingTicket(), platform, platform) as CloudGatewayState.PairResult.Success
        val mac = pair("macos")
        val phone = pair("ios")
        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
        try {
            suspend fun upload(body: String) = client.post(path) { bearerAuth(mac.token); setBody(body) }
            suspend fun upsert(body: String): JsonObject {
                val response = upload(body)
                assertEquals(200, response.status.value)
                return Json.parseToJsonElement(response.bodyAsText()).jsonObject.getValue("storyline").jsonObject
            }
            suspend fun read(url: String = path) =
                Json.parseToJsonElement(client.get(url) { bearerAuth(phone.token) }.bodyAsText()).jsonObject

            assertEquals(401, client.get(path).status.value)
            assertEquals(403, upload(card(phone.deviceId)).status.value)
            val body = card(mac.deviceId)
            assertEquals(400, upload(body.replace("\"probe\"", "true")).status.value)
            assertEquals(400, upload(body.replace("\"尚未公布人选\"", """{"raw":"原话禁止上云"}""")).status.value)
            assertEquals(413, upload("X".repeat(16_385)).status.value)
            assertTrue(store.listLoops().isEmpty())

            val first = upsert(body)
            assertEquals(first, upsert(body))
            val id = first.getValue("id").jsonPrimitive.content
            val initial = store.listLoops().single()
            assertEquals("", initial.anchorPreview)
            assertNull(initial.details.targetUrl)
            assertFalse(Json.encodeToString(initial).contains("原话禁止上云"))
            assertEquals("local", initial.details.story?.origin)
            assertEquals("message-1", initial.details.story?.localAnchorMessageId)
            assertEquals("probe", initial.details.story?.mode)
            val followup = upsert(card(mac.deviceId, anchor = "message-2"))
            assertEquals(id, followup.getValue("id").jsonPrimitive.content)
            assertEquals("active", followup.getValue("mode").jsonPrimitive.content)
            val otherId = upsert(card(mac.deviceId, conversation = "chat-2")).getValue("id").jsonPrimitive.content
            assertTrue(id != otherId)
            assertEquals(404, client.delete("$path/$id") { bearerAuth(phone.token) }.status.value)
            assertEquals(404, client.post("$path/$id/mute") { bearerAuth(phone.token) }.status.value)
            assertEquals(404, client.delete("/v2/proactive/open-loops/$id") { bearerAuth(phone.token) }.status.value)
            assertEquals(200, client.delete("$path/$otherId") { bearerAuth(mac.token) }.status.value)
            assertEquals(OpenLoopRecord.STATUS_REVOKED, store.getLoop(otherId)?.status)
            assertNull(store.getLoop(otherId)?.details?.searchQuery)
            assertEquals(409, upload(card(mac.deviceId, conversation = "chat-2")).status.value)

            val scoped = assertNotNull(store.createOrUpdateLatentLoop(
                ownerId = mac.deviceId, conversationId = "another-chat", originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "scoped-event", anchorPreview = "不可见", questionSummary = "不可见",
                answerSummary = "", intent = "news_followup", completeness = 8, stakes = 2, searchQuery = "不可见",
                story = OpenLoopStory(subjectKey = "isolated", facet = "不可见"), nowMs = now,
            ))
            val loop = assertNotNull(store.getLoop(id))
            val payload = PendingEvidencePayload(
                signalId = "story-signal", title = "公开消息", deliveryText = "董事会将开会。", summary = "董事会将开会",
                sourceLabel = "example.org", sourceUrl = "https://example.org/", factFingerprint = "new-fact",
                publishedAtMs = now, fetchedAtMs = now, access = "excerpt",
            )
            val before = state.eventBus.latestEventSeq()
            val publication = store.commitProactiveDeliveryInTransaction(
                loopId = id, expectedLoopVersion = loop.version, expectedSourceHeadSeq = loop.sourceHeadSeq,
                factKey = "board", factVersion = "v1", payload = payload, evidenceExpiresAtMs = now + 3_600_000,
                nowMs = now, resolveLoopOnPublish = false, isExternalStateValid = { true },
                consumeGateOnce = { RestraintVerdict.AllowedToPush(4, 2, silentDelivery = true) },
            )
            val message = assertIs<OpenLoopCommitOutcome.Published>(publication).event
            assertEquals("message-2", message.localAnchorMessageId)
            assertEquals("chat-1", message.localConversationId)
            assertEquals(mac.deviceId, message.localDeviceId)
            assertEquals("open_loop_storyline", message.sourceKind)
            assertTrue(message.omitOriginSuffix)
            assertNull(message.replyTo)
            val subscriber = state.loadDevicesStrict().single { it.id == phone.deviceId }
            val replay = assertIs<EventReplayResult.Events>(state.eventBus.replayAfter(subscriber, before))
            val envelope = replay.events.single().envelope
            assertEquals(CrossDeviceEventBus.EVENT_DIALOGUE_EVENT, envelope.type)
            assertEquals(message.id, envelope.payload.jsonObject.getValue("dialogueEventId").jsonPrimitive.content)
            assertTrue(state.eventBus.formatSseFrame(envelope).contains("dialogue_event:${message.id}:${message.seq}"))
            val page = client.get("/v2/dialogue/events?after=0&limit=50") {
                bearerAuth(phone.token)
                header("X-Amber-Dialogue-Version", "1")
            }
            val item = Json.parseToJsonElement(page.bodyAsText()).jsonObject.getValue("items").jsonArray.single().jsonObject
            assertEquals("message-2", item.getValue("localAnchorMessageId").jsonPrimitive.content)
            assertTrue(item.getValue("omitOriginSuffix").jsonPrimitive.boolean)
            assertEquals("open_loop_storyline", item.getValue("sourceKind").jsonPrimitive.content)
            assertFalse(item.toString().contains("原话禁止上云"))
            store.savePendingEvidence(
                id, loop.conversationId, "second", "v1", loop.sourceKind,
                payload.copy(deliveryMode = "hold_for_chat", summary = "先别说这条", signalId = "held"),
                now + 3_600_000, now,
            )
            assertEquals(1, store.listPendingEvidence(id, now, "hold_for_chat").size)
            val gate = kernel.proactiveEngine.restraintGate
            gate.recordSilentDiscovery(SilentDiscoveryNote("note-1", loop.details.topicKey, "便签", "已有进展", 20, "quiet_hours", now))
            gate.recordSilentDiscovery(SilentDiscoveryNote("note-2", scoped.details.topicKey, "不可见", "不可见", 20, "quiet_hours", now))
            gate.recordSilentDiscovery(SilentDiscoveryNote("note-3", "mail:watch:private", "不可见", "不可见", 20, "quiet_hours", now, true))
            val sync = read()
            assertFalse(sync.toString().contains("不可见"))
            assertFalse(sync.toString().contains("先别说这条"))
            assertFalse(sync.getValue("storylines").jsonArray.single().jsonObject.getValue("canManage").jsonPrimitive.boolean)
            val fact = sync.getValue("deliveredFacts").jsonArray.single().jsonObject
            assertEquals("proactive:story-signal", fact.getValue("eventId").jsonPrimitive.content)
            assertEquals("董事会将开会", fact.getValue("summary").jsonPrimitive.content)
            assertEquals("excerpt", fact.getValue("access").jsonPrimitive.content)
            assertEquals(1, sync.getValue("silentNotes").jsonArray.size)
            val snapshot = read("/v2/proactive/notes/snapshot")
            assertTrue(snapshot.getValue("throughSeq").jsonPrimitive.content.toLong() >= 0)
            assertEquals(listOf("story-signal", "note-1"), snapshot.getValue("signalIds").jsonArray.map { it.jsonPrimitive.content })
            val summary = read("/v2/proactive/summary")
            assertEquals(1, summary.getValue("activeStorylinesCount").jsonPrimitive.int)
            assertEquals(sync.getValue("silentNotes"), summary.getValue("silentNotes"))
            assertFalse("searchQuery" in summary.getValue("storylines").jsonArray.single().jsonObject)
            assertTrue("openLoopsCount" in summary && "mailWatches" in summary)
            assertEquals(404, client.post("/v2/proactive/signals/story-signal/feedback") {
                bearerAuth(phone.token); setBody("""{"action":"mute_topic"}""")
            }.status.value)

            suspend fun dismiss(signalId: String, action: String = "dismiss") =
                client.post("/v2/proactive/signals/$signalId/feedback") {
                    bearerAuth(phone.token)
                    setBody("""{"action":"$action"}""")
                }
            assertEquals(404, dismiss("note-2").status.value)
            assertEquals(404, dismiss("note-3").status.value)
            assertEquals(404, dismiss("note-1", "mute_topic").status.value)
            assertEquals(200, dismiss("note-1").status.value)
            assertEquals(200, dismiss("note-1").status.value)
            assertTrue(read().getValue("silentNotes").jsonArray.isEmpty())
            assertTrue(read("/v2/proactive/summary").getValue("silentNotes").jsonArray.isEmpty())
            assertEquals(listOf("story-signal"), read("/v2/proactive/notes/snapshot").getValue("signalIds").jsonArray.map { it.jsonPrimitive.content })
            assertEquals(listOf("note-1"), kernel.orchestrationStore.dialogue.listDismissedProactiveSignalIds())
            gate.recordSilentDiscovery(SilentDiscoveryNote("note-4", loop.details.topicKey, "便签", "新进展", 20, "quiet_hours", now))
            assertEquals("note-4", read().getValue("silentNotes").jsonArray.single().jsonObject.getValue("signalId").jsonPrimitive.content)

            assertEquals(200, client.post("$path/$id/mute") { bearerAuth(mac.token) }.status.value)
            assertNull(store.getLoop(id)?.details?.searchQuery)
            assertEquals(OpenLoopRecord.STATUS_MUTED, store.getLoop(id)?.status)
            assertTrue(store.listPendingEvidence(id, now, "hold_for_chat").isEmpty())
            val afterMute = read()
            for (key in listOf("storylines", "deliveredFacts", "silentNotes")) {
                assertTrue(afterMute.getValue(key).jsonArray.isEmpty())
            }
            assertTrue(read("/v2/proactive/summary").getValue("silentNotes").jsonArray.isEmpty())
            val resume = """{"action":"resume","values":{"questionSummary":"新进度","searchQuery":"公开主题 进度"}}"""
            suspend fun edit(body: String, token: String = mac.token) = client.patch("$path/$id") {
                bearerAuth(token); setBody(body)
            }.status.value
            assertEquals(404, edit(resume, phone.token))
            assertEquals(400, edit("""{"action":"resume","domain":"device","values":{}}"""))
            assertEquals(200, edit(resume))
            assertEquals("新进度", store.getLoop(id)?.details?.questionSummary)
            assertEquals(409, edit(resume))
            assertEquals(200, edit("""{"action":"update","values":{"searchQuery":"新进展"}}"""))
            assertEquals("新进展", store.getLoop(id)?.details?.searchQuery)
            kernel.conversationStorage.saveConversation(Conversation(
                PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList(), memoryMode = ConversationMemoryMode.DISABLED,
            ))
            assertEquals(403, upload(card(mac.deviceId, conversation = "chat-3")).status.value)
        } finally {
            kernel.stopProactiveLoop()
            kernel.commitmentExtractor.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.supertagStore.close()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }
}

package desktop

import java.nio.file.Files
import kotlin.test.*
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*

class DesktopCollabCenterTest {
    private val conversation = "aaaa0000-0000-4000-8000-000000000001"
    private val card = "aaaa0000-0000-4000-8000-000000000002"
    private val final = "aaaa0000-0000-4000-8000-000000000003"
    private fun message(id: String, text: String) = """{"id":"$id","role":"assistant","text":"$text"}"""
    private fun event(mode: String, kind: String, state: String) = buildJsonObject {
        put("realm","cloud")
        put("eventId","$kind:$mode")
        put("taskId",mode)
        put("deliveryId","d:$mode")
        put("origin",buildJsonObject {
            put("deviceId","phone")
            put("conversationId",conversation)
            put("originLedgerId","origin")
            if (mode != "inbox") put("anchorMessageId",card)
        })
        put("executor","mac")
        put("messageKind",kind)
        put("state",state)
        put("resultRef","task:$mode")
        if (mode != "inbox") {
            put("deliveryMode",mode)
            put("cardMessageId",card)
            put("aliases",buildJsonObject { put("workItemId","branch-$mode") })
        }
        if (kind == "final") {
            put("visibleMessageId",final)
            put("claimEpoch",2)
            put("claimRequestId","retry")
            put("answerRef","answer")
        } else put("result",JsonPrimitive("original"))
    }.toString()

    private fun withStore(test: suspend DesktopConversationRepository.() -> Unit) = runBlocking {
        val dir = Files.createTempDirectory("desktop-center").toFile()
        val repo = DesktopConversationRepository(dir.absolutePath)
        try {
            repo.save("""{"id":"$conversation","title":"Test","updatedAt":1000,"messages":[${message(card,"pending")}]}""")
            repo.test()
        } finally { repo.close(); dir.deleteRecursively() }
    }

    private fun obj(json: String?) = Json.parseToJsonElement(assertNotNull(json)).jsonObject
    private suspend fun DesktopConversationRepository.messages() = obj(loadHotWindow(conversation))
        .getValue("conversation").jsonObject.getValue("messages").jsonArray.map { it.jsonObject.getValue("text").jsonPrimitive.content }

    @Test fun silentReceiptUpdatesOnlyTheCardAndInboxNeverWritesChat() = withStore {
        val inbox = event("inbox","execute","waiting")
        assertFails { receiveCollabInboxEvent(inbox,"cloud","unpaired","mac",conversation) }
        receiveCollabInboxEvent(inbox,"cloud","phone","mac",conversation)
        assertEquals("[]",pendingCollabDeliveries("cloud",10))
        assertEquals(JsonPrimitive("raw"),obj(collabViewState("cloud","mac","inbox"))["deliveryMode"])
        assertEquals(listOf("pending"),messages())
        val silent = event("silent","receipt","committed")
        receiveCollabEvent(silent,"cloud","mac","phone",conversation)
        assertFails { projectCollabDelivery(silent,"cloud","mac","phone",conversation,message(final,"bad"),null) }
        repeat(10) {
            val result = obj(projectCollabDelivery(silent,"cloud","mac","phone",conversation,null,message(card,"done")))
            assertEquals(JsonPrimitive(false),result["inserted"])
            assertEquals(JsonPrimitive(it == 0),result["cardUpdated"])
        }
        assertEquals(listOf("done"),messages())
        val detail = obj(collabTaskDetail("cloud","phone","silent",1))
        assertEquals(JsonPrimitive(true),detail["unread"])
        assertEquals(JsonPrimitive(card),detail.getValue("origin").jsonObject["anchorMessageId"])
        assertEquals(JsonPrimitive("original"),detail.getValue("branches").jsonArray.single().jsonObject["result"])
        assertEquals(1,Json.parseToJsonElement(pendingCollabDeliveries("cloud",10)).jsonArray.size)
        acknowledgeCollabDelivery("cloud","d:silent")
        assertEquals("[]",pendingCollabDeliveries("cloud",10))
        updateCollabView("cloud","phone","silent","""{"archived":true,"unread":false}""")
        assertEquals(JsonPrimitive("silent"),obj(collabCenter("cloud","phone")).getValue("buckets")
            .jsonObject.getValue("archive").jsonArray.single())
        assertEquals(9L,advanceCollabSyncCursor("cloud","phone","tasks",9))
        assertEquals(9L,collabSyncCursor("cloud","phone","tasks"))
        assertEquals(0,pruneCollabHistory("cloud"))
        assertEquals(JsonPrimitive(0),obj(collabDiagnostics())["final_visible_insert"])
    }

    @Test fun concurrentClaimAndRetryProduceOneCommittedAnswer() = withStore {
        receiveCollabEvent(event("summary","raw_result","ready"),"cloud","mac","phone",conversation)
        suspend fun claim(epoch: Long, key: String) = recordCollabSummaryClaim("cloud","summary",1,
            "d:summary","phone",epoch,key,System.currentTimeMillis()+60_000)
        kotlinx.coroutines.coroutineScope {
            assertEquals(1, List(5) { async { claim(1,"initial") } }.awaitAll().count { it })
        }
        assertTrue(failCollabSummary("cloud","summary",1,"d:summary","phone",1,"initial"))
        assertTrue(claim(2,"retry"))
        repeat(2) {
            projectCollabDelivery(event("summary","final","committed"),"cloud","mac","phone",conversation,
                message(final,"summary"),message(card,"done"))
        }
        assertEquals(listOf("done","summary"),messages())
        assertEquals(JsonPrimitive("original"),obj(collabTaskDetail("cloud","phone","summary"))
            .getValue("branches").jsonArray.single().jsonObject["result"])
    }

    @Test fun opaqueRemoteConversationsShareOnePageWithoutWritingChat() = withStore {
        for ((index, remote) in listOf("home","Conv_Case_1",conversation).withIndex()) {
            val fields = obj(event("inbox","execute","waiting").replace(conversation,remote))
            val receipt = JsonObject(fields + mapOf("eventId" to JsonPrimitive("event-$index"),
                "taskId" to JsonPrimitive("t$index"), "deliveryId" to JsonPrimitive("d$index"))).toString()
            receiveCollabInboxEvent(receipt,"cloud","phone","mac",remote)
            val item = obj(collabViewState("cloud","mac","t$index"))
            assertEquals(JsonPrimitive(remote),item.getValue("origin").jsonObject["conversationId"])
            if (remote != conversation) {
                assertFails { receiveCollabInboxEvent(receipt,"cloud","phone","mac",remote.uppercase()) }
                assertFails { receiveCollabEvent(receipt,"cloud","mac","phone",remote) }
            }
        }
        assertEquals(3L,advanceCollabSyncCursor("cloud","mac","tasks",3))
        assertEquals(listOf("pending"),messages())
        assertEquals("[]",pendingCollabDeliveries("cloud",10))
    }

    @Test fun unsupportedRequiredFieldsNeverReachProjection() = withStore {
        val base = event("silent","receipt","committed")
        for (field in listOf(""""requiredVersion":2""",""""requiredVersion":"1"""",
            """"requiredFeature":"collab_v2"""",""""requiredFeatures":["summary","unknown"]""")) {
            val packet = "{$field," + base.drop(1)
            assertFails { receiveCollabEvent(packet,"cloud","mac","phone",conversation) }
            assertFails { projectCollabDelivery(packet,"cloud","mac","phone",conversation,null,message(card,"bad")) }
        }
        assertNull(collabViewState("cloud","phone","silent"))
        val known = """{"requiredVersion":1,"requiredFeature":"collab_delivery_v1","extraHint":"ok",""" + base.drop(1)
        receiveCollabEvent(known,"cloud","mac","phone",conversation)
        assertNotNull(collabViewState("cloud","phone","silent"))
        assertEquals(listOf("pending"),messages())
    }
}

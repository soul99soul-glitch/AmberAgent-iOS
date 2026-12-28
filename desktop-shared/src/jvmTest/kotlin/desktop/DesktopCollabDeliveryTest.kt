package desktop

import java.nio.file.Files
import kotlin.test.*
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*

class DesktopCollabDeliveryTest {
    @Test fun appendAndRecoverInTheOriginalConversation() = runBlocking {
        val dir = Files.createTempDirectory("desktop-collab").toFile()
        val conversation = "aaaa0000-0000-4000-8000-000000000001"
        val message = "aaaa0000-0000-4000-8000-000000000002"
        val card = "aaaa0000-0000-4000-8000-000000000003"
        fun item(id: String, body: String) = buildJsonObject {
            put("id",id)
            put("role","assistant")
            put("text",body)
        }
        val event = buildJsonObject {
            put("realm","cloud")
            put("eventId","evt")
            put("taskId","task")
            put("deliveryId","delivery")
            put("origin", buildJsonObject {
                put("deviceId", "phone")
                put("conversationId", conversation)
            })
            put("executor", "mac")
            put("owner", "phone")
            put("scope", "collaboration")
            put("state", "committed")
            put("resultRef", "task:task")
            put("messageKind","raw_result")
            put("cardMessageId",card)
            put("visibleMessageId",message)
        }.toString()
        var repository = DesktopConversationRepository(dir.absolutePath)
        try {
            repository.save(buildJsonObject {
                put("id",conversation)
                put("title","Test")
                put("updatedAt",1000)
                put("messages",JsonArray(listOf(item(card,"pending"))))
            }.toString())
            assertFailsWith<IllegalArgumentException> {
                repository.receiveCollabEvent(event,"other","mac","phone",conversation)
            }
            assertFailsWith<IllegalArgumentException> {
                repository.receiveCollabEvent(event,"cloud","stranger","phone",conversation)
            }
            assertEquals("[]",repository.pendingCollabDeliveries("cloud",10))
            repository.receiveCollabEvent(event,"cloud","mac","phone",conversation)
            repository.close()
            repository = DesktopConversationRepository(dir.absolutePath)
            repeat(10) { index ->
                val result = repository.projectCollabDelivery(event,"cloud","mac","phone",conversation,
                    item(message,"once").toString(),item(card,"done").toString())
                assertEquals(index == 0,Json.parseToJsonElement(result).jsonObject.getValue("inserted").jsonPrimitive.boolean)
            }
            val window = Json.parseToJsonElement(assertNotNull(repository.loadHotWindow(conversation))).jsonObject
            val messages = window.getValue("conversation").jsonObject.getValue("messages").jsonArray
            assertEquals(listOf(card,message),messages.map { it.jsonObject.getValue("id").jsonPrimitive.content })
            assertEquals(listOf("done","once"),messages.map { it.jsonObject.getValue("text").jsonPrimitive.content })
            val counters = Json.parseToJsonElement(repository.collabDiagnostics()).jsonObject
            assertEquals(9, counters.size)
            assertTrue(counters.values.all { !it.jsonPrimitive.isString && it.jsonPrimitive.long >= 0L })
            assertEquals(1, counters.getValue("final_visible_insert").jsonPrimitive.int)
            assertEquals(9, counters.getValue("duplicate_suppressed").jsonPrimitive.int)
            assertEquals(0, counters.getValue("report_start").jsonPrimitive.int)
            assertEquals(0, counters.getValue("speak").jsonPrimitive.int)
            repository.acknowledgeCollabDelivery("cloud","delivery")
            assertEquals("[]",repository.pendingCollabDeliveries("cloud",10))
        } finally { repository.close(); dir.deleteRecursively() }
    }
}

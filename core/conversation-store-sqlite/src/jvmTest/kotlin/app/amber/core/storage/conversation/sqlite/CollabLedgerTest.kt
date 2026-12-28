package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.uuid.Uuid
import kotlin.test.*

class CollabLedgerTest {
    private val conversation = "00000000-0000-4000-8000-000000000001"
    private val visible = "00000000-0000-4000-8000-000000000002"
    private val card = "00000000-0000-4000-8000-000000000003"
    private val event = CollabReceipt("cloud","e","t","d","mac","phone",conversation,
        "raw_result",visibleMessageId=visible,cardMessageId=card,payloadRef="ref")

    private fun SQLiteConnection.rows(sql: String) = prepare(sql).use {
        buildList { while (it.step()) add(it.getText(0)) }
    }

    @Test fun oldV2InterruptedUpgradeRetryAndLogicalRollbackPreserveKeysAndCursor() {
        val dir = Files.createTempDirectory("collab-migration").toFile()
        val path = dir.resolve("old.db").absolutePath
        fun open() = BundledSQLiteDriver().open(path)
        fun SQLiteConnection.snapshot() = listOf(
            rows("SELECT id||header_json FROM conversations ORDER BY id"),
            rows("SELECT node_id||node_json FROM messages ORDER BY node_id"),
            rows("SELECT message_id||node_id FROM message_ids ORDER BY message_id"),
            rows("SELECT realm||task_id||result_version||delivery_id||coalesce(visible_message_id,'')||state FROM collab_delivery_projection ORDER BY task_id"),
            rows("SELECT realm||event_id||task_id||result_version||delivery_id||status FROM collab_event_receipt ORDER BY event_id"),
            rows("SELECT key||value FROM meta ORDER BY key"),
            rows("SELECT realm||alias_type||alias_value||task_id||origin_device_id||target_conversation_id||conflict_flag FROM collab_task_alias ORDER BY alias_value")
        )
        try {
            open().use { db ->
                // Recreate an already current v2 database with a partial extension and an independent sync cursor.
                db.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)")
                db.execSQL("INSERT INTO meta VALUES('schema_version','2'),('sync_cursor','834')")
                db.execSQL("CREATE TABLE conversations(id TEXT PRIMARY KEY,header_json TEXT)")
                db.execSQL("INSERT INTO conversations VALUES('$conversation','old')")
                db.execSQL("CREATE TABLE messages(node_id TEXT PRIMARY KEY,node_json TEXT,conversation_id TEXT,selected_message_id TEXT)")
                db.execSQL("INSERT INTO messages VALUES('$card','pending','$conversation','$card')")
                db.execSQL("CREATE TABLE message_ids(conversation_id TEXT,message_id TEXT PRIMARY KEY,node_id TEXT)")
                db.execSQL("INSERT INTO message_ids VALUES('$conversation','$card','$card')")
                db.execSQL("CREATE TABLE collab_event_receipt(realm TEXT,event_id TEXT,PRIMARY KEY(realm,event_id))")
                db.execSQL("""CREATE TRIGGER stop_upgrade BEFORE INSERT ON meta
                    WHEN NEW.key='collab_delivery_version' BEGIN SELECT RAISE(ABORT,'interrupted'); END""")
                assertFails { ConversationSqlSchema.initializeSchema(db) }
                assertNull(ConversationSqlSchema.getMeta(db,CollabSchema.KEY))
                assertEquals(listOf("realm","event_id"),db.rows("SELECT name FROM pragma_table_info('collab_event_receipt')"))
                db.execSQL("DROP TRIGGER stop_upgrade")
            }
            val expected = open().use { db ->
                ConversationSqlSchema.initializeSchema(db)
                assertTrue(CollabSchema.ready(db))
                assertEquals("834",ConversationSqlSchema.getMeta(db,"sync_cursor"))
                val ledger = CollabLedger(db)
                fun receive(receipt: CollabReceipt, commit: Boolean = true, fail: Boolean = false) =
                    inImmediateTransaction(db) {
                        ledger.receive(receipt,"mac","phone",receipt.targetConversationId,commit,false) { insert,update ->
                            if (insert) {
                                db.execSQL("INSERT INTO messages VALUES('$visible','final','$conversation','$visible')")
                                db.execSQL("INSERT INTO message_ids VALUES('$conversation','$visible','$visible')")
                            }
                            if (update) db.execSQL("UPDATE messages SET node_json='done' WHERE node_id='$card'")
                            if (fail) error("crash before commit")
                        }
                    }
                assertFails { receive(event.copy(sourceDeviceId="unpaired")) }
                assertFails { receive(event.copy(owner="other")) }
                assertFails { receive(event.copy(anchorMessageId=visible)) }
                assertTrue(db.rows("SELECT event_id FROM collab_event_receipt").isEmpty())
                fun progress(revision: Long) = receive(event.copy(eventId="p$revision", revision=revision,
                    messageKind="progress", visibleMessageId=null), commit=false)
                assertEquals("progress",progress(9).status)
                assertEquals("stale",progress(4).status)
                assertEquals("received",receive(event,commit=false).status)
                assertFails { receive(event,fail=true) }
                assertEquals(listOf("pending"),db.rows("SELECT node_json FROM messages"))
                assertEquals(listOf("received"),db.rows("SELECT status FROM collab_event_receipt WHERE event_id='e'"))
                assertTrue(receive(event).inserted)
                assertEquals("projected",progress(12).status)
                assertFails { receive(event.copy(taskId="other",eventId="reuse-delivery")) }
                assertFails { receive(event.copy(deliveryId="changed",eventId="reuse-task")) }
                repeat(10) { assertFalse(receive(event).inserted) }
                assertFalse(receive(event.copy(eventId="other-packet")).inserted)
                assertFails { receive(event.copy(eventId="wrong-thread",targetConversationId=visible)) }
                assertEquals("orphaned",receive(event.copy(taskId="missing",eventId="orphan",deliveryId="missing",
                    targetConversationId=visible)).status)
                val alias = CollabAlias("cloud","call_id","call","t","phone",conversation)
                assertTrue(ledger.bind(alias))
                assertFalse(ledger.bind(alias.copy(taskId="other")))
                assertNull(ledger.resolve("cloud","call_id","call"))
                assertEquals(listOf("t1"),db.rows("SELECT task_id||conflict_flag FROM collab_task_alias"))
                assertEquals(listOf("done","final"),db.rows("SELECT node_json FROM messages ORDER BY node_json"))
                db.execSQL("INSERT INTO messages(node_id,node_json) VALUES('after','new message')")
                db.snapshot()
            }
            open().use { db ->
                // No negotiation: legacy reader/writer keeps the same v2 schema and leaves the extension alone.
                assertEquals("2",ConversationSqlSchema.getMeta(db,"schema_version"))
                assertEquals(expected,db.snapshot())
                db.execSQL("INSERT INTO messages(node_id,node_json) VALUES('during','offline message')")
            }
            open().use { db ->
                repeat(2) { ConversationSqlSchema.initializeSchema(db) }
                val actual = db.snapshot()
                assertEquals(expected[1] + "duringoffline message",actual[1])
                assertEquals(expected.filterIndexed { i, _ -> i != 1 },actual.filterIndexed { i, _ -> i != 1 })
                assertEquals("834",ConversationSqlSchema.getMeta(db,"sync_cursor"))
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun realWindowRollsBackCardAndFinalTogetherAndNeverRevivesDeletedConversation() = runTest {
        val dir = Files.createTempDirectory("collab-window").toFile()
        val id = Uuid.parse(conversation)
        fun node(text: String, key: Uuid = Uuid.random()) = MessageNode.of(UIMessage(
            id = key, role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text(text))))
        val oldCard = node("pending", Uuid.parse(card))
        val middle = node("unrelated history")
        val answer = node("answer", Uuid.parse(visible))
        val newCard = node("completed", Uuid.parse(card))
        fun open() = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = false)
        var store = open()
        fun CollabReceipt.json() = collabJson.encodeToString(CollabReceipt.serializer(), this)
        suspend fun project(receipt: CollabReceipt, final: MessageNode?, update: MessageNode? = null) =
            Json.parseToJsonElement(store.projectCollabDelivery(receipt.json(), "cloud", "mac", "phone",
                conversation, final, update)).jsonObject
        suspend fun history() = checkNotNull(store.loadConversation(id)).messageNodes
        try {
            store.saveConversation(Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID,
                title = "test", messageNodes = listOf(oldCard, middle)))
            store.receiveCollabEvent(event.json(), "cloud", "mac", "phone", conversation)
            store.onMessageRowUpsertedForTesting = { if (it == answer.id.toString()) error("interrupted final") }
            assertFailsWith<IllegalStateException> { project(event, answer, newCard) }
            store.close()
            store = open()
            assertEquals(listOf(oldCard, middle), history())
            assertEquals(1, Json.parseToJsonElement(store.pendingCollabDeliveries("cloud", 10)).jsonArray.size)
            assertTrue(project(event, answer, newCard).getValue("inserted").jsonPrimitive.boolean)
            val saved = history()
            assertEquals(listOf(oldCard.id, middle.id, answer.id), saved.map { it.id })
            assertEquals(newCard.currentMessage, saved.first().currentMessage)
            assertEquals(middle, saved[1])
            val extra = node("answer")
            val other = event.copy(eventId = "e2", taskId = "other", deliveryId = "d2",
                cardMessageId = null, visibleMessageId = extra.currentMessage.id.toString())
            assertTrue(project(other, extra).getValue("inserted").jsonPrimitive.boolean)
            val after = node("later")
            store.saveConversation(checkNotNull(store.loadConversation(id)).copy(messageNodes = history() + after))
            assertEquals(saved + extra + after, history())
            val mapped = other.copy(eventId = "old", taskId = "old", deliveryId = "old",
                visibleMessageId = after.currentMessage.id.toString())
            store.reconcileCollabDelivery(mapped.json(), "cloud", "mac", "phone", conversation)
            assertFalse(project(mapped, after).getValue("inserted").jsonPrimitive.boolean)
            val silent = other.copy(eventId = "silent", taskId = "silent", deliveryId = "silent",
                deliveryMode = "silent", visibleMessageId = null)
            assertEquals("projected", project(silent,null).getValue("status").jsonPrimitive.content)
            assertEquals(saved + extra + after, history())
            val waiting = other.copy(taskId = "pending", eventId = "new", deliveryId = "pending",
                visibleMessageId = Uuid.random().toString())
            store.receiveCollabEvent(waiting.json(), "cloud", "mac", "phone", conversation)
            store.deleteConversation(id)
            assertEquals("orphaned", project(waiting,null).getValue("status").jsonPrimitive.content)
            assertNull(store.loadConversation(id))
        } finally { store.close(); dir.deleteRecursively() }
    }

    @Test fun unselectedCardVariantDoesNotBlockFinalAnswer() = runTest {
        val dir = Files.createTempDirectory("collab-variant").toFile()
        val store = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration=false)
        fun message(id: Uuid) = UIMessage(id=id,role=MessageRole.ASSISTANT,parts=listOf(UIMessagePart.Text("text")))
        val id = Uuid.parse(conversation)
        val original = MessageNode(messages=listOf(message(Uuid.random()), message(Uuid.parse(card))))
        val final = MessageNode.of(message(Uuid.parse(visible)))
        try {
            store.saveConversation(Conversation(id=id,assistantId=DEFAULT_ASSISTANT_ID,title="test",messageNodes=listOf(original)))
            val projected = store.projectCollabDelivery(collabJson.encodeToString(CollabReceipt.serializer(),event),
                "cloud","mac","phone",conversation,final,null)
            assertEquals(JsonPrimitive(false), Json.parseToJsonElement(projected).jsonObject["cardUpdated"])
            assertEquals(listOf(original,final),store.loadConversation(id)?.messageNodes)
        } finally { store.close(); dir.deleteRecursively() }
    }
}

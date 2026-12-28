package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import kotlinx.serialization.json.*
import kotlin.test.*

class CollabCenterTest {
    private val conversation = "00000000-0000-4000-8000-000000000001"
    private val visible = "00000000-0000-4000-8000-000000000002"
    private val now = 200 * DAY_MS
    private val start = CollabReceipt("cloud","start","task","delivery","mac","phone",conversation,"execute",
        originLedgerId="ledger",request=JsonPrimitive("request"))

    private fun database(test: CollabLedger.() -> Unit) {
        BundledSQLiteDriver().open(":memory:").use { db ->
            db.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)")
            db.execSQL("INSERT INTO meta VALUES('schema_version','2'),('sync_cursor','834')")
            db.execSQL("CREATE TABLE conversations(id TEXT PRIMARY KEY)")
            db.execSQL("INSERT INTO conversations VALUES('$conversation')")
            db.execSQL("CREATE TABLE message_ids(conversation_id TEXT,message_id TEXT)")
            ConversationSqlSchema.initializeSchema(db)
            CollabLedger(db, now).test()
        }
    }

    private fun CollabLedger.accept(event: CollabReceipt, commit: Boolean = false) = inImmediateTransaction(db) {
        receive(event,"mac","phone",conversation,commit,false) { insert, _ ->
            if (insert) db.execSQL("INSERT INTO message_ids VALUES('$conversation','${event.visibleMessageId}')")
        }
    }

    private fun CollabLedger.buckets(actor: String) =
        collabJson.parseToJsonElement(center("cloud",actor,50,0)).jsonObject.getValue("buckets").jsonObject
            .filterValues { it.jsonArray.isNotEmpty() }.keys

    private fun CollabLedger.detail(task: String = "task") =
        collabJson.parseToJsonElement(checkNotNull(detail("cloud","phone",task,0))).jsonObject

    @Test fun interruptedExtensionRestoresPrivateStateAndNeverRewindsChatOrOtherStreams() = database {
        accept(start)
        updateView("cloud","phone","task","""{"archived":true,"unread":false}""")
        assertEquals(33L, advance("cloud","phone","tasks",33))
        assertEquals(33L, advance("cloud","phone","tasks",22))
        assertEquals(0L, cursor("cloud","mac","tasks"))
        assertEquals(0L, cursor("cloud","phone","other"))
        assertEquals(0L, cursor("gateway","phone","tasks"))
        assertFails { advance("cloud","phone","tasks",-1) }
        db.execSQL("ALTER TABLE collab_participant_view_state DROP COLUMN updated_at_ms")
        db.execSQL("""CREATE TRIGGER stop_upgrade BEFORE INSERT ON meta
            WHEN NEW.key='collab_delivery_version' BEGIN SELECT RAISE(ABORT,'interrupted'); END""")
        assertFails { ConversationSqlSchema.initializeSchema(db) }
        assertFalse(CollabSchema.ready(db))
        db.execSQL("DROP TRIGGER stop_upgrade")
        ConversationSqlSchema.initializeSchema(db)
        assertEquals("1", ConversationSqlSchema.getMeta(db,CollabSchema.KEY))
        // Logical rollback to a v2 writer that does not touch the extension.
        db.execSQL("INSERT INTO conversations VALUES('during-rollback')")
        repeat(2) { ConversationSqlSchema.initializeSchema(db) }
        assertEquals(2L,query("SELECT count(*) FROM conversations") { it.step(); it.getLong(0) })
        assertEquals(33L,cursor("cloud","phone","tasks"))
        assertEquals("834",ConversationSqlSchema.getMeta(db,"sync_cursor"))
        assertEquals(setOf("archive"), buckets("phone"))
        assertEquals(JsonPrimitive(now),detail()["lastViewedAtMs"])
    }

    @Test fun previewsAndDefaultUnreadRespectHistoryAndParticipantChoices() = database {
        accept(start.copy(request = buildJsonObject { put("task", "  整理\n  " + "记录".repeat(100)) }))
        assertEquals(JsonPrimitive(false), detail()["unread"])
        assertEquals(JsonPrimitive(true), view("cloud","mac","task")!!["unread"])
        val preview = detail().getValue("requestPreview").jsonPrimitive.content
        assertTrue(preview.startsWith("整理 记录"))
        assertEquals(160, preview.length)
        accept(start.copy(eventId="r", messageKind="raw_result", visibleMessageId=visible,
            result=buildJsonObject { put("text", "回报\n完成"); put("dataBase64", "A".repeat(2000)) }), true)
        val listed = collabJson.parseToJsonElement(center("cloud","phone",10,0)).jsonObject
            .getValue("items").jsonArray.single().jsonObject
        assertEquals(JsonPrimitive("回报 完成"), listed["resultPreview"])
        assertEquals(JsonPrimitive(false), listed["unread"])
        assertEquals(JsonPrimitive(false), view("cloud","mac","task")!!["unread"])
        updateView("cloud","phone","task","""{"unread":true}""")
        assertEquals(JsonPrimitive(true), detail()["unread"])
        accept(start.copy(taskId="past",deliveryId="old",eventId="old",createdAtMs=1,deliveryMode="silent",
            messageKind="receipt",result=JsonPrimitive("A".repeat(1024))))
        assertEquals(JsonPrimitive(false), detail("past")["unread"])
        assertEquals(JsonNull, detail("past")["resultPreview"])
    }

    @Test fun silentResultIsForOwnerAndNullFieldsDoNotMaskOtherReceipts() = database {
        val event = start.copy(deliveryMode="silent")
        accept(event.copy(request=JsonNull))
        accept(event.copy(eventId="raw", messageKind="raw_result", result=JsonPrimitive("result")))
        accept(event.copy(eventId="done", messageKind="receipt", result=JsonNull), true)
        val owner = detail()
        assertEquals(JsonPrimitive("request"), owner["requestPreview"])
        assertEquals(JsonPrimitive("result"), owner["resultPreview"])
        assertEquals(JsonPrimitive(true), owner["unread"])
        assertEquals(JsonPrimitive(false), view("cloud","mac","task")!!["unread"])
    }

    @Test fun viewsAreParticipantPrivateAndBranchesRetainOnlyTheirOwnEvents() = database {
        accept(start)
        assertEquals(setOf("sent","running"), buckets("phone"))
        assertEquals(setOf("inbox","running"), buckets("mac"))
        assertNull(view("cloud","unknown","task"))
        assertNull(updateView("cloud","unknown","task","""{"unread":false}"""))
        assertTrue(buckets("unknown").isEmpty())
        val approval = start.copy(eventId="a",messageKind="approval",workItemId="w1",callId="c1",
            request=null,approvalStatus="pending",revision=3)
        accept(approval)
        accept(approval.copy(eventId="b",messageKind="progress",workItemId="w2",callId="c2",revision=2,
            approvalStatus=null,snapshot=JsonPrimitive("second")))
        assertEquals(setOf("inbox","running","pending"),buckets("mac"))
        updateView("cloud","mac","task","""{"unread":false,"archived":true}""")
        assertEquals(setOf("archive"),buckets("mac"))
        assertEquals(setOf("sent","running","pending"),buckets("phone"))
        updateView("cloud","phone","task","""{"unread":false,"lastViewedAtMs":42}""")
        accept(start.copy(eventId="result", messageKind="raw_result",workItemId="w2",
            visibleMessageId=visible,result=buildJsonObject { put("relayId","file") }),true)
        assertEquals(setOf("inbox","sent"),buckets("phone"))
        assertEquals(setOf("archive"),buckets("mac"))
        assertEquals(JsonPrimitive(false),view("cloud","mac","task")!!["unread"])
        assertEquals(JsonPrimitive(true),detail()["unread"])
        assertEquals(JsonPrimitive(42),detail()["lastViewedAtMs"])
        assertEquals(JsonPrimitive("ledger"),detail().getValue("origin").jsonObject["originLedgerId"])
        val branches = detail().getValue("branches").jsonArray.associate { it.jsonObject.getValue("workItemId").jsonPrimitive.content to it.jsonObject }
        assertEquals(setOf("w1","w2"),branches.keys)
        assertEquals(JsonNull,branches.getValue("w1")["result"])
        val second = branches.getValue("w2")
        assertEquals(JsonPrimitive("request"),second["request"])
        assertEquals(JsonPrimitive("second"),second.getValue("timeline").jsonArray.single())
        assertEquals(JsonPrimitive("file"),second.getValue("attachmentRefs").jsonArray.single())
        assertEquals(JsonPrimitive("c2"),second["callId"])
        updateView("cloud","mac","task","""{"archived":false}""")
        assertEquals(setOf("inbox"),buckets("mac"))
        assertEquals("projected",status("cloud","task",1)?.status)
    }

    @Test fun summaryCannotFallBackOrResurrectAReleasedLease() = database {
        val raw = start.copy(messageKind="raw_result",deliveryMode="summary",result=JsonPrimitive("original"),
            payloadRef="ref",state="ready")
        assertEquals("ready",accept(raw).status)
        fun claim(epoch: Long, owner: String = "phone") =
            claimSummary("cloud","task",1,"delivery",owner,epoch,"claim$epoch",now+1000)
        assertFalse(claim(1,"mac"))
        assertTrue(claim(1))
        assertFalse(claim(1))
        assertFalse(claim(2))
        assertFails { accept(raw.copy(deliveryMode="raw",visibleMessageId=visible,state="committed"),true) }
        assertFails { accept(raw.copy(messageKind="final",eventId="final",visibleMessageId=visible),true) }
        assertFalse(failSummary("cloud","task",2,"delivery","phone",1,"claim1"))
        assertTrue(failSummary("cloud","task",1,"delivery","phone",1,"claim1"))
        assertEquals("[]",pending("cloud",10))
        assertTrue("pending" in buckets("phone"))
        assertEquals(JsonPrimitive(true),detail()["retryable"])
        val final = raw.copy(eventId="final",messageKind="final",visibleMessageId=visible,
            state="committed",answerRef="summary",result=null,claimEpoch=1,claimRequestId="claim1")
        assertFails { accept(final,true) }
        assertTrue(claim(2))
        assertFalse(failSummary("cloud","task",1,"delivery","phone",1,"claim1"))
        assertFails { accept(final,true) }
        val retry = final.copy(claimEpoch=2,claimRequestId="claim2")
        repeat(10) { assertEquals(it == 0,accept(retry,true).inserted) }
        assertFalse(claim(3))
        assertFails { accept(retry.copy(deliveryMode="silent",visibleMessageId=null),true) }
        assertEquals(JsonPrimitive("original"),detail().getValue("branches").jsonArray.single().jsonObject["result"])
        assertEquals(setOf("inbox","sent"),buckets("phone"))
    }

    @Test fun pruneProtectsPendingUnconfirmedAndLiveRefsAndNeverRestoresExpiredContent() = database {
        fun raw(id: String) = start.copy(taskId=id,eventId=id,deliveryId=id,messageKind="raw_result",deliveryMode="silent",
            payloadRef="body",result=JsonPrimitive("body"),attachmentRefs=listOf("live",if (id == "old") "expired" else "protected"))
        for (id in listOf("old","active","pending","conflict")) {
            accept(raw(id).copy(missingAttachment=id=="pending"),true)
            if (id != "active") ack("cloud",id)
        }
        val alias = CollabAlias("cloud","call_id","collision","conflict","phone",conversation)
        assertTrue(bind(alias))
        assertFalse(bind(alias.copy(taskId="other")))
        val later = CollabLedger(db,now + 31 * DAY_MS)
        assertFails { later.prune("cloud",90,90,"[]") }
        assertEquals(0,prune("cloud",30,90,"[]"))
        assertEquals(1,later.prune("cloud",30,90,"""["expired","live"]"""))
        fun branch(task: String) = detail(task).getValue("branches").jsonArray.single().jsonObject
        for (id in listOf("active","pending","conflict")) {
            assertEquals(JsonPrimitive("body"),branch(id)["result"])
            assertEquals(2,branch(id).getValue("attachmentRefs").jsonArray.size)
        }
        assertEquals(JsonNull,detail("old")["resultPreview"])
        assertEquals(JsonNull,branch("old")["result"])
        assertEquals(JsonPrimitive("live"),branch("old").getValue("attachmentRefs").jsonArray.single())
        assertEquals("acked",later.accept(raw("old"),true).status)
        assertEquals("acked",later.accept(raw("old").copy(eventId="replay"),true).status)
        assertEquals(JsonNull,branch("old")["result"])
        assertEquals(1L,query("SELECT count(*) FROM collab_event_receipt WHERE delivery_id='old'") { it.step(); it.getLong(0) })
        val expired = raw("unknown").copy(deliveryMode="raw",visibleMessageId=visible,createdAtMs=now-100*DAY_MS)
        assertEquals("history",later.accept(expired,true).status)
        assertEquals("history",later.accept(expired.copy(createdAtMs=null),true).status)
        assertEquals("history",later.status("cloud","unknown",1)?.status)
        assertFalse(later.pending("cloud",10).contains("unknown"))
        assertFalse(query("SELECT 1 FROM message_ids") { it.step() })
    }

    @Test fun authoritativeClockFencesClaimsEvenWhenLocalTimeIsSkewed() = database {
        accept(start.copy(messageKind="raw_result",deliveryMode="summary",state="ready"))
        fun claim(offset: Long, epoch: Long, lease: Long) = CollabLedger(db, now + offset)
            .claimSummary("cloud","task",1,"delivery","phone",epoch,"claim$epoch",lease)
        assertTrue(claim(120_000, 1, now + 60_000))
        assertFalse(claim(120_000, 2, now + 60_000))
        assertTrue(claim(50_000, 2, now + 120_000))
        assertFalse(claim(50_000, 2, now + 180_000))
        assertFalse(claim(50_000, 1, now + 180_000))
    }

    @Test fun approvalAtSameRevisionAndLaterRunningProgressClearWaiting() = database {
        accept(start)
        fun progress(step: Long, phase: String) = start.copy(eventId="p$step",messageKind="progress",
            phase=phase,revision=step)
        accept(progress(1, "waiting_approval"))
        assertTrue("pending" in buckets("phone"))
        accept(progress(2, "running"))
        assertFalse("pending" in buckets("phone"))
        accept(progress(3, "waiting_approval"))
        accept(progress(3, "running").copy(messageKind="approval", eventId="approved",approvalStatus="approved",phase=null))
        assertEquals(JsonPrimitive("approved"), detail()["approvalStatus"])
        assertFalse("pending" in buckets("phone"))
        accept(progress(4, "cancelled"))
        assertEquals(setOf("sent"), buckets("phone"))
        assertEquals("[]", pending("cloud",10))
        assertEquals("waiting",status("cloud","task",1)?.status)
        updateView("cloud","phone","task","""{"unread":null,"archived":true}""")
        assertEquals(setOf("archive"), buckets("phone"))
    }

    @Test fun verifiedMissingFlagClearsOnlyExplicitlyAndReleasesExpiredBodies() = database {
        for (days in listOf(7,30,60)) {
            val id = "task-$days"
            val event = start.copy(taskId=id, deliveryId=id, eventId=id, messageKind="receipt",
                deliveryMode="silent",result=JsonPrimitive("body"),missingAttachment=true)
            accept(event,true)
            ack("cloud",id)
            val later = CollabLedger(db,now + (days+1) * DAY_MS)
            accept(event.copy(missingAttachment=null),true)
            assertEquals(0,later.prune("cloud",days,90,"[]"))
            accept(event.copy(missingAttachment=false),true)
            assertEquals(1,later.prune("cloud",days,90,"[]"))
            assertEquals("acked",later.accept(event,true).status)
            assertEquals(JsonNull,detail(id).getValue("branches").jsonArray.single().jsonObject["result"])
        }
    }

    @Test fun inboxMirrorsOwnerStateOnSameEventWithoutGeneratingOrRevivingReceipts() = database {
        val raw = start.copy(messageKind="raw_result",deliveryMode="summary",result=JsonPrimitive("raw"),
            phase="completed",workItemId="branch",targetConversationId="Conv_Case_1")
        fun sync(state: String, failed: Boolean = false) {
            val event = raw.copy(state=state,summaryFailed=failed)
            inImmediateTransaction(db) {
                receive(event,"phone","mac","Conv_Case_1",false,false,true) { _, _ -> error("inbox write") }
            }
            val item = checkNotNull(view("cloud","mac","task"))
            assertEquals(JsonPrimitive(state), item["state"])
            assertEquals(JsonPrimitive(failed), item["summaryFailed"])
            assertEquals(failed, "pending" in buckets("mac"))
            assertEquals(!failed && state in setOf("ready","claimed","prepared"), "running" in buckets("mac"))
            assertEquals("[]",pending("cloud",10))
        }
        sync("ready")
        sync("claimed")
        sync("ready",true)
        sync("claimed")
        sync("prepared")
        sync("committed")
        sync("projected")
        sync("acked")
        assertEquals("Conv_Case_1",resolve("cloud","work_item_id","branch")?.targetConversationId)
        assertEquals(1L,query("SELECT count(*) FROM collab_event_receipt") { it.step(); it.getLong(0) })
        assertFails { sync("unknown") }
        assertEquals("acked",status("cloud","task",1)?.status)
    }

    @Test fun acknowledgedInboxIgnoresStaleRelayLossAndPrunesOnlyItsBody() = database {
        val event = start.copy(messageKind="raw_result",state="acked",missingAttachment=true,
            result=JsonPrimitive("body"),attachmentRefs=listOf("live"))
        repeat(2) {
            receive(event,"phone","mac",conversation,false,false,true) { _, _ -> error("inbox wrote chat") }
        }
        // Also cover a stale bit left on disk by an older executor.
        write("UPDATE collab_delivery_projection SET missing_attachment=1 WHERE delivery_id='delivery'")
        assertEquals(setOf("inbox"),buckets("mac"))
        assertEquals(JsonPrimitive(false),detail()["missingAttachment"])
        val later = CollabLedger(db,now + 31 * DAY_MS)
        assertEquals(1,later.prune("cloud",30,90,"[]"))
        val branch = detail().getValue("branches").jsonArray.single().jsonObject
        assertEquals(JsonNull,branch["result"])
        assertEquals(JsonPrimitive("live"),branch.getValue("attachmentRefs").jsonArray.single())
        assertEquals("acked",later.status("cloud","task",1)?.status)
        assertEquals(1L,query("SELECT count(*) FROM collab_event_receipt") { it.step(); it.getLong(0) })
    }

    @Test fun missingAttachmentReplayUpdatesOnlyTheUnprojectedReceipt() = database {
        val raw = start.copy(messageKind="raw_result",payloadRef="ref",visibleMessageId=visible)
        accept(raw)
        repeat(2) { accept(raw.copy(missingAttachment=true)) }
        assertEquals(JsonPrimitive(true),detail()["missingAttachment"])
        assertTrue("pending" in buckets("phone"))
        assertEquals(1,collabJson.parseToJsonElement(pending("cloud",10)).jsonArray.size)
        accept(raw.copy(missingAttachment=false))
        assertFalse("pending" in buckets("phone"))
        assertTrue(accept(raw,true).inserted)
        accept(raw.copy(missingAttachment=true))
        assertEquals("projected",status("cloud","task",1)?.status)
        assertEquals(JsonPrimitive(false),detail()["missingAttachment"])
    }
}

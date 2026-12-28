package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import kotlin.time.Clock
import kotlin.uuid.Uuid

/** Paired transport and participant checks belong to the authenticated receiver, never to the wire payload. */
@Serializable
internal data class CollabReceipt(
    val realm: String, val eventId: String, val taskId: String, val deliveryId: String,
    val sourceDeviceId: String, val originDeviceId: String, val targetConversationId: String,
    val messageKind: String, val resultVersion: Int = 1, val revision: Long = 0,
    val owner: String = originDeviceId, val scope: String = "collaboration", val deliveryMode: String = "raw",
    val anchorMessageId: String? = null, val originLedgerId: String? = null, val payloadRef: String? = null,
    val answerRef: String? = null, val claimEpoch: Long = 0, val leaseUntilMs: Long? = null,
    val visibleMessageId: String? = null, val cardMessageId: String? = null,
    val state: String? = null, val createdAtMs: Long? = null, val claimRequestId: String? = null,
    val workItemId: String? = null, val callId: String? = null, val roundtripId: String? = null,
    val request: JsonElement? = null, val snapshot: JsonElement? = null, val result: JsonElement? = null,
    val attachmentRefs: List<String> = emptyList(), val phase: String? = null,
    val summaryFailed: Boolean? = null,
    val approvalStatus: String? = null, val missingAttachment: Boolean? = null, val errorCode: String? = null,
)

@Serializable
internal data class CollabProjectionResult(
    val status: String, val deliveryId: String, val visibleMessageId: String? = null,
    val inserted: Boolean = false, val cardUpdated: Boolean = false,
)

@Serializable
internal data class CollabAlias(
    val realm: String, val aliasType: String, val aliasValue: String, val taskId: String,
    val originDeviceId: String, val targetConversationId: String, val anchorMessageId: String? = null,
)

internal val collabJson = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

/** Normalize the negotiated envelope and the local legacy adapter's flat receipt before taking the write lock. */
internal fun decodeCollabReceipt(json: String, verifiedRealm: String): CollabReceipt {
    val fields = collabJson.parseToJsonElement(json).jsonObject
    require(fields["realm"] == JsonPrimitive(verifiedRealm))
    fun supported(feature: JsonElement) = feature is JsonPrimitive && feature.isString &&
        feature.content in setOf("collab_delivery_v1", "summary", "collab_center_v1")
    fields["requiredVersion"]?.let { require(it == JsonNull || it == JsonPrimitive(1)) }
    fields["requiredFeature"]?.let { require(it == JsonNull || supported(it)) }
    fields["requiredFeatures"]?.let { require(it == JsonNull || it is JsonArray && it.all(::supported)) }
    val origin = fields["origin"]?.jsonObject
    val normalized = fields.toMutableMap()
    fun mapField(key: String, value: JsonElement?) {
        if (value == null || value == JsonNull) return
        require(key !in normalized || normalized[key] == value)
        normalized[key] = value
    }
    mapField("originDeviceId", origin?.get("deviceId"))
    mapField("targetConversationId", origin?.get("conversationId"))
    mapField("anchorMessageId", origin?.get("anchorMessageId"))
    mapField("originLedgerId", origin?.get("originLedgerId"))
    fields["aliases"]?.jsonObject?.let { aliases ->
        for (key in listOf("workItemId", "callId", "roundtripId")) mapField(key, aliases[key])
    }
    mapField("sourceDeviceId", fields["executor"])
    mapField("payloadRef", fields["resultRef"])
    return collabJson.decodeFromJsonElement(JsonObject(normalized))
}

internal fun SQLiteStatement.optional(i: Int) = if (isNull(i)) null else getText(i)

/** All mutations are made on the conversation pool's writer in its immediate transaction. */
internal class CollabLedger(
    val db: SQLiteConnection,
    val now: Long = Clock.System.now().toEpochMilliseconds(),
) {
    fun <T> query(sql: String, vararg args: Any?, read: (SQLiteStatement) -> T): T =
        db.prepare(sql).use { row ->
            args.forEachIndexed { i, value ->
                when (value) {
                    null -> row.bindNull(i + 1)
                    is Number -> row.bindLong(i + 1, value.toLong())
                    is String -> row.bindText(i + 1, value)
                    else -> error("Unsupported binding")
                }
            }
            read(row)
        }

    fun write(sql: String, vararg args: Any?) = query(sql, *args) { it.step(); Unit }


    fun bind(alias: CollabAlias): Boolean = with(alias) {
        require(aliasType in setOf("roundtrip_id", "call_id", "work_item_id", "handoff_id", "request_id", "client_msg_id"))
        require(listOf(realm, aliasValue, taskId, originDeviceId, targetConversationId).none { it.isBlank() })
        val conversation = try {
            Uuid.parse(targetConversationId).toString()
        } catch (_: IllegalArgumentException) {
            targetConversationId
        }
        write("""INSERT INTO collab_task_alias(realm,alias_type,alias_value,task_id,origin_device_id,
            target_conversation_id,anchor_message_id,created_at_ms,updated_at_ms) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(realm,alias_type,alias_value) DO UPDATE SET conflict_flag=1,updated_at_ms=excluded.updated_at_ms
            WHERE task_id<>excluded.task_id OR origin_device_id<>excluded.origin_device_id
            OR target_conversation_id<>excluded.target_conversation_id OR anchor_message_id IS NOT excluded.anchor_message_id""",
            realm, aliasType, aliasValue, taskId, originDeviceId, conversation, anchorMessageId, now, now)
        resolve(realm, aliasType, aliasValue) != null
    }

    fun resolve(realm: String, type: String, value: String): CollabAlias? =
        query("""SELECT task_id,origin_device_id,target_conversation_id,anchor_message_id FROM collab_task_alias
            WHERE realm=? AND alias_type=? AND alias_value=? AND conflict_flag=0""", realm, type, value) {
            if (it.step()) CollabAlias(realm, type, value, it.getText(0), it.getText(1), it.getText(2), it.optional(3)) else null
        }

    fun status(realm: String, task: String, version: Int): CollabProjectionResult? =
        query("""SELECT CASE WHEN history_only=1 THEN 'history' ELSE state END,delivery_id,visible_message_id
            FROM collab_delivery_projection
            WHERE realm=? AND task_id=? AND result_version=?""", realm, task, version) {
            if (it.step()) CollabProjectionResult(it.getText(0), it.getText(1), it.optional(2)) else null
        }

    fun orphan(conversation: String) {
        write("""UPDATE collab_delivery_projection SET state='orphaned',updated_at_ms=?
            WHERE target_conversation_id=? AND state NOT IN ('acked','orphaned')""", now, conversation)
        write("""UPDATE collab_event_receipt SET status='orphaned',updated_at_ms=?
            WHERE target_conversation_id=? AND status IN ('received','processing')""", now, conversation)
    }

    fun ack(realm: String, deliveryId: String) {
        write("""UPDATE collab_delivery_projection SET state='acked',acked_at_ms=?,updated_at_ms=?
            WHERE realm=? AND delivery_id=? AND state='projected'""", now, now, realm, deliveryId)
    }

    fun pending(realm: String, limit: Int): String = query(
        """SELECT r.event_id,r.task_id,r.result_version,r.delivery_id,r.target_conversation_id,
               r.payload_ref,p.state,r.source_device_id,r.message_kind,r.revision,p.visible_message_id,p.card_message_id,
               p.delivery_mode,p.claim_epoch
           FROM collab_event_receipt r JOIN collab_delivery_projection p ON p.delivery_id=r.delivery_id
           WHERE r.realm=? AND p.summary_failed=0 AND (r.status IN ('received','processing') OR
               (p.state='projected' AND p.projected_at_ms IS NOT NULL AND r.rowid=(SELECT min(rowid) FROM collab_event_receipt
                   WHERE delivery_id=p.delivery_id AND message_kind IN ('raw_result','final','receipt'))))
           ORDER BY r.rowid LIMIT ?""", realm, limit.coerceIn(1, 200),
    ) { row ->
        buildJsonArray {
            while (row.step()) add(buildJsonObject {
                put("eventId", row.getText(0))
                put("taskId", row.getText(1))
                put("resultVersion", row.getLong(2))
                put("deliveryId", row.getText(3))
                put("targetConversationId", row.getText(4))
                put("payloadRef", row.optional(5))
                put("state", row.getText(6))
                put("sourceDeviceId", row.getText(7))
                put("messageKind", row.getText(8))
                put("revision", row.getLong(9))
                put("visibleMessageId", row.optional(10))
                put("cardMessageId", row.optional(11))
                put("deliveryMode", row.getText(12))
                put("claimEpoch", row.getLong(13))
            })
        }.toString()
    }

    private fun message(conversation: String, id: String): Boolean =
        query("SELECT 1 FROM message_ids WHERE conversation_id=? AND message_id=?", conversation, id) { it.step() }

    fun receive(
        receipt: CollabReceipt, verifiedSource: String, localDevice: String, verifiedConversation: String,
        committed: Boolean, reconcile: Boolean, inbox: Boolean = false, writeNodes: (Boolean, Boolean) -> Unit,
    ): CollabProjectionResult = with(receipt) {
        val conversation = if (inbox) {
            require(!committed && sourceDeviceId == localDevice && verifiedSource == owner && owner != localDevice)
            require(visibleMessageId == null && cardMessageId == null)
            require(targetConversationId == verifiedConversation && targetConversationId.isNotBlank() &&
                targetConversationId.length <= 256 && targetConversationId.none(Char::isISOControl))
            require(state == null || state in setOf("waiting","ready","claimed","prepared","committed","projected","acked","orphaned"))
            targetConversationId
        } else {
            require(sourceDeviceId == verifiedSource && owner == localDevice)
            val id = Uuid.parse(targetConversationId)
            require(id == Uuid.parse(verifiedConversation))
            id.toString()
        }
        require(owner == originDeviceId && scope == "collaboration")
        require(listOf(realm, eventId, taskId, deliveryId, sourceDeviceId, owner).none { it.isBlank() })
        require(resultVersion > 0 && claimEpoch >= 0 && revision >= 0 && deliveryMode in setOf("raw","summary","silent"))
        require(messageKind in setOf("execute","progress","approval","raw_result","receipt","final","control"))
        val visible = visibleMessageId?.let { Uuid.parse(it).toString() }
        val card = cardMessageId?.let { Uuid.parse(it).toString() }
        require(card == null || card != visible)
        require(deliveryMode != "silent" || visible == null)
        if (committed && deliveryMode == "summary" && !reconcile) {
            require(messageKind == "final" && state in setOf("committed","projected","acked") &&
                claimEpoch > 0 && !claimRequestId.isNullOrBlank() && !answerRef.isNullOrBlank())
        }
        if (committed && !reconcile && state != null) require(state in setOf("committed", "projected", "acked"))
        val exists = inbox || query("SELECT 1 FROM conversations WHERE id=?", conversation) { it.step() }
        var pruned = false
        val binding = query("""SELECT delivery_id,owner_device_id,origin_device_id,target_conversation_id,
            delivery_mode,anchor_message_id,origin_ledger_id,state,visible_message_id,card_message_id,claim_epoch,claim_request_id,summary_failed,pruned_at_ms,history_only
            FROM collab_delivery_projection WHERE realm=? AND task_id=? AND result_version=?""",
            realm,taskId,resultVersion) { row ->
            if (!row.step()) null else {
                require(row.getText(0) == deliveryId && row.getText(1) == owner && row.getText(2) == originDeviceId &&
                    row.getText(3) == conversation && row.getText(4) == deliveryMode && row.optional(5) == anchorMessageId &&
                    row.optional(6) == originLedgerId && (card == null || row.optional(9) == null || card == row.optional(9)))
                pruned = !row.isNull(13)
                if (row.getLong(14) == 1L) return@query CollabProjectionResult("history", deliveryId)
                if (row.getText(7) !in setOf("acked","projected","orphaned")) {
                    if (committed && deliveryMode == "summary" && claimEpoch == row.getLong(10)) {
                        require(row.getLong(12) == 0L && (row.isNull(11) || row.getText(11) == claimRequestId))
                    }
                    if (committed) require(claimEpoch >= row.getLong(10))
                    if (visible != null && row.optional(8) != null) require(visible == row.getText(8))
                    if (committed && !reconcile && row.optional(9) != null) require(card == row.getText(9))
                }
                CollabProjectionResult(row.getText(7), deliveryId, row.optional(8))
            }
        }
        if (binding?.status == "history") return binding
        val historical = binding == null && createdAtMs != null && createdAtMs < now - historyDays(realm) * DAY_MS
        if (binding == null) {
            require(!query("""SELECT 1 FROM collab_delivery_projection WHERE delivery_id=? OR
                (realm=? AND task_id=? AND (owner_device_id<>? OR target_conversation_id<>?))""",
                deliveryId, realm, taskId, owner, conversation) { it.step() })
            if (!inbox && !historical && exists && anchorMessageId != null) require(message(conversation, anchorMessageId.lowercase()))
        }
        val seen = query("""SELECT task_id,result_version,source_device_id,target_conversation_id,delivery_id,
            message_kind,revision,status,payload_ref FROM collab_event_receipt WHERE realm=? AND event_id=?""",realm,eventId) { row ->
            if (!row.step()) null else {
                require(row.getText(0) == taskId && row.getLong(1) == resultVersion.toLong() &&
                    row.getText(2) == sourceDeviceId && row.getText(3) == conversation && row.getText(4) == deliveryId &&
                    row.getText(5) == messageKind && row.getLong(6) == revision && (pruned || row.optional(8) == payloadRef))
                row.getText(7)
            }
        }
        if (pruned || seen == "orphaned") return checkNotNull(binding)
        if (missingAttachment == false && binding != null) {
            write("UPDATE collab_delivery_projection SET missing_attachment=0 WHERE delivery_id=? AND missing_attachment=1",
                deliveryId)
        } else if (missingAttachment == true && seen in setOf("received","processing") && !inbox && !committed) {
            // A download can fail after admission. Reuse the verified receipt without replaying projection.
            write("""UPDATE collab_delivery_projection SET missing_attachment=1,updated_at_ms=?
                WHERE delivery_id=? AND missing_attachment=0 AND state IN ('waiting','ready','claimed','prepared','committed')""",
                now,deliveryId)
        }
        if (seen == "completed" && !inbox) return checkNotNull(binding)
        if (binding == null) write("""INSERT INTO collab_delivery_projection(realm,task_id,result_version,delivery_id,
            owner_device_id,origin_device_id,origin_ledger_id,target_conversation_id,anchor_message_id,delivery_mode,
            claim_epoch,lease_until_ms,state,card_message_id,visible_message_id,created_at_ms,updated_at_ms,history_only)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'waiting',?,?,?,?,?)""",realm,taskId,resultVersion,deliveryId,owner,
            originDeviceId,originLedgerId,conversation,anchorMessageId,deliveryMode,claimEpoch,leaseUntilMs,card,visible,createdAtMs ?: now,now,if (historical) 1 else 0)
        if (seen == null) write("""INSERT INTO collab_event_receipt(realm,event_id,task_id,result_version,revision,
            message_kind,scope,source_device_id,target_conversation_id,anchor_message_id,delivery_id,payload_ref,
            status,created_at_ms,updated_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,'received',?,?)""",
            realm,eventId,taskId,resultVersion,revision,messageKind,scope,sourceDeviceId,conversation,
            anchorMessageId,deliveryId,payloadRef,now,now)
        fun complete() = write("UPDATE collab_event_receipt SET status='completed',updated_at_ms=? WHERE realm=? AND event_id=?",
            now,realm,eventId)
        if (historical) {
            recordDetail(receipt, bindAliases = false)
            complete()
            return CollabProjectionResult("history",deliveryId)
        }
        if (!exists || binding?.status == "orphaned") {
            if (!exists) orphan(conversation)
            else write("UPDATE collab_event_receipt SET status='orphaned' WHERE realm=? AND event_id=?",realm,eventId)
            return CollabProjectionResult("orphaned", deliveryId)
        }
        if (!inbox && binding != null && binding.status in setOf("projected","acked") ||
            query("""SELECT 1 FROM collab_delivery_projection WHERE realm=? AND task_id=? AND result_version>?
                AND state IN ('projected','acked')""",realm,taskId,resultVersion) { it.step() }) {
            complete()
            return binding ?: CollabProjectionResult("superseded", deliveryId)
        }
        if (seen == null) recordDetail(receipt)
        val terminal = messageKind in setOf("raw_result","final","receipt")
        if (seen == null && terminal && !query("""SELECT 1 FROM collab_event_receipt WHERE delivery_id=?
            AND event_id<>? AND message_kind IN ('raw_result','final','receipt')""",deliveryId,eventId) { it.step() }) {
            write("""UPDATE collab_participant_view_state SET unread=1,updated_at_ms=?
                WHERE realm=? AND participant_id=? AND task_id=?""", now,realm,owner,taskId)
        }
        if (!committed) {
            val progress = messageKind == "progress" || messageKind == "approval"
            val allowEqual = messageKind == "approval" && approvalStatus != null
            val stale = progress && query("""SELECT 1 FROM collab_event_receipt WHERE delivery_id=?
                AND (revision>? OR (revision=? AND ?=0)) AND event_id<>? AND message_kind IN ('progress','approval')""",
                deliveryId, revision, revision, if (allowEqual) 1 else 0, eventId) { it.step() }
            if (inbox) {
                if (!stale) mirrorInbox(receipt, terminal)
                complete()
                return checkNotNull(status(realm,taskId,resultVersion))
            }
            if (progress) {
                if (!stale && (binding == null || binding.status == "waiting")) {
                    updatePhase(receipt,false)
                    if (phase == "cancelled" || phase == null &&
                        (snapshot as? JsonObject)?.get("phase") == JsonPrimitive("cancelled")) {
                        write("""UPDATE collab_event_receipt SET status='completed',updated_at_ms=?
                            WHERE delivery_id=? AND status IN ('received','processing')""", now, deliveryId)
                    }
                }
                complete()
                return CollabProjectionResult(if (stale) "stale" else "progress", deliveryId)
            }
            if (seen == null && (binding == null || binding.status == "waiting")) updatePhase(receipt, terminal)
            if (deliveryMode == "summary" && messageKind == "raw_result") {
                write("""UPDATE collab_delivery_projection SET state='ready',raw_result_ref=?
                    WHERE delivery_id=? AND state='waiting'""", payloadRef, deliveryId)
                return checkNotNull(status(realm,taskId,resultVersion))
            }
            write("""UPDATE collab_delivery_projection SET visible_message_id=COALESCE(visible_message_id,?),
                card_message_id=COALESCE(card_message_id,?),claim_epoch=MAX(claim_epoch,?),updated_at_ms=?
                WHERE delivery_id=? AND state='waiting'""", visible, card, claimEpoch, now, deliveryId)
            return CollabProjectionResult("received",deliveryId,visible)
        }
        require(messageKind == "final" || messageKind == "raw_result" && deliveryMode != "summary" ||
            messageKind == "receipt" && deliveryMode == "silent")
        updatePhase(receipt, true)
        require((deliveryMode == "silent") == (visible == null))
        val insert = visible != null && !message(conversation,visible)
        if (reconcile) require(!insert)
        if (!insert && visible != null) {
            require(query("""SELECT 1 FROM messages WHERE conversation_id=? AND selected_message_id=?
                AND role='ASSISTANT'""", conversation, visible) { it.step() })
        }
        if (visible != null) require(!query("""SELECT 1 FROM collab_delivery_projection
            WHERE target_conversation_id=? AND visible_message_id=? AND delivery_id<>? AND state IN ('projected','acked')""",
            conversation,visible,deliveryId) { it.step() })
        val update = !reconcile && card != null &&
            query("SELECT 1 FROM messages WHERE conversation_id=? AND selected_message_id=?", conversation, card) { it.step() }
        if (insert || update) writeNodes(insert,update)
        write("""UPDATE collab_delivery_projection SET state='projected',raw_result_ref=COALESCE(raw_result_ref,?),answer_ref=?,summary_failed=0,
            visible_message_id=?,card_message_id=COALESCE(card_message_id,?),claim_epoch=?,lease_until_ms=NULL,
            committed_at_ms=?,projected_at_ms=?,updated_at_ms=? WHERE delivery_id=?""",payloadRef,answerRef,
            visible,card,claimEpoch,now,now,now,deliveryId)
        write("""UPDATE collab_event_receipt SET status='completed',updated_at_ms=? WHERE delivery_id=?
            AND status IN ('received','processing')""", now,deliveryId)
        CollabProjectionResult("projected",deliveryId,visible,insert,update)
    }
}

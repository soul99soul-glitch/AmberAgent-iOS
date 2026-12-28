package app.amber.core.storage.conversation.sqlite

import kotlinx.serialization.json.*

/** Keep the actual branch payload on its receipt. Opaque P0 recovery refs remain unchanged. */
internal fun CollabLedger.recordDetail(event: CollabReceipt, bindAliases: Boolean = true) = with(event) {
    if (bindAliases) for ((type, value) in listOf("work_item_id" to workItemId, "call_id" to callId, "roundtrip_id" to roundtripId)) {
        if (!value.isNullOrBlank()) bind(CollabAlias(realm,type,value,taskId,originDeviceId,targetConversationId,anchorMessageId))
    }
    val body = buildJsonObject {
        request?.let { put("request", it) }
        snapshot?.let { put("snapshot", it) }
        result?.let { put("result", it) }
    }
    val refs = attachmentRefs.toMutableSet()
    fun collect(value: JsonElement) {
        when (value) {
            is JsonArray -> value.forEach(::collect)
            is JsonObject -> {
                (value["relayId"] as? JsonPrimitive)?.takeIf { it.isString }?.let { refs.add(it.content) }
                value.values.forEach(::collect)
            }
            else -> Unit
        }
    }
    collect(body)
    write("""UPDATE collab_event_receipt SET work_item_id=?,call_id=?,detail_json=?,attachment_refs=?,error_code=?
        WHERE realm=? AND event_id=?""", workItemId, callId, body.takeIf { it.isNotEmpty() }?.toString(),
        refs.takeIf { it.isNotEmpty() }?.let { collabJson.encodeToString(it.toList()) }, errorCode, realm, eventId)
}

internal fun CollabLedger.updatePhase(event: CollabReceipt, terminal: Boolean) = with(event) {
    val currentPhase = phase ?: (snapshot as? JsonObject)?.get("phase")?.jsonPrimitive?.contentOrNull
    val approval = approvalStatus ?: when {
        terminal -> null
        messageKind == "approval" || currentPhase == "waiting_approval" -> "pending"
        else -> null
    }
    write("""UPDATE collab_delivery_projection SET phase=COALESCE(?,phase),
        approval_status=COALESCE(?,CASE WHEN approval_status='pending' AND
            (?=1 OR (phase='waiting_approval' AND ? IN ('running','completed','failed','cancelled')))
            THEN NULL ELSE approval_status END),
        missing_attachment=COALESCE(?,missing_attachment),
        updated_at_ms=? WHERE delivery_id=?""",
        currentPhase ?: if (terminal) "completed" else null, approval, if (terminal) 1 else 0, currentPhase,
        missingAttachment?.let { if (it) 1 else 0 }, now, deliveryId)
}

// An executor can receive the same business event at several stages of the owner's delivery.
// Keep the receipt immutable, including its payload, and mirror only the verified snapshot.
internal fun CollabLedger.mirrorInbox(event: CollabReceipt, terminal: Boolean) = with(event) {
    write("""UPDATE collab_delivery_projection SET state=COALESCE(?,state),
        summary_failed=COALESCE(?,summary_failed),claim_epoch=MAX(claim_epoch,?),
        acked_at_ms=CASE WHEN ?='acked' THEN COALESCE(acked_at_ms,?) ELSE acked_at_ms END
        WHERE delivery_id=? AND claim_epoch<=? AND (state NOT IN ('acked','projected','committed')
            OR state=? OR ?='acked' OR (state='committed' AND ?='projected'))""",
        state, summaryFailed?.let { if (it) 1 else 0 }, claimEpoch, state, now, deliveryId, claimEpoch, state, state, state)
    if (query("SELECT changes()") { it.step() && it.getLong(0) == 1L }) {
        updatePhase(if (state == "acked") event.copy(missingAttachment = false) else event, terminal)
    }
}

// Only mirror a verified authority claim. A successful transition starts at most one local
// generation. Recovery of an already committed answer does not need a new lease.
internal fun CollabLedger.claimSummary(
    realm: String, task: String, version: Int, id: String, owner: String,
    epoch: Long, request: String, leaseUntil: Long,
): Boolean {
    require(request.isNotBlank() && epoch > 0 && leaseUntil > 0)
    // Both lease timestamps come from the authority. The local clock only dates the write.
    write("""UPDATE collab_delivery_projection SET state='claimed',claim_epoch=?,claim_request_id=?,
        lease_until_ms=?,summary_failed=0,updated_at_ms=?
        WHERE realm=? AND task_id=? AND result_version=? AND delivery_id=? AND owner_device_id=?
        AND delivery_mode='summary' AND claim_epoch<?
        AND (state='ready' OR (state='claimed' AND lease_until_ms<?))
        AND NOT EXISTS(SELECT 1 FROM collab_delivery_projection WHERE realm=? AND task_id=? AND result_version>?)""",
        epoch, request, leaseUntil, now, realm, task, version, id, owner, epoch, leaseUntil, realm, task, version)
    return query("SELECT changes()") { it.step() && it.getLong(0) == 1L }
}

internal fun CollabLedger.failSummary(
    realm: String, task: String, version: Int, id: String, owner: String, epoch: Long, request: String,
): Boolean {
    write("""UPDATE collab_delivery_projection SET state='ready',claim_request_id=NULL,
        lease_until_ms=NULL,summary_failed=1,updated_at_ms=? WHERE realm=? AND task_id=? AND result_version=?
        AND delivery_id=? AND owner_device_id=? AND delivery_mode='summary' AND state='claimed'
        AND claim_epoch=? AND claim_request_id=?""", now, realm, task, version, id, owner, epoch, request)
    return query("SELECT changes()") { it.step() && it.getLong(0) == 1L }
}

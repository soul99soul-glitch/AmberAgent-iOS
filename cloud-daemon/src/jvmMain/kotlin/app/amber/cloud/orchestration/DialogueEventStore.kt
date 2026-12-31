package app.amber.cloud.orchestration

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.execSQL
import app.amber.cloud.gateway.ReportDeliveryStore
import app.amber.cloud.gateway.ReportAliases
import app.amber.cloud.gateway.ReportOrigin
import app.amber.cloud.gateway.ReportStart
import app.amber.cloud.gateway.recordAttachments
import kotlinx.serialization.json.encodeToJsonElement
import app.amber.cloud.channel.ChannelKind
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.proactive.DeviceContextPrepTriggerSource
import app.amber.cloud.proactive.SelfWakeupNote
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.util.UUID

const val DIALOGUE_CONTRACT_SCHEMA_VERSION: Int = 1
const val DIALOGUE_FEATURE_REPLY_REF_V1: String = "reply-ref-v1"
const val DIALOGUE_FEATURE_REACTION_V1: String = "reaction-v1"
const val DIALOGUE_FEATURE_ATTACHMENTS_V1: String = "attachments-v1"
const val DEFAULT_CLOUD_ORIGIN_LEDGER_ID: String = "cloud-main"

@Serializable data class DialogueAttachmentInput(
    val relayId: String? = null,
    val mimeType: String = "",
    val filename: String? = null,
    val dataBase64: String? = null,
    val caption: String? = null,
)

@Serializable data class DialogueAttachmentMeta(
    val relayId: String? = null,
    val mimeType: String,
    val filename: String? = null,
    val byteSize: Long = 0L,
    val caption: String? = null,
)

val MESSAGE_REACTION_WHITELIST: Set<String> = setOf("👍", "🫶", "🎉", "❤️")
val PROACTIVE_MESSAGE_REACTION_WHITELIST: Set<String> = setOf("👍", "👎", "🫶", "🎉", "❤️")

// Java 21 Unicode properties. One grapheme alone would also accept letters and bare digits.
private const val EMOJI_BASE = """[\p{IsEmoji}&&[^0-9#*\x{1F1E6}-\x{1F1FF}\p{IsEmoji_Modifier}]]"""
private const val EMOJI_PART = """(?:\p{IsEmoji_Modifier_Base}\uFE0F?\p{IsEmoji_Modifier}|$EMOJI_BASE\uFE0F?)"""
private val agentEmoji = Regex(
    """(?:[0-9#*]\uFE0F?\u20E3|[\x{1F1E6}-\x{1F1FF}]{2}|🏴[\x{E0061}-\x{E007A}]+\x{E007F}|$EMOJI_PART(?:\u200D$EMOJI_PART)*)"""
)
private val singleGrapheme = Regex("""\X""")
internal fun isSingleAgentEmoji(value: String): Boolean =
    singleGrapheme.matches(value) && agentEmoji.matches(value)

@Serializable data class DialogueReplyTo(
    val conversationId: String,
    val originLedgerId: String,
    val eventId: String,
    val role: String = "user",
    val preview: String = "",
)

internal fun DialogueReplyTo.promptContext(): String {
    fun escape(text: String) = text.replace("&", "&amp;").replace("<", "&lt;")
        .replace(">", "&gt;").replace("\"", "&quot;")
    return "\n\n<reply_context role=\"" + escape(role) + "\" eventId=\"" + escape(eventId) +
        "\">" + escape(preview) + "</reply_context>"
}

@Serializable data class DialogueReplyRefInput(
    val conversationId: String,
    val originLedgerId: String,
    val eventId: String,
)

@Serializable data class DialogueReactionTarget(
    val conversationId: String,
    val originLedgerId: String,
    val eventId: String,
)

@Serializable data class DialogueReactionRequest(
    val conversationId: String,
    val originLedgerId: String,
    val requestId: String,
    val baseSeq: Long = 0L,
    val emoji: String?,
)

@Serializable data class DialogueReactionResult(
    val target: DialogueReactionTarget,
    val conversationId: String,
    val originLedgerId: String,
    val eventId: String,
    val actor: String,
    val emoji: String? = null,
    val seq: Long = 0L,
    val updatedAtMs: Long = 0L,
    val replayed: Boolean = false,
    val unchanged: Boolean = false,
    val reactionEventId: String? = null,
)

object DialogueEventKinds {
    const val USER_MESSAGE = "user_message"
    const val FOLLOWUP = "followup"
    const val STOP_REQUESTED = "stop_requested"
    const val INPUT_CONSUMED = "input_consumed"
    const val INPUT_CANCELLED = "input_cancelled"
    const val ASSISTANT_REPLY = "assistant_reply"
    const val PROCESS_EVENT = "process_event"
    const val TASK_RESULT = "task_result"
    const val RUN_STARTED = "run_started"
    const val RUN_FINISHED = "run_finished"
    const val RUN_HANDOFF = "run_handoff"
    const val LEDGER_IMPORTED = "ledger_imported"
    const val STOP_TOO_LATE = "stop_too_late"
    const val PROACTIVE_MESSAGE = "proactive_message"
    const val MESSAGE_REACTION = "message_reaction"
}

@Serializable data class ProactiveEventMeta(
    val signalId: String,
    val topicKey: String,
    val category: String,
    val title: String,
    val urgency: String = "normal",
    val silent: Boolean = false,
    val sourceLabel: String = "",
    val actions: List<String> = listOf("act", "snooze", "mute"),
    val checkPrompt: String? = null,
    val wakeupId: String? = null,
    val originSignalId: String? = null,
    val expiresAtMs: Long? = null,
)

@Serializable data class DialogueInput(
    val id: String,
    val deviceId: String,
    val requestId: String,
    val kind: String,
    val text: String,
    val topicId: String,
    val workItemId: String? = null,
    val replyAddress: ImAddress? = null,
    val sourceMessageId: String? = null,
    val senderId: String? = null,
    val threadId: String? = null,
    val createdAtMs: Long? = null,
    val routerPlanId: String? = null,
    val directWorkItemIds: List<String>? = null,
    val conversationId: String? = null,
    val executorKind: String? = null,
    val executorId: String? = null,
    val epoch: Long? = null,
    val parentRunId: String? = null,
    val observedSeq: Long? = null,
    val ledgerId: String? = null,
    val replyTo: DialogueReplyTo? = null,
    val attachments: List<DialogueAttachmentMeta>? = null,
    val schemaVersion: Int = DIALOGUE_CONTRACT_SCHEMA_VERSION,
    // Stored at admission so a legacy retry can distinguish a rejected input from one cancelled later.
    internal val closedOnArrival: Boolean = false,
    val privateAudienceOnly: Boolean = false,
    val mailConsentReceipt: String? = null,
    val historyDeviceId: String? = null,
    internal val collabDelivery: Boolean = false,
)

@Serializable data class DialogueReceipt(
    val eventId: String,
    val requestId: String,
    val topicId: String,
    val workItemIds: List<String>,
    val state: String,
    val replayed: Boolean = false,
    val soulRevision: Long = 0L,
    val conversationId: String? = null,
    val executorKind: String? = null,
    val executorId: String? = null,
    val epoch: Long? = null,
    val causedByInputId: String? = null,
    val causedByRequestId: String? = null,
    val parentRunId: String? = null,
    val observedSeq: Long? = null,
    val ledgerId: String? = null,
    val originLedgerId: String? = null,
    val replyTo: DialogueReplyTo? = null,
    val outcomeUnknown: Boolean = false,
    val schemaVersion: Int = DIALOGUE_CONTRACT_SCHEMA_VERSION,
)

@Serializable data class DialogueEvent(
    val id: String,
    val kind: String,
    val role: String,
    val text: String,
    val topicId: String,
    val workItemId: String? = null,
    val outcome: String? = null,
    val seq: Long = 0,
    val conversationId: String? = null,
    val executorKind: String? = null,
    val executorId: String? = null,
    val epoch: Long? = null,
    val causedByInputId: String? = null,
    val causedByRequestId: String? = null,
    val parentRunId: String? = null,
    val observedSeq: Long? = null,
    val ledgerId: String? = null,
    val originLedgerId: String? = null,
    val outcomeUnknown: Boolean = false,
    val schemaVersion: Int = DIALOGUE_CONTRACT_SCHEMA_VERSION,
    val riskLevel: String? = null,
    val targetDevice: String? = null,
    val targetSummary: String? = null,
    val diffPreview: String? = null,
    val requiresLocalApproval: Boolean? = null,
    val sourceRefs: List<String>? = null,
    val sourcePaths: List<String>? = null,
    val proactive: ProactiveEventMeta? = null,
    val replyTo: DialogueReplyTo? = null,
    val attachments: List<DialogueAttachmentMeta>? = null,
    val target: DialogueReactionTarget? = null,
    val targetConversationId: String? = null,
    val targetOriginLedgerId: String? = null,
    val targetEventId: String? = null,
    val approvalId: String? = null,
    val toolCallId: String? = null,
    val actor: String? = null,
    val emoji: String? = null,
    val createdAtMs: Long? = null,
    val updatedAtMs: Long? = null,
    val audienceOwnerId: String? = null,
    val privateAudienceOnly: Boolean = false,
    val mailConsentReceipt: String? = null,
    val historyDeviceId: String? = null,
    val voiceMessage: DialogueVoiceMessage? = null,
    val omitOriginSuffix: Boolean = false,
    val sourceKind: String? = null,
    val localDeviceId: String? = null,
    val localConversationId: String? = null,
    val localAnchorMessageId: String? = null,
    val uiSnapshot: kotlinx.serialization.json.JsonElement? = null,
) {
    fun historyText(): String = voiceMessage?.historyText(text) ?: text
}

internal fun DialogueEvent.isPublicNote(): Boolean =
    kind == "proactive_message" && !privateAudienceOnly && audienceOwnerId == null &&
        proactive?.category != "MAIL_WATCH" && mailConsentReceipt == null &&
        (conversationId == null || conversationId == PRIMARY_CONVERSATION_ID.toString())

internal fun DialogueEvent.isVisibleTo(deviceId: String): Boolean =
    !privateAudienceOnly || audienceOwnerId == deviceId

@Serializable data class DialoguePage(
    val items: List<DialogueEvent>,
    val nextCursor: Long,
    val soulRevision: Long = 0L,
    val schemaVersion: Int = DIALOGUE_CONTRACT_SCHEMA_VERSION,
)

@Serializable data class LedgerImportResult(
    val ledgerId: String,
    val importedCount: Int,
    val duplicateCount: Int,
    val auditEventId: String,
    val schemaVersion: Int = DIALOGUE_CONTRACT_SCHEMA_VERSION,
)

data class RecordedTaskProcess(val id: String, val owner: String, val pid: Long, val startedAtMs: Long)
class DialogueConflict(val code: String) : IllegalArgumentException(code)
class DialogueReactionConflict(val current: DialogueReactionResult) : IllegalArgumentException("reaction_conflict")

/** Uses the orchestration connection and its monitor; input + outward event commit before ACK. */
class DialogueEventStore(private val db: SQLiteConnection, private val lock: Any) {
    private val reports: ReportDeliveryStore
    private val json = Json { encodeDefaults = true; ignoreUnknownKeys = true }

    @Volatile
    var onEventAppended: ((DialogueEvent) -> Unit)? = null

    private val pendingPostCommitEvents = mutableListOf<DialogueEvent>()

    private enum class WorkItemLifecycle(val persisted: String) {
        ACTIVE("active"),
        STOPPING("stopping"),
        COMPLETED("completed"),
        FAILED("failed"),
        CANCELLED("cancelled");

        val isTerminal: Boolean get() = this == COMPLETED || this == FAILED || this == CANCELLED
        val isStoppingOrTerminal: Boolean get() = this == STOPPING || isTerminal

        companion object {
            fun fromString(raw: String?): WorkItemLifecycle? = when (raw?.lowercase()) {
                "active" -> ACTIVE
                "stopping" -> STOPPING
                "completed" -> COMPLETED
                "failed" -> FAILED
                "cancelled" -> CANCELLED
                else -> null
            }
        }
    }
    init { synchronized(lock) {
        db.execSQL("CREATE TABLE IF NOT EXISTS dialogue_inputs(id TEXT PRIMARY KEY, device_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL, payload TEXT NOT NULL, consumed INTEGER NOT NULL DEFAULT 0, UNIQUE(device_id,request_id))")
        db.execSQL("CREATE TABLE IF NOT EXISTS dialogue_events(seq INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT UNIQUE NOT NULL,payload TEXT NOT NULL)")
        db.execSQL("""CREATE INDEX IF NOT EXISTS dialogue_late_stop_causes ON dialogue_events(json_extract(payload,'$.causedByInputId')) WHERE json_extract(payload,'$.kind')='stop_too_late'""")
        db.execSQL("CREATE TABLE IF NOT EXISTS dialogue_plans(id TEXT PRIMARY KEY,payload TEXT NOT NULL)")
        db.execSQL("CREATE TABLE IF NOT EXISTS task_processes(id TEXT PRIMARY KEY,owner TEXT NOT NULL,pid INTEGER NOT NULL,started_ms INTEGER NOT NULL,finished INTEGER NOT NULL DEFAULT 0)")
        db.execSQL("CREATE TABLE IF NOT EXISTS dialogue_work_item_state(work_item_id TEXT PRIMARY KEY,max_epoch INTEGER,lifecycle_state TEXT)")
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS dialogue_reaction_state(
                target_key TEXT NOT NULL,
                conversation_id TEXT NOT NULL,
                origin_ledger_id TEXT NOT NULL,
                event_id TEXT NOT NULL,
                actor TEXT NOT NULL,
                emoji TEXT,
                seq INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL,
                reaction_event_id TEXT,
                PRIMARY KEY(target_key, actor)
            )
            """.trimIndent()
        )
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS dialogue_reaction_requests(
                device_id TEXT NOT NULL,
                request_id TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                result_json TEXT NOT NULL,
                PRIMARY KEY(device_id, request_id)
            )
            """.trimIndent()
        )
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS proactive_dismissals(
                signal_id TEXT PRIMARY KEY,
                action TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("""
            CREATE TABLE IF NOT EXISTS proactive_note_views(
                signal_id TEXT PRIMARY KEY, view_json TEXT NOT NULL, updated_at_ms INTEGER NOT NULL
            )
        """.trimIndent())
        reports = ReportDeliveryStore(db, lock)
        restorePrivateQuoteAudiences()
        restoreDeliveryAliases()
        transaction {
            // Native inputs can fan out. Keep the request on the wire, never as a unique work alias.
            db.execSQL("""DELETE FROM report_alias WHERE realm='cloud' AND alias_type='request_id'
                AND task_id IN (SELECT task_id FROM report_delivery WHERE realm='cloud'
                    AND json_extract(start_json,'$.executor')='cloud')""")
            db.execSQL("""UPDATE report_delivery AS d SET phase=json_extract(e.payload,'$.outcome')
                FROM dialogue_events e WHERE d.phase IS NULL AND d.result_ref LIKE 'dialogue:%' AND e.id=substr(d.result_ref,10)
                AND json_extract(d.start_json,'$.executor')='cloud'
                AND d.anchor_message_id=json_extract(e.payload,'$.causedByInputId')
                AND json_extract(e.payload,'$.outcome') IN ('completed','failed','cancelled')""")
        }
    } }

    // Only local worker records with a matching admitted input prove the origin of old results.
    // Imported ledger events alone never qualify. No events are published during this scan.
    private fun restoreDeliveryAliases() {
        if (!hasWorkItemsTableLocked()) return
        if (db.prepare("SELECT 1 FROM dialogue_migrations WHERE name='report-alias-v1'").use { it.step() }) return
        var after = ""
        do {
            val more = transaction {
                val batch = db.prepare("""SELECT w.work_item_id,e.payload FROM work_items w
                    JOIN dialogue_events e ON e.id='result:' || w.work_item_id
                    WHERE w.work_item_id>? AND json_extract(w.record_json,'$.causedByInputId') =
                        json_extract(e.payload,'$.causedByInputId')
                    ORDER BY w.work_item_id LIMIT 64""").use { row ->
                    row.bindText(1, after)
                    buildList { while (row.step()) add(row.getText(0) to row.getText(1)) }
                }
                for ((work, payload) in batch) {
                    val event = json.decodeFromString<DialogueEvent>(payload)
                    if (event.kind == DialogueEventKinds.TASK_RESULT && event.workItemId == work) linkDelivery(event, work)
                    after = work
                }
                if (batch.size < 64) db.execSQL("INSERT OR IGNORE INTO dialogue_migrations VALUES('report-alias-v1')")
                batch.size == 64
            }
        } while (more)
    }

    /** M3 originally copied quote previews into ordinary events. Restore only proven ancestry. */
    private fun restorePrivateQuoteAudiences() = transaction {
        db.execSQL("CREATE TABLE IF NOT EXISTS dialogue_migrations(name TEXT PRIMARY KEY)")
        val firstRun = db.prepare("INSERT OR IGNORE INTO dialogue_migrations(name) VALUES('private-quote-audience-v1') RETURNING name").use { it.step() }
        if (!firstRun) return@transaction
        val primary = PRIMARY_CONVERSATION_ID.toString()
        // Expand one generation per pass so replies and reactions to older quotes inherit their audience.
        do {
            db.prepare("""
                UPDATE dialogue_events AS e
                SET payload=json_set(e.payload,'$.privateAudienceOnly',json('true'),'$.audienceOwnerId',json_extract(p.payload,'$.audienceOwnerId'))
                FROM dialogue_events AS p
                WHERE COALESCE(json_extract(e.payload,'$.privateAudienceOnly'),0)=0
                  AND json_extract(p.payload,'$.privateAudienceOnly')=1
                  AND p.id=COALESCE(json_extract(e.payload,'$.replyTo.eventId'),json_extract(e.payload,'$.target.eventId'),json_extract(e.payload,'$.causedByInputId'))
                  AND p.seq < e.seq
                  AND COALESCE(json_extract(e.payload,'$.conversationId'),?1)=COALESCE(json_extract(p.payload,'$.conversationId'),?1)
                  AND COALESCE(json_extract(e.payload,'$.replyTo.conversationId'),json_extract(e.payload,'$.target.conversationId'),
                               json_extract(e.payload,'$.conversationId'),?1)=COALESCE(json_extract(p.payload,'$.conversationId'),?1)
                  AND COALESCE(json_extract(e.payload,'$.replyTo.originLedgerId'),json_extract(e.payload,'$.target.originLedgerId'),
                               json_extract(e.payload,'$.originLedgerId'),json_extract(e.payload,'$.ledgerId'),?2)
                      =COALESCE(json_extract(p.payload,'$.originLedgerId'),json_extract(p.payload,'$.ledgerId'),?2)
            """.trimIndent()).use {
                it.bindText(1, primary)
                it.bindText(2, DEFAULT_CLOUD_ORIGIN_LEDGER_ID)
                it.step()
            }
            val changed = db.prepare("SELECT changes()").use { it.step(); it.getLong(0) }
        } while (changed > 0)
        db.execSQL("""
            UPDATE dialogue_inputs AS i
            SET payload=json_set(i.payload,'$.privateAudienceOnly',json('true')),
                consumed=CASE WHEN i.consumed=0 AND
                    (json_extract(e.payload,'$.audienceOwnerId') IS NOT i.device_id OR json_extract(i.payload,'$.kind') <> 'message')
                    THEN 2 ELSE i.consumed END
            FROM dialogue_events AS e
            WHERE i.id=e.id AND json_extract(e.payload,'$.privateAudienceOnly')=1
              AND json_extract(i.payload,'$.replyTo.eventId') IS NOT NULL
        """.trimIndent())
    }

    internal fun <T> transaction(block: () -> T): T = transaction({}, block)

    private fun <T> transaction(beforeBegin: () -> Unit, block: () -> T): T {
        val committedEvents: List<DialogueEvent>
        val result = synchronized(lock) {
            beforeBegin()
            pendingPostCommitEvents.clear()
            db.execSQL("BEGIN IMMEDIATE")
            try {
                val value = block()
                db.execSQL("COMMIT")
                committedEvents = pendingPostCommitEvents.toList()
                pendingPostCommitEvents.clear()
                value
            } catch (t: Throwable) {
                pendingPostCommitEvents.clear()
                db.execSQL("ROLLBACK")
                throw t
            }
        }
        val listener = onEventAppended
        if (listener != null && committedEvents.isNotEmpty()) {
            for (event in committedEvents) {
                runCatching { listener(event) }
            }
        }
        return result
    }

    private fun hasWorkItemsTableLocked(): Boolean =
        db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_items'").use { it.step() }

    private fun currentMaxEpochLocked(workItemId: String): Long? {
        var maxEpoch: Long? = db.prepare("SELECT max_epoch FROM dialogue_work_item_state WHERE work_item_id=?").use {
            it.bindText(1, workItemId)
            if (it.step() && !it.isNull(0)) it.getLong(0) else null
        }
        if (hasWorkItemsTableLocked()) {
            db.prepare("SELECT record_json FROM work_items WHERE work_item_id=?").use {
                it.bindText(1, workItemId)
                if (it.step()) {
                    val recordEpoch = runCatching { json.decodeFromString<CloudWorkItemRecord>(it.getText(0)).epoch }.getOrNull()
                    if (recordEpoch != null && (maxEpoch == null || recordEpoch > maxEpoch)) {
                        maxEpoch = recordEpoch
                    }
                }
            }
        }
        return maxEpoch
    }

    private fun updateWorkItemEpochLocked(workItemId: String, epoch: Long?) {
        if (epoch == null) return
        val existing = db.prepare("SELECT max_epoch FROM dialogue_work_item_state WHERE work_item_id=?").use {
            it.bindText(1, workItemId)
            if (it.step()) (true to (if (it.isNull(0)) null else it.getLong(0))) else (false to null)
        }
        if (!existing.first) {
            db.prepare("INSERT INTO dialogue_work_item_state(work_item_id,max_epoch,lifecycle_state) VALUES(?,?,NULL)").use {
                it.bindText(1, workItemId); it.bindLong(2, epoch); it.step()
            }
        } else if (existing.second == null || epoch > existing.second!!) {
            db.prepare("UPDATE dialogue_work_item_state SET max_epoch=? WHERE work_item_id=?").use {
                it.bindLong(1, epoch); it.bindText(2, workItemId); it.step()
            }
        }
    }

    private fun upsertWorkItemLifecycleLocked(workItemId: String, lifecycle: WorkItemLifecycle) {
        val existing = db.prepare("SELECT lifecycle_state FROM dialogue_work_item_state WHERE work_item_id=?").use {
            it.bindText(1, workItemId)
            if (it.step()) (true to (if (it.isNull(0)) null else WorkItemLifecycle.fromString(it.getText(0)))) else (false to null)
        }
        val current = existing.second
        if (current != null && current.isTerminal && !lifecycle.isTerminal) return
        if (current == WorkItemLifecycle.COMPLETED && lifecycle == WorkItemLifecycle.CANCELLED) return
        if (!existing.first) {
            db.prepare("INSERT INTO dialogue_work_item_state(work_item_id,max_epoch,lifecycle_state) VALUES(?,NULL,?)").use {
                it.bindText(1, workItemId); it.bindText(2, lifecycle.persisted); it.step()
            }
        } else {
            db.prepare("UPDATE dialogue_work_item_state SET lifecycle_state=? WHERE work_item_id=?").use {
                it.bindText(1, lifecycle.persisted); it.bindText(2, workItemId); it.step()
            }
        }
    }

    private fun resolveWorkItemLifecycleLocked(workItemId: String): WorkItemLifecycle? {
        if (hasWorkItemsTableLocked()) {
            db.prepare("SELECT state FROM work_items WHERE work_item_id=?").use {
                it.bindText(1, workItemId)
                if (it.step()) {
                    when (it.getText(0)) {
                        WorkItemState.COMPLETED.name -> return WorkItemLifecycle.COMPLETED
                        WorkItemState.CANCELLED.name -> return WorkItemLifecycle.CANCELLED
                        WorkItemState.FAILED.name -> return WorkItemLifecycle.FAILED
                    }
                }
            }
        }
        val recorded = db.prepare("SELECT lifecycle_state FROM dialogue_work_item_state WHERE work_item_id=?").use {
            it.bindText(1, workItemId)
            if (it.step() && !it.isNull(0)) WorkItemLifecycle.fromString(it.getText(0)) else null
        }
        if (recorded != null) return recorded
        val hasPendingStop = db.prepare("SELECT payload FROM dialogue_inputs WHERE consumed=0").use { stmt ->
            var found = false
            while (stmt.step()) {
                val input = runCatching { json.decodeFromString<DialogueInput>(stmt.getText(0)) }.getOrNull()
                if (input?.kind == "stop" && input.workItemId == workItemId) {
                    found = true
                    break
                }
            }
            found
        }
        return if (hasPendingStop) WorkItemLifecycle.STOPPING else null
    }

    fun markStopping(workItemId: String) = transaction {
        upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.STOPPING)
    }

    fun isStopping(workItemId: String): Boolean = synchronized(lock) {
        resolveWorkItemLifecycleLocked(workItemId) == WorkItemLifecycle.STOPPING
    }

    private fun DialogueInput.toUserEvent(): DialogueEvent = DialogueEvent(
        id = id,
        kind = when (kind) {
            "message" -> DialogueEventKinds.USER_MESSAGE
            "stop" -> DialogueEventKinds.STOP_REQUESTED
            else -> DialogueEventKinds.FOLLOWUP
        },
        role = "user",
        text = text,
        topicId = topicId,
        workItemId = workItemId,
        conversationId = conversationId,
        executorKind = executorKind,
        executorId = executorId,
        epoch = epoch,
        parentRunId = parentRunId,
        observedSeq = observedSeq,
        ledgerId = ledgerId,
        replyTo = replyTo,
        attachments = attachments,
        privateAudienceOnly = privateAudienceOnly,
        audienceOwnerId = if (privateAudienceOnly) deviceId else null,
        mailConsentReceipt = mailConsentReceipt,
        historyDeviceId = historyDeviceId,
    )

    fun find(deviceId: String, requestId: String): DialogueInput? = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_inputs WHERE device_id=? AND request_id=?").use {
            it.bindText(1, deviceId); it.bindText(2, requestId)
            if (it.step()) json.decodeFromString<DialogueInput>(it.getText(0)) else null
        }
    }
    // Native conversations share a physical timeline, but keep their own rule scope.
    fun ruleConversationId(channel: String, messageId: String?, timelineId: String): String {
        if (channel == ChannelKind.APP.wireName && messageId?.startsWith("native:") == true) {
            return findById(messageId.removePrefix("native:"))?.conversationId ?: timelineId
        }
        return timelineId
    }

    fun input(id: String): DialogueInput? = findById(id)

    fun findById(inputId: String): DialogueInput? = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_inputs WHERE id=?").use {
            it.bindText(1, inputId)
            if (it.step()) json.decodeFromString<DialogueInput>(it.getText(0)) else null
        }
    }

    fun accept(
        input: DialogueInput,
        fingerprint: String,
        prepare: ((DialogueInput) -> DialogueInput)? = null,
        validate: () -> Unit = {},
    ): Pair<DialogueInput, Boolean> {
        // Relay reads and capacity checks may take the gateway lock. Serialize preparation
        // with other admissions, before SQLite's writer lock. Recheck identity in the write.
        var prepared = input
        return transaction(beforeBegin = {
            if (prepare != null && find(input.deviceId, input.requestId) == null &&
                !(input.kind == "followup" && input.workItemId?.let(::resolveWorkItemLifecycleLocked)?.isStoppingOrTerminal == true)) {
                checkEpoch(input)
                prepared = prepare(input)
            }
        }) { acceptLocked(input, fingerprint, prepared, validate) }
    }

    private fun checkEpoch(input: DialogueInput) {
        val work = input.workItemId ?: return
        val epoch = input.epoch ?: return
        if (currentMaxEpochLocked(work)?.let { epoch < it } == true) throw DialogueConflict("stale_epoch")
    }

    private fun acceptLocked(
        input: DialogueInput, fingerprint: String, prepared: DialogueInput, validate: () -> Unit,
    ): Pair<DialogueInput, Boolean> {
        db.prepare("SELECT payload,fingerprint FROM dialogue_inputs WHERE device_id=? AND request_id=?").use {
            it.bindText(1, input.deviceId); it.bindText(2, input.requestId)
            if (it.step()) {
                if (it.getText(1) != fingerprint) throw DialogueConflict("request_id_conflict")
                return json.decodeFromString<DialogueInput>(it.getText(0)) to true
            }
        }
        validate()
        val targetWorkItemId = input.workItemId
        checkEpoch(input)
        val lifecycle = targetWorkItemId?.let(::resolveWorkItemLifecycleLocked)
        val cancelledFollowup = input.kind == "followup" && lifecycle?.isStoppingOrTerminal == true
        val terminalStop = input.kind == "stop" && lifecycle?.isTerminal == true
        val lateStop = input.kind == "stop" && lifecycle == WorkItemLifecycle.COMPLETED
        val accepted = (if (cancelledFollowup) input else prepared)
            .copy(closedOnArrival = cancelledFollowup || terminalStop)
        val consumed = when {
            cancelledFollowup || lateStop -> 2
            terminalStop -> 1 // Stopping an already cancelled or failed task is a handled no-op.
            else -> 0
        }
        insertInput(accepted, fingerprint, consumed)
        if (targetWorkItemId != null) {
            updateWorkItemEpochLocked(targetWorkItemId, input.epoch)
            if (input.kind == "stop" && !terminalStop) {
                upsertWorkItemLifecycleLocked(targetWorkItemId, WorkItemLifecycle.STOPPING)
            }
        }
        appendEventRawLocked(accepted.toUserEvent())
        if (cancelledFollowup || lateStop) {
            appendEventRawLocked(
                DialogueEvent(
                    id = if (lateStop) "stop_too_late:${input.id}" else "cancelled:${input.id}",
                    kind = if (lateStop) DialogueEventKinds.STOP_TOO_LATE else DialogueEventKinds.INPUT_CANCELLED,
                    role = "system",
                    text = if (lateStop) "任务已完成，停止请求到达过晚" else "任务已停止，这条补充未执行",
                    topicId = input.topicId,
                    workItemId = targetWorkItemId,
                    conversationId = input.conversationId,
                    executorKind = input.executorKind,
                    executorId = input.executorId,
                    epoch = input.epoch,
                    causedByInputId = input.id,
                    causedByRequestId = input.requestId,
                    parentRunId = input.parentRunId,
                    observedSeq = input.observedSeq,
                    ledgerId = input.ledgerId,
                )
            )
        }
        return accepted to false
    }
    /** Persist an input idempotently without mirroring into native `dialogue_events`. */
    fun acceptSilent(input: DialogueInput, fingerprint: String): Pair<DialogueInput, Boolean> = transaction {
        db.prepare("SELECT payload,fingerprint FROM dialogue_inputs WHERE device_id=? AND request_id=?").use {
            it.bindText(1, input.deviceId); it.bindText(2, input.requestId)
            if (it.step()) {
                if (it.getText(1) != fingerprint) throw DialogueConflict("request_id_conflict")
                return@transaction json.decodeFromString<DialogueInput>(it.getText(0)) to true
            }
        }
        insertInput(input, fingerprint)
        input to false
    }

    private fun insertInput(input: DialogueInput, fingerprint: String, consumed: Int = 0) {
        db.prepare("INSERT OR IGNORE INTO dialogue_inputs(id,device_id,request_id,fingerprint,payload,consumed) VALUES(?,?,?,?,?,?)").use {
            it.bindText(1, input.id); it.bindText(2, input.deviceId); it.bindText(3, input.requestId)
            it.bindText(4, fingerprint); it.bindText(5, json.encodeToString(input)); it.bindLong(6, consumed.toLong()); it.step()
        }
    }

    fun pending(kind: String? = null, workItemId: String? = null): List<DialogueInput> = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_inputs WHERE consumed=0 ORDER BY rowid").use {
            buildList { while (it.step()) { val input = json.decodeFromString<DialogueInput>(it.getText(0))
                if ((kind == null || input.kind == kind) && (workItemId == null || input.workItemId == workItemId)) add(input)
            } }
        }
    }

    fun isConsumed(id: String): Boolean = synchronized(lock) {
        db.prepare("SELECT consumed FROM dialogue_inputs WHERE id=?").use { it.bindText(1, id); it.step() && it.getLong(0) == 1L }
    }

    fun disposition(id: String): String = synchronized(lock) {
        db.prepare("SELECT consumed FROM dialogue_inputs WHERE id=?").use {
            it.bindText(1, id)
            when (if (it.step()) it.getLong(0) else 0L) {
                1L -> "consumed"
                2L -> "cancelled"
                3L -> "failed"
                else -> "received"
            }
        }
    }
    // The failed receipt and terminal work item share this connection and commit together.
    internal fun failWorkerInputs(ids: Set<String>, settle: () -> Unit = {}) = transaction {
        db.prepare("UPDATE dialogue_inputs SET consumed=3 WHERE id=? AND consumed=0").use { update ->
            for (id in ids) {
                update.bindText(1, id)
                update.step()
                update.reset()
            }
        }
        settle()
    }

    fun abandonPending(workItemId: String) = transaction {
        upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.CANCELLED)
        pending(workItemId = workItemId).filter { it.kind != "stop" }.forEach { input ->
            db.prepare("UPDATE dialogue_inputs SET consumed=2 WHERE id=?").use { it.bindText(1, input.id); it.step() }
            if (input.kind == "followup" && !input.deviceId.startsWith("im:") && !input.deviceId.startsWith("system:")) {
                appendEventRawLocked(
                    DialogueEvent(
                        id = "cancelled:${input.id}",
                        kind = DialogueEventKinds.INPUT_CANCELLED,
                        role = "system",
                        text = "任务已停止，这条补充未执行",
                        topicId = input.topicId,
                        workItemId = workItemId,
                        conversationId = input.conversationId,
                        executorKind = input.executorKind,
                        executorId = input.executorId,
                        epoch = input.epoch,
                        causedByInputId = input.id,
                        causedByRequestId = input.requestId,
                        parentRunId = input.parentRunId,
                        observedSeq = input.observedSeq,
                        ledgerId = input.ledgerId,
                    )
                )
            }
        }
    }

    fun consume(inputs: List<DialogueInput>) = transaction {
        inputs.forEach { input ->
            val consumed = db.prepare("UPDATE dialogue_inputs SET consumed=1 WHERE id=? AND consumed=0 RETURNING id").use {
                it.bindText(1, input.id)
                it.step()
            }
            if (consumed && input.kind == "followup" && !input.deviceId.startsWith("im:") && !input.deviceId.startsWith("system:")) {
                appendEventRawLocked(
                    DialogueEvent(
                        id = "consumed:${input.id}",
                        kind = DialogueEventKinds.INPUT_CONSUMED,
                        role = "system",
                        text = "补充已被任务消费",
                        topicId = input.topicId,
                        workItemId = input.workItemId,
                        conversationId = input.conversationId,
                        executorKind = input.executorKind,
                        executorId = input.executorId,
                        epoch = input.epoch,
                        causedByInputId = input.id,
                        causedByRequestId = input.requestId,
                        parentRunId = input.parentRunId,
                        observedSeq = input.observedSeq,
                        ledgerId = input.ledgerId,
                    )
                )
            }
        }
    }

    // Public native replies can be synced to other devices. Never offer private previews.
    internal fun recentReplyTargets(input: DialogueInput): List<DialogueReplyTo> = synchronized(lock) {
        val conversation = input.conversationId ?: PRIMARY_CONVERSATION_ID.toString()
        db.prepare("""
            SELECT payload FROM dialogue_events
            WHERE seq < (SELECT seq FROM dialogue_events WHERE id=?)
              AND COALESCE(json_extract(payload,'$.conversationId'), ?) = ?
              AND COALESCE(json_extract(payload,'$.privateAudienceOnly'),0)=0
              AND json_extract(payload,'$.kind') IN ('user_message','followup','assistant_reply','proactive_message','task_result')
            ORDER BY seq DESC LIMIT 12
        """.trimIndent()).use { stmt ->
            stmt.bindText(1, input.id)
            stmt.bindText(2, PRIMARY_CONVERSATION_ID.toString())
            stmt.bindText(3, conversation)
            buildList {
                while (stmt.step()) {
                    val event = json.decodeFromString<DialogueEvent>(stmt.getText(0))
                    val preview = buildSanitizedReplyPreview(event.text)
                    if (preview.isBlank()) continue
                    val ledger = event.originLedgerId?.takeIf { it.isNotBlank() }
                        ?: event.ledgerId?.takeIf { it.isNotBlank() } ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID
                    add(DialogueReplyTo(conversation, ledger, event.id, event.role, preview))
                }
            }
        }
    }

    fun routerResult(
        input: DialogueInput,
        replies: List<String>,
        privateAudienceOnly: Boolean = false,
        mailConsentReceipt: String? = null,
        historyDeviceId: String? = null,
        replyTo: DialogueReplyRefInput? = null,
        voiceMessage: DialogueVoiceMessage? = null,
    ) = transaction {
        val authorized = replyTo?.takeIf {
            replies.size == 1 && !privateAudienceOnly && it.eventId != input.id &&
                findEvent(it.eventId)?.privateAudienceOnly == false
        }?.let {
            resolveAuthorizedReplyTo(it, input.conversationId ?: PRIMARY_CONVERSATION_ID.toString(), input.deviceId)
        }
        replies.forEachIndexed { n, text ->
            appendEventRawLocked(
                DialogueEvent(
                    id = "reply:${input.id}:$n",
                    replyTo = authorized,
                    voiceMessage = voiceMessage?.takeIf { replies.size == 1 },
                    kind = DialogueEventKinds.ASSISTANT_REPLY,
                    role = "assistant",
                    text = text,
                    topicId = input.topicId,
                    conversationId = input.conversationId,
                    executorKind = input.executorKind,
                    executorId = input.executorId,
                    epoch = input.epoch,
                    causedByInputId = input.id,
                    causedByRequestId = input.requestId,
                    parentRunId = input.parentRunId,
                    observedSeq = input.observedSeq,
                    ledgerId = input.ledgerId,
                    audienceOwnerId = if (privateAudienceOnly) input.deviceId else null,
                    privateAudienceOnly = privateAudienceOnly,
                    mailConsentReceipt = mailConsentReceipt,
                    historyDeviceId = historyDeviceId,
                )
            )
        }
        db.prepare("UPDATE dialogue_inputs SET consumed=1 WHERE id=?").use { it.bindText(1, input.id); it.step() }
    }

    fun hasEvent(id: String): Boolean = synchronized(lock) {
        db.prepare("SELECT 1 FROM dialogue_events WHERE id=?").use { it.bindText(1, id); it.step() }
    }

    internal fun projectionEventsAfter(seq: Long): List<DialogueEvent> = synchronized(lock) {
        db.prepare("""
            SELECT seq,payload FROM dialogue_events WHERE seq>? AND (
                (json_extract(payload,'$.privateAudienceOnly')=1 AND json_extract(payload,'$.kind') IN ('user_message','assistant_reply','proactive_message'))
                OR json_extract(payload,'$.proactive.category') IN ('OPEN_LOOP','MAIL_WATCH')
            ) ORDER BY seq LIMIT 128
        """.trimIndent()).use { stmt ->
            stmt.bindLong(1, seq)
            buildList {
                while (stmt.step()) add(json.decodeFromString<DialogueEvent>(stmt.getText(1)).copy(seq = stmt.getLong(0)))
            }
        }
    }

    fun findEvent(id: String): DialogueEvent? = synchronized(lock) {
        db.prepare("SELECT seq,payload FROM dialogue_events WHERE id=?").use {
            it.bindText(1, id)
            if (it.step()) json.decodeFromString<DialogueEvent>(it.getText(1)).copy(seq = it.getLong(0)) else null
        }
    }

    fun latestMeaningfulFeedback(topicId: String): DialogueEvent? = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_events WHERE json_extract(payload,'$.topicId')=? AND (id LIKE 'ack:progress:%' OR id LIKE 'reply:%') ORDER BY seq DESC LIMIT 1").use {
            it.bindText(1, topicId)
            if (it.step()) json.decodeFromString<DialogueEvent>(it.getText(0)) else null
        }
    }

    fun latestWaitingFeedback(topicId: String): DialogueEvent? = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_events WHERE json_extract(payload,'$.topicId')=? AND id LIKE 'ack:%' AND id NOT LIKE 'ack:progress:%' ORDER BY seq DESC LIMIT 1").use {
            it.bindText(1, topicId)
            if (it.step()) json.decodeFromString<DialogueEvent>(it.getText(0)) else null
        }
    }

    /**
     * 校验并构造规范只读引用（§5.1）：
     * - 仅允许引用当前逻辑会话内已存在且未删除的可引用消息（user_message/followup/assistant_reply/proactive_message/task_result）；
     * - 服务端生成权威 role 与最多 80 个字素的脱敏单行预览；
     * - 跨会话、不存在、不可引用类型或无权访问统一返回 null，不暴露旁路预览。
     */
    fun resolveAuthorizedReplyTo(
        ref: DialogueReplyRefInput,
        expectedConversationId: String,
        viewerDeviceId: String,
    ): DialogueReplyTo? = synchronized(lock) {
        val convId = ref.conversationId.trim()
        val ledger = ref.originLedgerId.trim()
        val targetId = ref.eventId.trim()
        if (convId.isEmpty() || ledger.isEmpty() || targetId.isEmpty()) return@synchronized null
        if (convId != expectedConversationId.trim()) return@synchronized null
        val target = findEvent(targetId) ?: return@synchronized null
        if (target.kind !in QUOTABLE_EVENT_KINDS) return@synchronized null
        if (!target.isVisibleTo(viewerDeviceId)) return@synchronized null
        val targetConv = target.conversationId?.trim()?.takeIf { it.isNotEmpty() } ?: PRIMARY_CONVERSATION_ID.toString()
        if (targetConv != convId) return@synchronized null
        val targetLedger = target.originLedgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: target.ledgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID
        if (targetLedger != ledger) return@synchronized null
        DialogueReplyTo(
            conversationId = convId,
            originLedgerId = targetLedger,
            eventId = target.id,
            role = target.role.ifBlank { if (target.kind == DialogueEventKinds.USER_MESSAGE || target.kind == DialogueEventKinds.FOLLOWUP) "user" else "assistant" },
            preview = buildSanitizedReplyPreview(target.text),
        )
    }

    /**
     * 查询某逻辑会话最新的用户消息事件（供 OpenLoop 发布前事务重核 source head）。
     */
    fun latestOwnerUserEventLocked(conversationId: String): DialogueEvent? {
        val scopedConv = conversationId.trim().ifEmpty { PRIMARY_CONVERSATION_ID.toString() }
        val isPrimary = scopedConv == PRIMARY_CONVERSATION_ID.toString()
        val sql = if (isPrimary) {
            """
            SELECT seq, payload FROM dialogue_events
            WHERE json_extract(payload,'$.kind') IN ('user_message','followup')
              AND (json_extract(payload,'$.conversationId') = ? OR json_extract(payload,'$.conversationId') IS NULL)
            ORDER BY seq DESC LIMIT 1
            """.trimIndent()
        } else {
            """
            SELECT seq, payload FROM dialogue_events
            WHERE json_extract(payload,'$.kind') IN ('user_message','followup')
              AND json_extract(payload,'$.conversationId') = ?
            ORDER BY seq DESC LIMIT 1
            """.trimIndent()
        }
        return db.prepare(sql).use { stmt ->
            stmt.bindText(1, scopedConv)
            if (stmt.step()) json.decodeFromString<DialogueEvent>(stmt.getText(1)).copy(seq = stmt.getLong(0)) else null
        }
    }

    /** Streams only owner messages accepted since the claim, under the caller's SQLite transaction. */
    internal fun hasInterveningOwnerInputLocked(
        conversationId: String,
        afterSeq: Long,
        includePrivate: Boolean,
        matches: (DialogueEvent) -> Boolean,
    ): Boolean {
        val audienceFilter = if (includePrivate) "" else "AND COALESCE(json_extract(payload,'$.privateAudienceOnly'),0)=0"
        val sql = """
            SELECT payload FROM dialogue_events
            WHERE seq > ? AND json_extract(payload,'$.kind') IN ('user_message','followup')
              AND COALESCE(json_extract(payload,'$.conversationId'), ?) = ?
              $audienceFilter
            ORDER BY seq DESC
        """.trimIndent()
        return db.prepare(sql).use { stmt ->
            stmt.bindLong(1, afterSeq)
            stmt.bindText(2, PRIMARY_CONVERSATION_ID.toString())
            stmt.bindText(3, conversationId)
            while (stmt.step()) {
                if (matches(json.decodeFromString<DialogueEvent>(stmt.getText(0)))) return@use true
            }
            false
        }
    }

    fun latestOwnerUserEvent(conversationId: String): DialogueEvent? = synchronized(lock) {
        latestOwnerUserEventLocked(conversationId)
    }

    internal fun appendEventInActiveTransactionLocked(event: DialogueEvent): Boolean = appendEventRawLocked(event)

    private fun appendEventRawLocked(event: DialogueEvent): Boolean {
        val stamped = if (event.createdAtMs != null) event else event.copy(createdAtMs = System.currentTimeMillis())
        val insertedSeq = db.prepare("INSERT OR IGNORE INTO dialogue_events(id,payload) VALUES(?,?) RETURNING seq").use {
            it.bindText(1, stamped.id)
            it.bindText(2, json.encodeToString(stamped))
            if (it.step()) it.getLong(0) else null
        } ?: return false
        pendingPostCommitEvents.add(stamped.copy(seq = insertedSeq))
        return true
    }

    /** Only owner turns following the original message can supersede a self-reminder. */
    internal fun selfWakeupContext(cue: SelfWakeupNote): List<DialogueEvent>? = synchronized(lock) {
        val anchor = findEvent(cue.sourceEventId) ?: return@synchronized null
        val primary = PRIMARY_CONVERSATION_ID.toString()
        if (anchor.privateAudienceOnly || (anchor.conversationId ?: primary) != primary) return@synchronized null
        val terms = DeviceContextPrepTriggerSource.tokenizeQueryTerms(cue.topicKey ?: cue.note)
        val alreadyDiscussed = hasInterveningOwnerInputLocked(primary, anchor.seq, includePrivate = false) { event ->
            event.replyTo?.eventId == anchor.id || DeviceContextPrepTriggerSource.isRelevantMemory(event.text, terms)
        }
        if (alreadyDiscussed) null else recentPrimaryChat()
    }

    /** Only the primary cloud conversation sets the rhythm of an unsolicited greeting. */
    internal fun recentPrimaryChat(): List<DialogueEvent> = synchronized(lock) {
        db.prepare("""
            SELECT payload FROM dialogue_events
            WHERE COALESCE(json_extract(payload,'$.conversationId'), ?) = ?
              AND json_extract(payload,'$.kind') IN ('user_message','followup','assistant_reply','proactive_message')
            ORDER BY seq DESC LIMIT 2
        """.trimIndent()).use { stmt ->
            stmt.bindText(1, PRIMARY_CONVERSATION_ID.toString())
            stmt.bindText(2, PRIMARY_CONVERSATION_ID.toString())
            buildList {
                while (stmt.step()) add(json.decodeFromString<DialogueEvent>(stmt.getText(0)))
            }
        }
    }

    internal data class VoiceHistory(val count: Int, val lastAtMs: Long?) {
        fun guidance(nowMs: Long): String {
            val elapsed = lastAtMs?.let { "距上次 ${(nowMs - it).coerceAtLeast(0L) / 60_000} 分钟" } ?: "此前没有记录"
            return "本会话过去 24 小时主动语音 $count 条，$elapsed。结合对方偏好和当下需要决定是否用语音，避免频繁打扰。"
        }
    }

    // A slower writer may have captured an earlier clock value. Count all newer commits too.
    internal fun proactiveVoiceHistory(
        nowMs: Long, conversationId: String = PRIMARY_CONVERSATION_ID.toString(),
    ): VoiceHistory = synchronized(lock) {
        db.prepare("""
            SELECT count(CASE WHEN json_extract(payload,'$.createdAtMs') > ? THEN 1 END),
                   max(json_extract(payload,'$.createdAtMs'))
            FROM dialogue_events
            WHERE json_extract(payload,'$.kind')='proactive_message'
              AND json_extract(payload,'$.voiceMessage') IS NOT NULL
              AND COALESCE(json_extract(payload,'$.conversationId'), ?) = ?
        """.trimIndent()).use {
            it.bindLong(1, nowMs - 86_400_000L)
            it.bindText(2, PRIMARY_CONVERSATION_ID.toString())
            it.bindText(3, conversationId)
            check(it.step())
            VoiceHistory(it.getLong(0).toInt(), if (it.isNull(1)) null else it.getLong(1))
        }
    }

    internal fun appendProactive(
        event: DialogueEvent,
        nowMs: Long,
        quietSinceMs: Long? = null,
        expectedChatHeadId: String? = null,
        voiceLimit: Int,
    ): DialogueEvent? = transaction {
        if (expectedChatHeadId != null && recentPrimaryChat().firstOrNull()?.id != expectedChatHeadId) {
            return@transaction null
        }
        if (quietSinceMs != null && recentPrimaryChat().any { (it.createdAtMs ?: Long.MIN_VALUE) > quietSinceMs }) {
            return@transaction null
        }
        val stored = event.copy(
            createdAtMs = nowMs,
            voiceMessage = event.voiceMessage?.forProactiveDelivery(
                event.text, !event.privateAudienceOnly && event.proactive?.silent != true &&
                    proactiveVoiceHistory(nowMs, event.conversationId ?: PRIMARY_CONVERSATION_ID.toString()).count < voiceLimit,
            ),
        )
        if (appendEventRawLocked(stored)) findEventLocked(stored.id) else null
    }

    fun append(event: DialogueEvent): Boolean = transaction {
        if (!appendEventRawLocked(event)) return@transaction false
        val workItemId = event.workItemId
        if (workItemId != null) {
            if (event.kind == DialogueEventKinds.TASK_RESULT && event.id == "result:$workItemId") {
                linkDelivery(event, workItemId)
            }
            updateWorkItemEpochLocked(workItemId, event.epoch)
            when (event.kind) {
                DialogueEventKinds.STOP_REQUESTED -> upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.STOPPING)
                DialogueEventKinds.TASK_RESULT, DialogueEventKinds.RUN_FINISHED -> {
                    when (event.outcome?.lowercase()) {
                        "completed" -> upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.COMPLETED)
                        "cancelled" -> upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.CANCELLED)
                        "failed" -> upsertWorkItemLifecycleLocked(workItemId, WorkItemLifecycle.FAILED)
                    }
                }
            }
        }
        true
    }

    // Only canonical native settlements can supply this binding. Imports never enter this path.
    private fun linkDelivery(event: DialogueEvent, work: String) {
        val origin = event.causedByInputId?.let(::findById) ?: return
        val conversation = origin.conversationId ?: PRIMARY_CONVERSATION_ID.toString()
        if ((event.conversationId ?: PRIMARY_CONVERSATION_ID.toString()) != conversation || event.causedByRequestId != null &&
            origin.requestId != event.causedByRequestId) return
        if (!event.isVisibleTo(origin.deviceId)) return
        // A device-supplied work alias is a lookup hint, never proof of native ancestry.
        val direct = reports.read(work)
        val known = listOfNotNull(direct, reports.resolve("work_item_id", work)?.let { reports.read(it) })
            .firstOrNull { row ->
                row.start.executor == "cloud" && row.start.owner == origin.deviceId &&
                    row.start.origin.conversationId == conversation && row.start.origin.anchorMessageId == origin.id &&
                    row.start.aliases.workItemId == work
            }
        val task = known?.start?.taskId ?: if (direct == null) work else "native:$work"
        if (known == null && direct != null && reports.read(task) != null) return
        val now = event.createdAtMs ?: System.currentTimeMillis()
        val row = known ?: reports.register(ReportStart(
            task, reports.generatedEventId("native:${origin.id}:$work"), ReportOrigin(origin.deviceId, conversation,
                origin.id, origin.parentRunId, origin.ledgerId), "cloud",
            aliases = ReportAliases(requestId = origin.requestId, workItemId = work,
                runId = event.parentRunId, originLedgerId = origin.ledgerId)), origin.collabDelivery, now)
        if (!reports.seal(row, reports.generatedEventId(event.id), "dialogue:${event.id}", null, now)) return
        val phase = event.outcome?.lowercase()?.takeIf { it in setOf("completed", "failed", "cancelled") } ?: "completed"
        reports.write("UPDATE report_delivery SET phase=? WHERE delivery_id=?", phase, row.deliveryId)
        if (row.negotiated) {
            val attachments = origin.attachments.orEmpty() + event.attachments.orEmpty()
            if (attachments.isNotEmpty()) reports.recordAttachments(row.deliveryId, json.encodeToJsonElement(attachments))
        }
    }

    /**
     * Read-only offline ledger mirror import.
     * Deduplicates by event.id when canonical content matches, rejects conflicts atomically with
     * DialogueConflict("ledger_event_conflict"), appends a deterministic ledger_imported audit event,
     * and never mutates historical run ownership or work-item epoch/lifecycle state.
     */
    fun importLedgerEvents(ledgerId: String, events: List<DialogueEvent>): LedgerImportResult = transaction {
        require(ledgerId.isNotBlank() && ledgerId.length <= 128) { "invalid_ledger_id" }
        var imported = 0
        var duplicated = 0
        for (rawEvent in events) {
            require(rawEvent.id.isNotBlank()) { "invalid_event_id" }
            // Only a native settlement may originate a sealed work item snapshot.
            val normalized = rawEvent.copy(seq = 0L, ledgerId = rawEvent.ledgerId ?: ledgerId,
                mailConsentReceipt = null, historyDeviceId = null, uiSnapshot = null)
            val existingPayload = db.prepare("SELECT payload FROM dialogue_events WHERE id=?").use {
                it.bindText(1, normalized.id)
                if (it.step()) it.getText(0) else null
            }
            if (existingPayload != null) {
                val existing = json.decodeFromString<DialogueEvent>(existingPayload)
                val canonicalExisting = existing.copy(
                    seq = 0L,
                    ledgerId = existing.ledgerId ?: normalized.ledgerId,
                    uiSnapshot = null,
                    mailConsentReceipt = null,
                    historyDeviceId = null,
                    createdAtMs = if (normalized.createdAtMs == null) null else existing.createdAtMs,
                )
                val canonicalIncoming = normalized.copy(seq = 0L, ledgerId = normalized.ledgerId ?: existing.ledgerId)
                if (canonicalExisting != canonicalIncoming) {
                    throw DialogueConflict("ledger_event_conflict")
                }
                duplicated += 1
            } else {
                appendEventRawLocked(normalized)
                imported += 1
            }
        }
        val batchKey = "$ledgerId\u0000" + events.joinToString("\u0000") { it.id }
        val auditEventId = "ledger_imported:$ledgerId:${OrchestrationHash.sha256Hex(batchKey).take(16)}"
        val distinctWorkItems = events.mapNotNull { it.workItemId }.distinct()
        val distinctConversations = events.mapNotNull { it.conversationId }.distinct()
        val topicId = events.firstOrNull()?.topicId ?: ledgerId
        appendEventRawLocked(
            DialogueEvent(
                id = auditEventId,
                kind = DialogueEventKinds.LEDGER_IMPORTED,
                role = "system",
                text = "已镜像导入离线账本 $ledgerId（新增 $imported 条，去重 $duplicated 条）",
                topicId = topicId,
                workItemId = distinctWorkItems.singleOrNull(),
                conversationId = distinctConversations.singleOrNull(),
                ledgerId = ledgerId,
            )
        )
        LedgerImportResult(
            ledgerId = ledgerId,
            importedCount = imported,
            duplicateCount = duplicated,
            auditEventId = auditEventId,
        )
    }

    private fun findEventLocked(id: String): DialogueEvent? =
        db.prepare("SELECT seq,payload FROM dialogue_events WHERE id=?").use {
            it.bindText(1, id)
            if (it.step()) json.decodeFromString<DialogueEvent>(it.getText(1)).copy(seq = it.getLong(0)) else null
        }

    private fun reactionTargetKey(conversationId: String, originLedgerId: String, eventId: String): String =
        "$conversationId\u0000$originLedgerId\u0000$eventId"

    private data class StoredReactionState(
        val emoji: String?,
        val seq: Long,
        val updatedAtMs: Long,
        val reactionEventId: String?,
    )

    private fun getReactionStateLocked(targetKey: String, actor: String): StoredReactionState? =
        db.prepare("SELECT emoji,seq,updated_at_ms,reaction_event_id FROM dialogue_reaction_state WHERE target_key=? AND actor=?").use {
            it.bindText(1, targetKey)
            it.bindText(2, actor)
            if (it.step()) {
                StoredReactionState(
                    emoji = if (it.isNull(0)) null else it.getText(0),
                    seq = it.getLong(1),
                    updatedAtMs = it.getLong(2),
                    reactionEventId = if (it.isNull(3)) null else it.getText(3),
                )
            } else null
        }

    private fun upsertReactionStateLocked(
        targetKey: String,
        target: DialogueReactionTarget,
        actor: String,
        emoji: String?,
        seq: Long,
        updatedAtMs: Long,
        reactionEventId: String?,
    ) {
        db.prepare(
            """
            INSERT INTO dialogue_reaction_state(
                target_key, conversation_id, origin_ledger_id, event_id, actor, emoji, seq, updated_at_ms, reaction_event_id
            ) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(target_key, actor) DO UPDATE SET
                emoji=excluded.emoji,
                seq=excluded.seq,
                updated_at_ms=excluded.updated_at_ms,
                reaction_event_id=excluded.reaction_event_id
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, targetKey)
            stmt.bindText(2, target.conversationId)
            stmt.bindText(3, target.originLedgerId)
            stmt.bindText(4, target.eventId)
            stmt.bindText(5, actor)
            if (emoji == null) stmt.bindNull(6) else stmt.bindText(6, emoji)
            stmt.bindLong(7, seq)
            stmt.bindLong(8, updatedAtMs)
            if (reactionEventId == null) stmt.bindNull(9) else stmt.bindText(9, reactionEventId)
            stmt.step()
        }
    }

    fun putUserReaction(
        deviceId: String,
        eventId: String,
        request: DialogueReactionRequest,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): Pair<DialogueReactionResult, ProactiveEventMeta?> = transaction {
        val cleanEventId = eventId.trim()
        val cleanConv = request.conversationId.trim()
        val cleanLedger = request.originLedgerId.trim()
        val cleanRequestId = request.requestId.trim()
        require(cleanEventId.isNotEmpty() && cleanEventId.length <= 160) { "invalid_event_id" }
        require(cleanConv.isNotEmpty() && cleanConv.length <= 128) { "invalid_conversation_id" }
        require(cleanLedger.isNotEmpty() && cleanLedger.length <= 128) { "invalid_origin_ledger_id" }
        require(Regex("[A-Za-z0-9._:-]{1,128}").matches(cleanRequestId)) { "invalid_request_id" }
        require(request.baseSeq >= 0L) { "invalid_base_seq" }

        val normalizedEmoji = request.emoji
        require(normalizedEmoji == null || normalizedEmoji.isNotBlank()) { "invalid_reaction_emoji" }
        val actor = "user"
        val fingerprint = OrchestrationHash.sha256Hex(
            "$cleanConv\u0000$cleanLedger\u0000$cleanEventId\u0000$actor\u0000${normalizedEmoji.orEmpty()}"
        )

        val targetEvent = findEventLocked(cleanEventId) ?: throw NoSuchElementException("reaction_target_not_found")
        if (!targetEvent.isVisibleTo(deviceId)) {
            throw NoSuchElementException("reaction_target_not_found")
        }
        val targetConv = targetEvent.conversationId?.trim()?.takeIf { it.isNotEmpty() } ?: PRIMARY_CONVERSATION_ID.toString()
        if (targetConv != cleanConv) {
            throw NoSuchElementException("reaction_target_not_found")
        }
        val targetLedger = targetEvent.originLedgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: targetEvent.ledgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID
        if (targetLedger != cleanLedger) {
            throw NoSuchElementException("reaction_target_not_found")
        }

        db.prepare("SELECT fingerprint,result_json FROM dialogue_reaction_requests WHERE device_id=? AND request_id=?").use { stmt ->
            stmt.bindText(1, deviceId)
            stmt.bindText(2, cleanRequestId)
            if (stmt.step()) {
                if (stmt.getText(0) != fingerprint) {
                    throw DialogueConflict("request_id_conflict")
                }
                val cached = json.decodeFromString<DialogueReactionResult>(stmt.getText(1))
                return@transaction cached.copy(replayed = true) to targetEvent.proactive
            }
        }

        val isProactive = targetEvent.kind == DialogueEventKinds.PROACTIVE_MESSAGE && targetEvent.proactive != null
        val allowedEmojis = if (isProactive) PROACTIVE_MESSAGE_REACTION_WHITELIST else MESSAGE_REACTION_WHITELIST
        if (normalizedEmoji != null && normalizedEmoji !in allowedEmojis) {
            throw IllegalArgumentException("invalid_reaction_emoji")
        }

        val target = DialogueReactionTarget(
            conversationId = targetConv,
            originLedgerId = targetLedger,
            eventId = targetEvent.id,
        )
        val targetKey = reactionTargetKey(targetConv, targetLedger, targetEvent.id)
        val existing = getReactionStateLocked(targetKey, actor)
        // Allow an older client's already recorded self-reaction to be withdrawn.
        if (targetEvent.kind !in USER_REACTION_TARGET_KINDS && !(normalizedEmoji == null && existing != null)) {
            throw IllegalArgumentException("reaction_target_unavailable")
        }
        val currentEmoji = existing?.emoji
        val currentSeq = existing?.seq ?: 0L
        val currentUpdatedAtMs = existing?.updatedAtMs ?: 0L
        val currentEventId = existing?.reactionEventId

        if (normalizedEmoji == currentEmoji) {
            val result = DialogueReactionResult(
                target = target,
                conversationId = targetConv,
                originLedgerId = targetLedger,
                eventId = targetEvent.id,
                actor = actor,
                emoji = currentEmoji,
                seq = currentSeq,
                updatedAtMs = currentUpdatedAtMs,
                replayed = false,
                unchanged = true,
                reactionEventId = currentEventId,
            )
            db.prepare("INSERT OR IGNORE INTO dialogue_reaction_requests(device_id,request_id,fingerprint,result_json) VALUES(?,?,?,?)").use { stmt ->
                stmt.bindText(1, deviceId)
                stmt.bindText(2, cleanRequestId)
                stmt.bindText(3, fingerprint)
                stmt.bindText(4, json.encodeToString(result))
                stmt.step()
            }
            return@transaction result to targetEvent.proactive
        }

        if (request.baseSeq != currentSeq) {
            throw DialogueReactionConflict(
                current = DialogueReactionResult(
                    target = target,
                    conversationId = targetConv,
                    originLedgerId = targetLedger,
                    eventId = targetEvent.id,
                    actor = actor,
                    emoji = currentEmoji,
                    seq = currentSeq,
                    updatedAtMs = currentUpdatedAtMs,
                    replayed = false,
                    unchanged = true,
                    reactionEventId = currentEventId,
                )
            )
        }

        val reactionEventId = "reaction:user:${targetEvent.id}:${OrchestrationHash.sha256Hex("$deviceId|$cleanRequestId").take(16)}"
        val reactionEvent = DialogueEvent(
            id = reactionEventId,
            kind = DialogueEventKinds.MESSAGE_REACTION,
            role = "system",
            text = "",
            topicId = targetEvent.topicId,
            conversationId = targetConv,
            ledgerId = targetLedger,
            originLedgerId = targetLedger,
            target = target,
            targetConversationId = targetConv,
            targetOriginLedgerId = targetLedger,
            targetEventId = targetEvent.id,
            actor = actor,
            emoji = normalizedEmoji,
            updatedAtMs = nowEpochMs,
            audienceOwnerId = targetEvent.audienceOwnerId,
            privateAudienceOnly = targetEvent.privateAudienceOnly,
        )
        appendEventRawLocked(reactionEvent)
        val assignedSeq = db.prepare("SELECT seq FROM dialogue_events WHERE id=?").use { stmt ->
            stmt.bindText(1, reactionEventId)
            if (stmt.step()) stmt.getLong(0) else 0L
        }
        upsertReactionStateLocked(
            targetKey = targetKey,
            target = target,
            actor = actor,
            emoji = normalizedEmoji,
            seq = assignedSeq,
            updatedAtMs = nowEpochMs,
            reactionEventId = reactionEventId,
        )
        val result = DialogueReactionResult(
            target = target,
            conversationId = targetConv,
            originLedgerId = targetLedger,
            eventId = targetEvent.id,
            actor = actor,
            emoji = normalizedEmoji,
            seq = assignedSeq,
            updatedAtMs = nowEpochMs,
            replayed = false,
            unchanged = false,
            reactionEventId = reactionEventId,
        )
        db.prepare("INSERT OR IGNORE INTO dialogue_reaction_requests(device_id,request_id,fingerprint,result_json) VALUES(?,?,?,?)").use { stmt ->
            stmt.bindText(1, deviceId)
            stmt.bindText(2, cleanRequestId)
            stmt.bindText(3, fingerprint)
            stmt.bindText(4, json.encodeToString(result))
            stmt.step()
        }
        result to targetEvent.proactive
    }

    fun appendDeterministicAgentReaction(
        turnId: String,
        target: DialogueReactionTarget,
        ownerId: String,
        recentMessageWindow: Int,
        nowEpochMs: Long,
        chooseEmoji: (String?) -> String?,
    ): DialogueEvent? = transaction {
        val targetEvent = findEventLocked(target.eventId) ?: return@transaction null
        if (targetEvent.kind != DialogueEventKinds.USER_MESSAGE && targetEvent.kind != DialogueEventKinds.FOLLOWUP) {
            return@transaction null
        }
        val targetConv = targetEvent.conversationId?.trim()?.takeIf { it.isNotEmpty() } ?: PRIMARY_CONVERSATION_ID.toString()
        val targetLedger = targetEvent.originLedgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: targetEvent.ledgerId?.trim()?.takeIf { it.isNotEmpty() }
            ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID
        val normalizedTarget = DialogueReactionTarget(targetConv, targetLedger, targetEvent.id)
        if (target != normalizedTarget || targetEvent.privateAudienceOnly ||
            findById(target.eventId)?.deviceId != ownerId ||
            latestOwnerUserEventLocked(targetConv)?.id != target.eventId ||
            hasAgentReactionInRecentOwnerMessages(targetConv, recentMessageWindow)) return@transaction null
        val cleanEmoji = chooseEmoji(latestAgentReactionEmoji(targetConv)) ?: return@transaction null
        require(isSingleAgentEmoji(cleanEmoji)) { "invalid_agent_reaction_emoji" }
        val deterministicId = "reaction:agent:" + OrchestrationHash.sha256Hex(
            "$turnId\u0000$targetConv\u0000$targetLedger\u0000${targetEvent.id}"
        ).take(24)
        findEventLocked(deterministicId)?.let { return@transaction it }

        val targetKey = reactionTargetKey(targetConv, targetLedger, targetEvent.id)
        val existing = getReactionStateLocked(targetKey, "agent")
        if (existing?.emoji != null) {
            return@transaction existing.reactionEventId?.let(::findEventLocked)
        }

        val event = DialogueEvent(
            id = deterministicId,
            kind = DialogueEventKinds.MESSAGE_REACTION,
            role = "system",
            text = "",
            topicId = targetEvent.topicId,
            conversationId = targetConv,
            ledgerId = targetLedger,
            originLedgerId = targetLedger,
            target = normalizedTarget,
            targetConversationId = targetConv,
            targetOriginLedgerId = targetLedger,
            targetEventId = targetEvent.id,
            actor = "agent",
            emoji = cleanEmoji,
            updatedAtMs = nowEpochMs,
            audienceOwnerId = targetEvent.audienceOwnerId,
            privateAudienceOnly = targetEvent.privateAudienceOnly,
        )
        appendEventRawLocked(event)
        val assignedSeq = db.prepare("SELECT seq FROM dialogue_events WHERE id=?").use { stmt ->
            stmt.bindText(1, deterministicId)
            if (stmt.step()) stmt.getLong(0) else 0L
        }
        upsertReactionStateLocked(
            targetKey = targetKey,
            target = normalizedTarget,
            actor = "agent",
            emoji = cleanEmoji,
            seq = assignedSeq,
            updatedAtMs = nowEpochMs,
            reactionEventId = deterministicId,
        )
        event.copy(seq = assignedSeq)
    }

    fun hasAgentReactionInRecentOwnerMessages(conversationId: String, windowSize: Int = 5): Boolean = synchronized(lock) {
        val scopedConv = conversationId.trim().ifEmpty { PRIMARY_CONVERSATION_ID.toString() }
        val isPrimary = scopedConv == PRIMARY_CONVERSATION_ID.toString()
        val sql = if (isPrimary) {
            """
            SELECT id FROM dialogue_events
            WHERE json_extract(payload,'$.kind') IN ('user_message','followup')
              AND (json_extract(payload,'$.conversationId') = ? OR json_extract(payload,'$.conversationId') IS NULL)
            ORDER BY seq DESC LIMIT ?
            """.trimIndent()
        } else {
            """
            SELECT id FROM dialogue_events
            WHERE json_extract(payload,'$.kind') IN ('user_message','followup')
              AND json_extract(payload,'$.conversationId') = ?
            ORDER BY seq DESC LIMIT ?
            """.trimIndent()
        }
        val recentEventIds = db.prepare(sql).use { stmt ->
            stmt.bindText(1, scopedConv)
            stmt.bindLong(2, windowSize.coerceAtLeast(1).toLong())
            buildList {
                while (stmt.step()) add(stmt.getText(0))
            }
        }
        if (recentEventIds.isEmpty()) return@synchronized false
        val placeholders = recentEventIds.joinToString(",") { "?" }
        db.prepare(
            "SELECT 1 FROM dialogue_reaction_state WHERE conversation_id=? AND actor='agent' AND emoji IS NOT NULL AND event_id IN ($placeholders) LIMIT 1"
        ).use { stmt ->
            stmt.bindText(1, scopedConv)
            recentEventIds.forEachIndexed { idx, id -> stmt.bindText(idx + 2, id) }
            stmt.step()
        }
    }

    fun latestAgentReactionEmoji(conversationId: String): String? = synchronized(lock) {
        val scopedConv = conversationId.trim().ifEmpty { PRIMARY_CONVERSATION_ID.toString() }
        db.prepare(
            "SELECT emoji FROM dialogue_reaction_state WHERE conversation_id=? AND actor='agent' AND emoji IS NOT NULL ORDER BY seq DESC LIMIT 1"
        ).use { stmt ->
            stmt.bindText(1, scopedConv)
            if (stmt.step() && !stmt.isNull(0)) stmt.getText(0) else null
        }
    }

    fun previousTextEventBefore(conversationId: String, beforeSeq: Long): DialogueEvent? = synchronized(lock) {
        if (beforeSeq <= 1L) return@synchronized null
        val scopedConv = conversationId.trim().ifEmpty { PRIMARY_CONVERSATION_ID.toString() }
        val isPrimary = scopedConv == PRIMARY_CONVERSATION_ID.toString()
        val sql = if (isPrimary) {
            """
            SELECT seq, payload FROM dialogue_events
            WHERE seq < ?
              AND json_extract(payload,'$.kind') IN ('user_message','followup','assistant_reply','proactive_message','task_result')
              AND (json_extract(payload,'$.conversationId') = ? OR json_extract(payload,'$.conversationId') IS NULL)
            ORDER BY seq DESC LIMIT 1
            """.trimIndent()
        } else {
            """
            SELECT seq, payload FROM dialogue_events
            WHERE seq < ?
              AND json_extract(payload,'$.kind') IN ('user_message','followup','assistant_reply','proactive_message','task_result')
              AND json_extract(payload,'$.conversationId') = ?
            ORDER BY seq DESC LIMIT 1
            """.trimIndent()
        }
        db.prepare(sql).use { stmt ->
            stmt.bindLong(1, beforeSeq)
            stmt.bindText(2, scopedConv)
            if (stmt.step()) json.decodeFromString<DialogueEvent>(stmt.getText(1)).copy(seq = stmt.getLong(0)) else null
        }
    }

    fun recordProactiveDismissal(
        signalId: String,
        action: String,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): Unit = synchronized(lock) {
        val clean = signalId.trim()
        if (clean.isEmpty()) return@synchronized
        db.prepare(
            """
            INSERT INTO proactive_dismissals(signal_id, action, updated_at_ms)
            VALUES(?, ?, ?)
            ON CONFLICT(signal_id) DO UPDATE SET
                action = excluded.action,
                updated_at_ms = excluded.updated_at_ms
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, clean)
            stmt.bindText(2, action)
            stmt.bindLong(3, nowEpochMs)
            stmt.step()
        }
        db.prepare("UPDATE proactive_note_views SET view_json=json_remove(view_json,'$.restored') WHERE signal_id=?").use {
            it.bindText(1, clean)
            it.step()
        }
    }

    /** An owner edit changes the note, never the immutable delivered message. */
    @Serializable
    internal data class NoteView(
        val title: String? = null,
        val body: String? = null,
        val read: Boolean = false,
        val pinned: Boolean = false,
        val restored: Boolean = false,
    )

    internal fun noteViews(): Map<String, NoteView> = synchronized(lock) {
        db.prepare("SELECT signal_id,view_json FROM proactive_note_views ORDER BY updated_at_ms DESC").use { q ->
            buildMap { while (q.step()) put(q.getText(0), json.decodeFromString<NoteView>(q.getText(1))) }
        }
    }

    internal fun saveNoteView(id: String, view: NoteView, now: Long) = synchronized(lock) {
        db.prepare("INSERT OR REPLACE INTO proactive_note_views VALUES(?,?,?)").use { q ->
            q.bindText(1, id)
            q.bindText(2, json.encodeToString(view))
            q.bindLong(3, now)
            q.step()
        }
    }

    /** Only an explicit dismissal is reversible. Muting a topic or disabling an alert is separate. */
    internal fun restoreNote(id: String, now: Long): Boolean = transaction {
        val action = db.prepare("SELECT action FROM proactive_dismissals WHERE signal_id=?").use { q ->
            q.bindText(1, id)
            if (q.step()) q.getText(0) else null
        }
        if (action == null) return@transaction false
        require(action == "dismiss") { "not_dismissed" }
        db.prepare("DELETE FROM proactive_dismissals WHERE signal_id=?").use { q -> q.bindText(1, id); q.step() }
        saveNoteView(id, (noteViews()[id] ?: NoteView()).copy(restored = true), now)
        true
    }

    /** Return only IDs and a stable upper bound, including notes older than the latest client page. */
    internal fun noteSnapshot(viewer: String, includeDismissed: Boolean = false, publicOnly: Boolean = false): Pair<Long, List<String>> = synchronized(lock) {
        db.prepare(
            """
            SELECT e.seq, e.payload FROM dialogue_events e
            WHERE e.id LIKE 'proactive:%'
              AND json_extract(e.payload,'$.kind') = 'proactive_message'
              AND COALESCE(json_extract(e.payload,'$.conversationId'), ?) = ?
              AND (? = 1 OR NOT EXISTS (SELECT 1 FROM proactive_dismissals d WHERE e.id = 'proactive:' || d.signal_id))
            ORDER BY e.seq
            """.trimIndent()
        ).use { stmt ->
            val primary = PRIMARY_CONVERSATION_ID.toString()
            stmt.bindText(1, primary)
            stmt.bindText(2, primary)
            stmt.bindLong(3, if (includeDismissed) 1L else 0L)
            val ids = mutableListOf<String>()
            var through = 0L
            while (stmt.step()) {
                val event = json.decodeFromString<DialogueEvent>(stmt.getText(1))
                if (!event.isVisibleTo(viewer) || (publicOnly && !event.isPublicNote())) continue
                through = stmt.getLong(0)
                ids.add(event.id.removePrefix("proactive:"))
            }
            through to ids
        }
    }

    /** The silent pool may contain much older entries than the incremental client dismissal feed. */
    internal fun dismissedSignalsIn(ids: List<String>): Set<String> = synchronized(lock) {
        if (ids.isEmpty()) return@synchronized emptySet()
        val placeholders = ids.joinToString(",") { "?" }
        db.prepare("SELECT signal_id FROM proactive_dismissals WHERE signal_id IN ($placeholders)").use { stmt ->
            ids.forEachIndexed { index, id -> stmt.bindText(index + 1, id) }
            buildSet { while (stmt.step()) add(stmt.getText(0)) }
        }
    }

    fun listDismissedProactiveSignalIds(limit: Int = 500): List<String> = synchronized(lock) {
        val bounded = limit.coerceIn(1, 2_000)
        db.prepare(
            "SELECT signal_id FROM proactive_dismissals ORDER BY updated_at_ms DESC, signal_id ASC LIMIT ?"
        ).use { stmt ->
            stmt.bindLong(1, bounded.toLong())
            buildList {
                while (stmt.step()) add(stmt.getText(0))
            }
        }
    }

    fun page(
        after: Long,
        limit: Int,
        legacyClient: Boolean = false,
        conversationId: String? = null,
        viewerDeviceId: String? = null,
        supportsReplyRef: Boolean = true,
        supportsReaction: Boolean = true,
        supportsAttachments: Boolean = false,
    ): DialoguePage = synchronized(lock) {
        require(after >= 0 && limit in 1..100)
        val scopedConv = conversationId?.trim()?.takeIf { it.isNotEmpty() }
        if (scopedConv != null) {
            require(scopedConv.length <= 128)
        }
        // Filter audience, conversation scope, reaction feature, and legacy kinds BEFORE LIMIT so cursors never leak hidden events.
        val legacyFilter = if (legacyClient) """
            AND json_extract(e.payload,'$.kind') IN ('user_message','followup','stop_requested','assistant_reply',
                'input_consumed','input_cancelled','process_event','task_result')
            AND (json_extract(e.payload,'$.kind') <> 'stop_requested' OR (
                NOT EXISTS (SELECT 1 FROM dialogue_inputs i WHERE i.id=e.id AND json_extract(i.payload,'$.closedOnArrival')=1)
                AND NOT EXISTS (SELECT 1 FROM dialogue_events late WHERE json_extract(late.payload,'$.kind')='stop_too_late'
                    AND json_extract(late.payload,'$.causedByInputId')=e.id)
            ))
        """ else ""
        val reactionFilter = if (legacyClient || !supportsReaction) {
            " AND json_extract(e.payload,'$.kind') <> 'message_reaction' "
        } else ""
        val dismissedProactiveFilter = """
            AND NOT (
                json_extract(e.payload,'$.kind') = 'proactive_message'
                AND EXISTS (
                    SELECT 1 FROM proactive_dismissals d
                    WHERE e.id = 'proactive:' || d.signal_id
                       OR json_extract(e.payload,'$.proactive.signalId') = d.signal_id
                )
            )
        """.trimIndent()
        // Older native events store the primary conversation as NULL.
        val logicalConversation = "COALESCE(json_extract(e.payload,'$.conversationId'), ?)"
        val conversationFilter = if (scopedConv == null) "" else "AND $logicalConversation = ?"
        val privateAudience = if (scopedConv == null || viewerDeviceId == null) "" else
            "OR json_extract(e.payload,'$.audienceOwnerId') = ?"
        val audienceFilter = "AND (COALESCE(json_extract(e.payload,'$.privateAudienceOnly'), 0) = 0 $privateAudience)"
        val mailWatchGlobalFilter = if (scopedConv == null) "AND COALESCE(json_extract(e.payload,'$.proactive.category'),'') <> 'MAIL_WATCH'" else ""
        val sql = "SELECT e.seq,e.payload FROM dialogue_events e WHERE e.seq>? $legacyFilter $reactionFilter $dismissedProactiveFilter $conversationFilter $audienceFilter $mailWatchGlobalFilter ORDER BY e.seq LIMIT ?"
        val primary = PRIMARY_CONVERSATION_ID.toString()
        val items = db.prepare(sql).use { stmt ->
            var idx = 1
            stmt.bindLong(idx++, after)
            if (scopedConv != null) {
                stmt.bindText(idx++, primary)
                stmt.bindText(idx++, scopedConv)
            }
            if (scopedConv != null && viewerDeviceId != null) stmt.bindText(idx++, viewerDeviceId)
            stmt.bindLong(idx, limit.toLong())
            buildList {
                while (stmt.step()) {
                    var decoded = json.decodeFromString<DialogueEvent>(stmt.getText(1)).copy(seq = stmt.getLong(0), mailConsentReceipt = null, historyDeviceId = null)
                    if (legacyClient && decoded.voiceMessage?.pureVoice == false) {
                        decoded = decoded.copy(text = decoded.historyText())
                    }
                    if (legacyClient || !supportsReplyRef) decoded = decoded.copy(replyTo = null)
                    if (legacyClient || !supportsAttachments) decoded = decoded.copy(attachments = null)
                    add(decoded)
                }
            }
        }
        DialoguePage(items, items.lastOrNull()?.seq ?: after)
    }

    companion object {
        private val USER_REACTION_TARGET_KINDS = setOf(
            DialogueEventKinds.ASSISTANT_REPLY,
            DialogueEventKinds.PROACTIVE_MESSAGE,
            DialogueEventKinds.TASK_RESULT,
        )
        val QUOTABLE_EVENT_KINDS = setOf(
            DialogueEventKinds.USER_MESSAGE,
            DialogueEventKinds.FOLLOWUP,
            DialogueEventKinds.ASSISTANT_REPLY,
            DialogueEventKinds.PROACTIVE_MESSAGE,
            DialogueEventKinds.TASK_RESULT,
        )

        /**
         * 生成最多 80 个字素簇的脱敏单行预览（§5.1）。
         */
        fun buildSanitizedReplyPreview(raw: String, maxGraphemes: Int = 80): String {
            val singleLine = CredentialRedactor.redact(raw)
                .replace(Regex("\\s+"), " ")
                .trim()
            if (singleLine.isEmpty()) return ""
            val breaker = java.text.BreakIterator.getCharacterInstance(java.util.Locale.ROOT)
            breaker.setText(singleLine)
            var count = 0
            var endIdx = 0
            var next = breaker.next()
            while (next != java.text.BreakIterator.DONE && count < maxGraphemes) {
                endIdx = next
                count += 1
                next = breaker.next()
            }
            return if (endIdx < singleLine.length) {
                singleLine.substring(0, endIdx).trimEnd() + "…"
            } else {
                singleLine
            }
        }
    }

    fun plan(id: String): RouterDecision? = synchronized(lock) {
        db.prepare("SELECT payload FROM dialogue_plans WHERE id=?").use { it.bindText(1, id); if (it.step()) json.decodeFromString<RouterDecision>(it.getText(0)) else null }
    }
    fun savePlan(id: String, decision: RouterDecision, inputIds: List<String> = emptyList()) = transaction {
        db.prepare("INSERT OR IGNORE INTO dialogue_plans(id,payload) VALUES(?,?)").use { it.bindText(1, id); it.bindText(2, json.encodeToString(decision)); it.step() }
        // Freeze membership with the decision: recovery must not merge a decided turn with newer inputs.
        inputIds.forEach { inputId ->
            val input = input(inputId) ?: error("Missing Router input: $inputId")
            db.prepare("UPDATE dialogue_inputs SET payload=? WHERE id=?").use {
                it.bindText(1, json.encodeToString(input.copy(routerPlanId = id))); it.bindText(2, inputId); it.step()
            }
        }
    }

    fun processStarted(id: String, owner: String, pid: Long, startedAtMs: Long) = synchronized(lock) {
        db.prepare("INSERT INTO task_processes(id,owner,pid,started_ms) VALUES(?,?,?,?)").use {
            it.bindText(1, id); it.bindText(2, owner); it.bindLong(3, pid); it.bindLong(4, startedAtMs); it.step()
        }
    }

    fun runningProcesses(): List<RecordedTaskProcess> = synchronized(lock) {
        db.prepare("SELECT id,owner,pid,started_ms FROM task_processes WHERE finished=0").use {
            buildList { while (it.step()) add(RecordedTaskProcess(it.getText(0), it.getText(1), it.getLong(2), it.getLong(3))) }
        }
    }

    fun processFinished(id: String, owner: String, topic: String, text: String): Unit = transaction {
        db.prepare("UPDATE task_processes SET finished=1 WHERE id=?").use { it.bindText(1, id); it.step() }
        val eventId = UUID.nameUUIDFromBytes("process:$id".toByteArray()).toString()
        val safe = CredentialRedactor.redact(text)
        insertInput(DialogueInput(eventId, "system", id, "process", safe, topic, owner), id)
        // Model inbox retains bounded output; the public timeline exposes only human-readable activity.
        appendEventRawLocked(DialogueEvent("process:$id", DialogueEventKinds.PROCESS_EVENT, "system", "后台执行状态已更新", topic, owner))
    }
}

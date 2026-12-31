package app.amber.cloud.orchestration

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.execSQL
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.util.UUID
import kotlin.math.pow

@Serializable
data class OpenLoopDetails(
    val questionSummary: String = "",
    val answerSummary: String = "",
    val intent: String = "",
    val searchQuery: String? = null,
    val targetUrl: String? = null,
    val deadlineAtMs: Long? = null,
    val seenFingerprints: List<String> = emptyList(),
    val deliveredFactKeys: List<String> = emptyList(),
    val topicKey: String = "",
    val story: OpenLoopStory? = null,
)

@Serializable
data class OpenLoopRecord(
    val id: String,
    val ownerId: String,
    val conversationId: String,
    val originLedgerId: String,
    val anchorEventId: String,
    val anchorRole: String = "user",
    val anchorPreview: String = "",
    val kind: String = KIND_LATENT,
    val status: String = STATUS_ACTIVE,
    val version: Long = 1L,
    val completeness: Int = 3,
    val stakes: Int = 2,
    val sourceKind: String = SOURCE_PUBLIC,
    val authRef: String? = null,
    val sourceHeadSeq: Long = 0L,
    val nextCheckAtMs: Long? = null,
    val expiresAtMs: Long,
    val attempts: Int = 0,
    val maxAttempts: Int = 2,
    val reactivatedCount: Int = 0,
    val lastRelevantChatAtMs: Long,
    val lastCheckedAtMs: Long? = null,
    val createdAtMs: Long,
    val updatedAtMs: Long,
    val details: OpenLoopDetails = OpenLoopDetails(),
) {
    fun toReplyTo(): DialogueReplyTo = DialogueReplyTo(
        conversationId = conversationId,
        originLedgerId = originLedgerId,
        eventId = anchorEventId,
        role = anchorRole,
        preview = anchorPreview,
    )

    companion object {
        const val KIND_LATENT = "latent"
        const val KIND_MAIL_WATCH = "mail_watch"

        const val STATUS_ACTIVE = "active"
        const val STATUS_OBSERVING = "observing"
        const val STATUS_RESOLVED = "resolved"
        const val STATUS_MUTED = "muted"
        const val STATUS_REVOKED = "revoked"
        const val STATUS_EXPIRED = "expired"

        const val SOURCE_PUBLIC = "public"
        const val SOURCE_MAIL = "mail"
    }
}

@Serializable
data class PendingEvidencePayload(
    val signalId: String,
    val title: String,
    val deliveryText: String,
    val summary: String,
    val sourceLabel: String,
    val factFingerprint: String,
    val score: Int = 16,
    val isPrivate: Boolean = false,
    val sourceUrl: String? = null,
    val gapNotice: String? = null,
    val claimConfigVersion: Long? = null,
    val mailModelDestination: String? = null,
    val resolvesLoop: Boolean = false,
    val deliveryMode: String = "push",
    val adoptedByEventId: String? = null,
    val publishedAtMs: Long? = null,
    val fetchedAtMs: Long? = null,
    val access: String? = null,
    val state: String? = null,
    val timeSensitive: Boolean = false,
    val nextMilestoneAtMs: Long? = null,
    val voiceMessage: DialogueVoiceMessage? = null,
    val hasNewPublicFact: Boolean = false,
)

@Serializable
data class PendingLoopEvidence(
    val id: String,
    val loopId: String,
    val conversationId: String,
    val factKey: String,
    val factVersion: String,
    val sourceKind: String,
    val status: String,
    val expiresAtMs: Long,
    val createdAtMs: Long,
    val payload: PendingEvidencePayload,
) {
    companion object {
        const val STATUS_PENDING = "pending"
        const val STATUS_DELIVERED = "delivered"
        const val STATUS_DISCARDED = "discarded"
        const val STATUS_EXPIRED = "expired"
    }
}

@Serializable
data class MailWatchFilter(
    val from: String? = null,
    val subject: String? = null,
    val keywords: List<String> = emptyList(),
    val threadId: String? = null,
    val summary: String = "",
)

@Serializable
data class MailWatchRecord(
    val id: String,
    val ownerId: String,
    val conversationId: String,
    val originLedgerId: String,
    val anchorEventId: String,
    val pairedDeviceId: String,
    val accountBinding: String,
    val status: String = STATUS_ACTIVE,
    val version: Long = 1L,
    val stableHistoryId: String? = null,
    val pendingStartHistoryId: String? = null,
    val pendingNextPageToken: String? = null,
    val pendingHighWaterHistoryId: String? = null,
    val lastFullCheckAtMs: Long? = null,
    val lastCheckStatus: String = "pending",
    val gapDetected: Boolean = false,
    val gapFromMs: Long? = null,
    val gapToMs: Long? = null,
    val expiresAtMs: Long,
    val createdAtMs: Long,
    val updatedAtMs: Long,
    val filter: MailWatchFilter = MailWatchFilter(),
    val loopId: String? = null,
    val pendingCandidates: List<MailDeltaCandidateItem> = emptyList(),
    val pendingConfigVersion: Long? = null,
) {
    companion object {
        const val STATUS_ACTIVE = "active"
        const val STATUS_PAUSED = "paused"
        const val STATUS_COMPLETED = "completed"
        const val STATUS_REVOKED = "revoked"
        const val STATUS_EXPIRED = "expired"
    }
}

@Serializable
data class MailDeltaCandidateItem(
    val mailRef: String,
    val threadId: String = "",
    val subject: String = "",
    val from: String = "",
    val date: String = "",
    val receivedAtMs: Long? = null,
    val excerpt: String = "",
    val changeType: String = "messageAdded",
    val rediscoveredAfterGap: Boolean = false,
    val mailModelDestination: String? = null,
)

sealed interface OpenLoopCommitOutcome {
    data class Published(val event: DialogueEvent, val loop: OpenLoopRecord) : OpenLoopCommitOutcome
    data class Saved(val mode: String) : OpenLoopCommitOutcome
    data class AlreadyPublished(val eventId: String) : OpenLoopCommitOutcome
    data class Aborted(val reason: String) : OpenLoopCommitOutcome
    data class DeferredForUnrelatedTurn(val evidenceId: String, val latestSeq: Long) : OpenLoopCommitOutcome
}

/**
 * 与 [DialogueEventStore] 共用同一个 orchestration SQLite 连接与锁，
 * 确保 OpenLoop、待处理证据、邮件 watch 游标与 `dialogue_events` 在单事务内一致提交（§4.1、§4.3、§2.5-2.6）。
 */
class OpenLoopStore(
    private val db: SQLiteConnection,
    private val lock: Any,
    private val dialogue: DialogueEventStore,
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }

    init {
        synchronized(lock) {
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS open_loops (
                    id TEXT PRIMARY KEY,
                    owner_id TEXT NOT NULL,
                    conversation_id TEXT NOT NULL,
                    origin_ledger_id TEXT NOT NULL,
                    anchor_event_id TEXT NOT NULL,
                    anchor_role TEXT NOT NULL,
                    anchor_preview TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    status TEXT NOT NULL,
                    version INTEGER NOT NULL DEFAULT 1,
                    completeness INTEGER NOT NULL,
                    stakes INTEGER NOT NULL,
                    source_kind TEXT NOT NULL,
                    auth_ref TEXT,
                    source_head_seq INTEGER NOT NULL DEFAULT 0,
                    next_check_at_ms INTEGER,
                    expires_at_ms INTEGER NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    max_attempts INTEGER NOT NULL DEFAULT 2,
                    reactivated_count INTEGER NOT NULL DEFAULT 0,
                    last_relevant_chat_at_ms INTEGER NOT NULL,
                    last_checked_at_ms INTEGER,
                    created_at_ms INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    record_json TEXT NOT NULL
                )
                """.trimIndent()
            )
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_open_loops_status ON open_loops(status, next_check_at_ms)")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_open_loops_conv ON open_loops(conversation_id, status)")
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS open_loop_evidence (
                    id TEXT PRIMARY KEY,
                    loop_id TEXT NOT NULL,
                    conversation_id TEXT NOT NULL,
                    fact_key TEXT NOT NULL,
                    fact_version TEXT NOT NULL,
                    source_kind TEXT NOT NULL,
                    status TEXT NOT NULL,
                    expires_at_ms INTEGER NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    payload_json TEXT NOT NULL
                )
                """.trimIndent()
            )
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_open_loop_evidence_loop ON open_loop_evidence(loop_id, status)")
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS mail_watches (
                    id TEXT PRIMARY KEY,
                    owner_id TEXT NOT NULL,
                    conversation_id TEXT NOT NULL,
                    origin_ledger_id TEXT NOT NULL,
                    anchor_event_id TEXT NOT NULL,
                    paired_device_id TEXT NOT NULL,
                    account_binding TEXT NOT NULL,
                    status TEXT NOT NULL,
                    version INTEGER NOT NULL DEFAULT 1,
                    stable_history_id TEXT,
                    pending_start_history_id TEXT,
                    pending_next_page_token TEXT,
                    pending_high_water_history_id TEXT,
                    last_full_check_at_ms INTEGER,
                    last_check_status TEXT NOT NULL,
                    gap_detected INTEGER NOT NULL DEFAULT 0,
                    gap_from_ms INTEGER,
                    gap_to_ms INTEGER,
                    expires_at_ms INTEGER NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    record_json TEXT NOT NULL
                )
                """.trimIndent()
            )
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_mail_watches_status ON mail_watches(status, expires_at_ms)")
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS mail_watch_dedup (
                    watch_id TEXT NOT NULL,
                    account_binding TEXT NOT NULL,
                    message_id TEXT NOT NULL,
                    change_type TEXT NOT NULL,
                    processed_at_ms INTEGER NOT NULL,
                    PRIMARY KEY (watch_id, account_binding, message_id, change_type)
                )
                """.trimIndent()
            )
        }
    }

    private fun <T> transaction(block: () -> T): T = dialogue.transaction(block)

    /**
     * 计算 §4.1 优先级分值：`(10 - c)/10 * (s/3) * 0.5^(hoursSinceChat / 72)`。
     */
    fun computePriorityScore(loop: OpenLoopRecord, nowMs: Long): Double {
        val elapsedHours = ((nowMs - loop.lastRelevantChatAtMs).coerceAtLeast(0L)) / 3_600_000.0
        val decay = 0.5.pow(elapsedHours / 72.0)
        return ((10.0 - loop.completeness.coerceIn(0, 10)) / 10.0) *
            (loop.stakes.coerceIn(1, 3) / 3.0) *
            decay
    }

    /**
     * 按 §4.1 策略表创建或更新隐性 OpenLoop：
     * - `c >= 7`: 不建项；
     * - `s >= 2, c <= 3` 且有可查来源: 首个合资格心跳可查，最多 2 次，两次间隔 >= 6h，寿命 <= 7d；
     * - `s >= 2, c in 4..6`: 距最后有关对话 >= 2h，最多 1 次，寿命 <= 7d；
     * - 随口提及 (`s == 1` 或无明确可查来源): 仅留 72h 最小观察项 (`observing`)，0 次搜索；
     * - 上限 20 条活动/观察项；旧轮次 (`sourceHeadSeq < existing.sourceHeadSeq`) 不得重开已关闭项。
     */
    fun createOrUpdateLatentLoop(
        ownerId: String,
        conversationId: String,
        originLedgerId: String,
        anchorEventId: String,
        anchorPreview: String,
        questionSummary: String,
        answerSummary: String,
        intent: String,
        completeness: Int,
        stakes: Int,
        searchQuery: String? = null,
        targetUrl: String? = null,
        deadlineAtMs: Long? = null,
        sourceHeadSeq: Long = 0L,
        nowMs: Long = System.currentTimeMillis(),
        existingLoopId: String? = null,
        story: OpenLoopStory? = null,
        confirmation: String? = null,
    ): OpenLoopRecord? = transaction {
        expireStaleLocked(nowMs)
        if (sourceHeadSeq > 0 && (dialogue.latestOwnerUserEventLocked(conversationId)?.seq ?: 0L) > sourceHeadSeq) {
            return@transaction null
        }
        if (dialogue.findEvent(anchorEventId)?.privateAudienceOnly == true) return@transaction null
        val c = completeness.coerceIn(0, 10)
        val s = stakes.coerceIn(1, 3)
        if (existingLoopId != null) {
            val existing = getLoopLocked(existingLoopId) ?: return@transaction null
            if (existing.kind != OpenLoopRecord.KIND_LATENT || existing.ownerId != ownerId ||
                existing.conversationId != conversationId || existing.originLedgerId != originLedgerId ||
                existing.status !in ACTIVE_OR_OBSERVING_STATUSES || story == null && existing.details.story != null
            ) return@transaction null
        }
        val cleanIntent = intent.trim().take(64)
        val isNewsFollowup = cleanIntent == INTENT_NEWS_FOLLOWUP
        if (story != null) return@transaction upsertStoryLocked(
            ownerId, conversationId, originLedgerId, anchorEventId, anchorPreview, questionSummary,
            answerSummary, cleanIntent, c, s, searchQuery, sourceHeadSeq, nowMs, existingLoopId, story, confirmation,
        )
        if (c >= 7 && !isNewsFollowup) {
            if (existingLoopId != null) {
                val prev = getLoopLocked(existingLoopId)
                if (prev != null && prev.status in ACTIVE_OR_OBSERVING_STATUSES && sourceHeadSeq >= prev.sourceHeadSeq) {
                    updateLoopLocked(
                        prev.copy(
                            status = OpenLoopRecord.STATUS_RESOLVED,
                            version = prev.version + 1L,
                            completeness = c,
                            updatedAtMs = nowMs,
                        )
                    )
                }
            }
            return@transaction null
        }

        val cleanConv = conversationId.trim().ifEmpty { PRIMARY_CONVERSATION_ID.toString() }
        val cleanLedger = originLedgerId.trim().ifEmpty { DEFAULT_CLOUD_ORIGIN_LEDGER_ID }
        val cleanQuestion = CredentialRedactor.redact(questionSummary.trim()).take(MAX_SUMMARY_CHARS)
        val cleanAnswer = CredentialRedactor.redact(answerSummary.trim()).take(MAX_SUMMARY_CHARS)
        val cleanPreview = DialogueEventStore.buildSanitizedReplyPreview(anchorPreview.ifBlank { cleanQuestion })
        val cleanQuery = searchQuery?.trim()?.takeIf { it.isNotEmpty() }?.let { CredentialRedactor.redact(it).take(240) }
        val cleanUrl = targetUrl?.trim()?.takeIf { it.startsWith("http://") || it.startsWith("https://") }?.take(512)
        val hasVerifiableEvidence = cleanQuery != null || cleanUrl != null

        if (existingLoopId != null) {
            val prev = getLoopLocked(existingLoopId)
            if (prev != null) {
                // Async extraction from an older turn must never reopen a closed/muted/revoked loop.
                if (prev.status !in ACTIVE_OR_OBSERVING_STATUSES) return@transaction null
                if (sourceHeadSeq > 0L && sourceHeadSeq < prev.sourceHeadSeq) return@transaction null

                // Reactivation of a 72h observing item on relevant re-ask: at most 1 reactivation restoring checks.
                if (prev.status == OpenLoopRecord.STATUS_OBSERVING) {
                    if (prev.reactivatedCount >= 1 || nowMs > prev.expiresAtMs) return@transaction prev
                    val reactivatingNews = isNewsFollowup || prev.details.intent == INTENT_NEWS_FOLLOWUP
                    val effectiveQuery = cleanQuery ?: prev.details.searchQuery
                    if (reactivatingNews && (anchorEventId == prev.anchorEventId || effectiveQuery == null)) return@transaction prev
                    if (!reactivatingNews && !hasVerifiableEvidence && s < 2) return@transaction prev
                    val nextCheck = when {
                        reactivatingNews -> nowMs + NEWS_FIRST_CHECK_DELAY_MS
                        c <= 3 -> nowMs
                        else -> nowMs + PARTIAL_REPLY_DELAY_MS
                    }
                    val reactivatedMaxAttempts = if (reactivatingNews) prev.attempts + 2 else prev.attempts + 1
                    val reactivatedExpiresAtMs = if (reactivatingNews) {
                        minOf(prev.createdAtMs + MAX_LATENT_LIFETIME_MS, nowMs + OBSERVING_LIFETIME_MS)
                    } else {
                        minOf(prev.createdAtMs + MAX_LATENT_LIFETIME_MS, nowMs + MAX_LATENT_LIFETIME_MS)
                    }
                    val reactivated = prev.copy(
                        originLedgerId = cleanLedger,
                        anchorEventId = anchorEventId,
                        anchorPreview = cleanPreview,
                        status = OpenLoopRecord.STATUS_ACTIVE,
                        version = prev.version + 1L,
                        completeness = c,
                        stakes = maxOf(s, 2),
                        sourceHeadSeq = maxOf(prev.sourceHeadSeq, sourceHeadSeq),
                        nextCheckAtMs = nextCheck,
                        expiresAtMs = reactivatedExpiresAtMs,
                        maxAttempts = reactivatedMaxAttempts,
                        reactivatedCount = prev.reactivatedCount + 1,
                        lastRelevantChatAtMs = nowMs,
                        updatedAtMs = nowMs,
                        details = prev.details.copy(
                            questionSummary = cleanQuestion.ifBlank { prev.details.questionSummary },
                            answerSummary = cleanAnswer.ifBlank { prev.details.answerSummary },
                            intent = if (reactivatingNews) INTENT_NEWS_FOLLOWUP else cleanIntent.ifBlank { prev.details.intent },
                            searchQuery = effectiveQuery,
                            targetUrl = cleanUrl ?: prev.details.targetUrl,
                            deadlineAtMs = deadlineAtMs ?: prev.details.deadlineAtMs,
                        ),
                    )
                    updateLoopLocked(reactivated)
                    return@transaction reactivated
                }
            }
        }

        if (isNewsFollowup && cleanQuery == null) return@transaction null

        // Enforce 20 active/observing cap without evicting explicit mail watches.
        val currentCount = countActiveOrObservingLocked()
        if (currentCount >= MAX_ACTIVE_OR_OBSERVING_LOOPS) {
            val evictable = listLoopsByStatusLocked(setOf(OpenLoopRecord.STATUS_OBSERVING))
                .filter { it.kind == OpenLoopRecord.KIND_LATENT }
                .minByOrNull { it.updatedAtMs }
            if (evictable != null) {
                expireLoopLocked(evictable, nowMs)
            } else {
                return@transaction null
            }
        }

        val isObservingOnly = isNewsFollowup || s < 2 || !hasVerifiableEvidence
        val status = if (isObservingOnly) OpenLoopRecord.STATUS_OBSERVING else OpenLoopRecord.STATUS_ACTIVE
        val maxAttempts = when {
            isObservingOnly -> 0
            c <= 3 -> 2
            else -> 1
        }
        val nextCheckAtMs = when {
            isObservingOnly -> null
            c <= 3 -> nowMs
            else -> nowMs + PARTIAL_REPLY_DELAY_MS
        }
        val expiresAtMs = if (isObservingOnly) {
            nowMs + OBSERVING_LIFETIME_MS
        } else {
            val boundedDeadline = deadlineAtMs?.takeIf { it > nowMs }
            val sevenDays = nowMs + MAX_LATENT_LIFETIME_MS
            if (boundedDeadline != null) minOf(boundedDeadline + 6 * 3_600_000L, sevenDays) else sevenDays
        }

        val id = "loop_" + UUID.randomUUID().toString().replace("-", "").take(12)
        val effectiveHeadSeq = if (sourceHeadSeq > 0L) sourceHeadSeq else (dialogue.latestOwnerUserEventLocked(cleanConv)?.seq ?: 0L)
        val topicKey = "openloop:$cleanConv:${OrchestrationHash.sha256Hex(cleanQuestion.lowercase()).take(12)}"
        val record = OpenLoopRecord(
            id = id,
            ownerId = ownerId.trim().ifEmpty { "owner" },
            conversationId = cleanConv,
            originLedgerId = cleanLedger,
            anchorEventId = anchorEventId.trim(),
            anchorRole = "user",
            anchorPreview = cleanPreview,
            kind = OpenLoopRecord.KIND_LATENT,
            status = status,
            version = 1L,
            completeness = c,
            stakes = s,
            sourceKind = OpenLoopRecord.SOURCE_PUBLIC,
            authRef = null,
            sourceHeadSeq = effectiveHeadSeq,
            nextCheckAtMs = nextCheckAtMs,
            expiresAtMs = expiresAtMs,
            attempts = 0,
            maxAttempts = maxAttempts,
            reactivatedCount = 0,
            lastRelevantChatAtMs = nowMs,
            lastCheckedAtMs = null,
            createdAtMs = nowMs,
            updatedAtMs = nowMs,
            details = OpenLoopDetails(
                questionSummary = cleanQuestion,
                answerSummary = cleanAnswer,
                intent = intent.trim().take(64),
                searchQuery = cleanQuery,
                targetUrl = cleanUrl,
                deadlineAtMs = deadlineAtMs,
                seenFingerprints = emptyList(),
                deliveredFactKeys = emptyList(),
                topicKey = topicKey,
            ),
        )
        insertLoopLocked(record)
        record
    }

    private fun upsertStoryLocked(
        owner: String, conversation: String, ledger: String, anchor: String, preview: String,
        question: String, answer: String, intent: String, completeness: Int, stakes: Int,
        query: String?, head: Long, now: Long, existingId: String?, incoming: OpenLoopStory, confirmation: String?,
    ): OpenLoopRecord? {
        val local = incoming.origin == "local"
        if (incoming.origin !in setOf("local", "cloud") || incoming.mode !in setOf("observe", "probe", "active", "explicit") ||
            owner.isBlank() || conversation.isBlank() || anchor.isBlank() || incoming.subjectKey.isBlank() ||
            incoming.facet.isBlank() || query.isNullOrBlank()) return null
        if (local && (owner != incoming.localDeviceId || incoming.localConversationId.isNullOrBlank() ||
                incoming.localAnchorMessageId.isNullOrBlank())) return null
        val subject = incoming.subjectKey.storyLine().lowercase()
        val facet = incoming.facet.storyLine()
        val scope = listLoopsByStatusLocked(ACTIVE_OR_OBSERVING_STATUSES).filter {
            it.kind == OpenLoopRecord.KIND_LATENT && it.ownerId == owner &&
                it.conversationId == conversation && it.originLedgerId == ledger &&
                (it.details.story?.origin ?: "cloud") == incoming.origin &&
                (!local || it.details.story?.localConversationId == incoming.localConversationId)
        }
        // The same signal can be extracted twice with different phrasing.
        scope.firstOrNull { it.details.story?.lastSignalEventId == anchor }?.let { return it }
        val previous = if (existingId != null) scope.find { it.id == existingId } ?: return null else
            scope.firstOrNull { it.details.story?.let { old ->
                old.subjectKey == subject && old.facet.equals(facet, ignoreCase = true)
            } == true }
        if (previous != null && head > 0 && head < previous.sourceHeadSeq) return null
        val old = previous?.details?.story
        if (previous?.anchorEventId == anchor) return previous
        // Retried uploads must not resurrect stopped cards.
        if (db.prepare("SELECT 1 FROM open_loops WHERE owner_id=? AND anchor_event_id=? AND kind='latent' AND status NOT IN ('active','observing') LIMIT 1").use {
                it.bindText(1, owner)
                it.bindText(2, anchor)
                it.step()
            }) return null
        if (previous == null && countActiveOrObservingLocked() >= MAX_ACTIVE_OR_OBSERVING_LOOPS) return null
        val mode = when {
            incoming.mode == "explicit" || old?.promisedToWatch == true -> "explicit"
            previous != null -> "active"
            else -> incoming.mode
        }
        val observing = mode == "observe"
        val id = previous?.id ?: "loop_" + UUID.randomUUID().toString().replace("-", "").take(12)
        val expires = now + if (observing) OBSERVING_LIFETIME_MS else MAX_LATENT_LIFETIME_MS
        val milestone = (incoming.nextMilestoneAtMs ?: old?.nextMilestoneAtMs)?.takeIf { it > now && it < expires }
        val attempts = previous?.attempts ?: 0
        val maxAttempts = when (mode) {
            "observe" -> 0
            "probe" -> 2
            else -> 3
        }
        val nextCheck = when {
            observing || attempts >= maxAttempts -> null
            milestone != null -> milestone
            mode == "probe" -> now + 48L * 3_600_000L
            else -> minOf(previous?.nextCheckAtMs ?: Long.MAX_VALUE, now + NEWS_FIRST_CHECK_DELAY_MS)
        }
        // Cloud extraction is advisory. It cannot acknowledge a pending fact on the user's behalf.
        val pending = if (previous == null) emptyList() else listPendingEvidence(id, now, deliveryMode = null)
        val unconfirmed = pending.map { factIdentity(it.payload.summary) }.toSet()
        val incomingFacts = if (local) incoming.knownFacts else incoming.knownFacts.filterNot { factIdentity(it) in unconfirmed }
        val story = OpenLoopStory(
            subjectKey = old?.subjectKey ?: subject,
            facet = old?.facet ?: facet,
            mode = mode,
            state = incoming.state.storyLine().ifBlank { old?.state ?: answer.storyLine() },
            knownFacts = compactFacts(old?.knownFacts.orEmpty() + incomingFacts),
            lastSignalEventId = anchor,
            nextMilestoneAtMs = milestone,
            promisedToWatch = mode == "explicit",
            origin = incoming.origin,
            localDeviceId = incoming.localDeviceId.takeIf { local },
            localConversationId = incoming.localConversationId.takeIf { local },
            localAnchorMessageId = incoming.localAnchorMessageId.takeIf { local },
        )
        val record = OpenLoopRecord(
            id = id, ownerId = owner, conversationId = conversation, originLedgerId = ledger,
            anchorEventId = anchor, anchorPreview = if (local) "" else DialogueEventStore.buildSanitizedReplyPreview(preview),
            status = if (observing) OpenLoopRecord.STATUS_OBSERVING else OpenLoopRecord.STATUS_ACTIVE,
            version = (previous?.version ?: 0L) + 1, completeness = completeness, stakes = stakes,
            sourceHeadSeq = if (head > 0) head else dialogue.latestOwnerUserEventLocked(conversation)?.seq ?: 0,
            nextCheckAtMs = nextCheck, expiresAtMs = expires, attempts = attempts, maxAttempts = maxAttempts,
            lastRelevantChatAtMs = now, lastCheckedAtMs = previous?.lastCheckedAtMs,
            createdAtMs = previous?.createdAtMs ?: now, updatedAtMs = now,
            details = (previous?.details ?: OpenLoopDetails(topicKey = "openloop:$id")).copy(
                questionSummary = question.storyLine(), answerSummary = answer.storyLine(),
                intent = intent, searchQuery = query.storyLine(240), targetUrl = null, story = story,
            ),
        )
        if (previous == null) insertLoopLocked(record) else {
            updateLoopLocked(record)
            // The local card is itself the device's receipt for facts already shown there.
            if (local) pending.filter {
                story.knownFacts.any { known -> factIdentity(known) == factIdentity(it.payload.summary) }
            }.forEach { markEvidenceStatusLocked(it.id, PendingLoopEvidence.STATUS_DISCARDED) }
        }
        // An acknowledgement and its promise become visible together, only after COMMIT.
        if (!local && story.promisedToWatch && old?.promisedToWatch != true && !confirmation.isNullOrBlank()) {
            dialogue.appendEventInActiveTransactionLocked(DialogueEvent(
                id = "watch:$id", kind = DialogueEventKinds.ASSISTANT_REPLY, role = "assistant",
                text = confirmation.storyLine(), topicId = id, conversationId = conversation,
                ledgerId = ledger, causedByInputId = anchor, replyTo = record.toReplyTo(), createdAtMs = now,
            ))
        }
        return record
    }

    /**
     * 显式创建限定 Gmail 跟进授权（§2.5、§3、§4.1）：
     * - 绑定 owner、conversationId、pairedDeviceId、accountBinding、窄筛选与到期日（默认 72h，上限 7d）；
     * - 达 20 条上限时抛出异常提示主人，绝不静默挤掉已承诺事项；
     * - 同步创建关联的 `mail_watch` OpenLoop（独立生命周期，不受隐性“最多 2 次”限制）。
     */
    fun createMailWatch(
        ownerId: String,
        conversationId: String,
        originLedgerId: String,
        anchorEventId: String,
        anchorPreview: String,
        pairedDeviceId: String,
        accountBinding: String,
        filter: MailWatchFilter,
        initialHistoryId: String?,
        durationHours: Int = DEFAULT_MAIL_WATCH_HOURS,
        nowMs: Long = System.currentTimeMillis(),
    ): Pair<MailWatchRecord, OpenLoopRecord> = transaction {
        expireStaleLocked(nowMs)
        val cleanConv = conversationId.trim()
        val cleanDevice = pairedDeviceId.trim()
        val cleanBinding = accountBinding.trim().lowercase()
        require(cleanConv.isNotEmpty()) { "缺少原逻辑会话 conversationId，无法开启邮件跟进" }
        require(cleanDevice.isNotEmpty()) { "缺少已配对 Mac 设备 ID" }
        require(cleanBinding.isNotEmpty()) { "缺少已绑定的 Gmail 账号" }
        val hasNarrowFilter = !filter.from.isNullOrBlank() ||
            !filter.subject.isNullOrBlank() ||
            !filter.threadId.isNullOrBlank() ||
            filter.keywords.any { it.isNotBlank() }
        require(hasNarrowFilter) { "邮件跟进必须指定至少一项窄筛选条件（发件人/主题/关键词/线程）" }
        require(durationHours in 1..MAX_MAIL_WATCH_HOURS) { "邮件跟进有效期必须在 1..$MAX_MAIL_WATCH_HOURS 小时之间" }

        // Explicit watch must NEVER silently evict existing loops; prompt the owner when cap (20) is reached.
        if (countActiveOrObservingLocked() >= MAX_ACTIVE_OR_OBSERVING_LOOPS) {
            throw IllegalStateException("open_loop_limit_reached: 活动跟进事项已达 $MAX_ACTIVE_OR_OBSERVING_LOOPS 条上限，请先关闭或取消部分事项后再开启新的邮件跟进")
        }

        val cleanFilter = MailWatchFilter(
            from = filter.from?.trim()?.takeIf { it.isNotEmpty() }?.let { CredentialRedactor.redact(it).take(160) },
            subject = filter.subject?.trim()?.takeIf { it.isNotEmpty() }?.let { CredentialRedactor.redact(it).take(160) },
            keywords = filter.keywords.mapNotNull { it.trim().takeIf(String::isNotEmpty)?.let(CredentialRedactor::redact)?.take(64) }.distinct().take(6),
            threadId = filter.threadId?.trim()?.takeIf { it.isNotEmpty() }?.take(128),
            summary = CredentialRedactor.redact(filter.summary.trim()).take(MAX_SUMMARY_CHARS),
        )
        val cleanLedger = originLedgerId.trim().ifEmpty { DEFAULT_CLOUD_ORIGIN_LEDGER_ID }
        val cleanPreview = DialogueEventStore.buildSanitizedReplyPreview(anchorPreview.ifBlank { cleanFilter.summary })
        val watchId = "mwatch_" + UUID.randomUUID().toString().replace("-", "").take(12)
        val loopId = "loop_" + UUID.randomUUID().toString().replace("-", "").take(12)
        val expiresAt = nowMs + durationHours * 3_600_000L
        val headSeq = dialogue.latestOwnerUserEventLocked(cleanConv)?.seq ?: 0L

        val watch = MailWatchRecord(
            id = watchId,
            ownerId = ownerId.trim().ifEmpty { "owner" },
            conversationId = cleanConv,
            originLedgerId = cleanLedger,
            anchorEventId = anchorEventId.trim(),
            pairedDeviceId = cleanDevice,
            accountBinding = cleanBinding,
            status = MailWatchRecord.STATUS_ACTIVE,
            version = 1L,
            stableHistoryId = initialHistoryId?.trim()?.takeIf { it.isNotEmpty() },
            lastFullCheckAtMs = if (!initialHistoryId.isNullOrBlank()) nowMs else null,
            lastCheckStatus = if (!initialHistoryId.isNullOrBlank()) "armed" else "baseline_pending",
            expiresAtMs = expiresAt,
            createdAtMs = nowMs,
            updatedAtMs = nowMs,
            filter = cleanFilter,
            loopId = loopId,
        )
        val loop = OpenLoopRecord(
            id = loopId,
            ownerId = watch.ownerId,
            conversationId = cleanConv,
            originLedgerId = cleanLedger,
            anchorEventId = anchorEventId.trim(),
            anchorRole = "user",
            anchorPreview = cleanPreview,
            kind = OpenLoopRecord.KIND_MAIL_WATCH,
            status = OpenLoopRecord.STATUS_ACTIVE,
            version = 1L,
            completeness = 2,
            stakes = 3,
            sourceKind = OpenLoopRecord.SOURCE_MAIL,
            authRef = watchId,
            sourceHeadSeq = headSeq,
            nextCheckAtMs = nowMs,
            expiresAtMs = expiresAt,
            attempts = 0,
            maxAttempts = Int.MAX_VALUE,
            reactivatedCount = 0,
            lastRelevantChatAtMs = nowMs,
            lastCheckedAtMs = null,
            createdAtMs = nowMs,
            updatedAtMs = nowMs,
            details = OpenLoopDetails(
                questionSummary = cleanFilter.summary.ifBlank { "等待指定 Gmail 新来信" }.take(MAX_SUMMARY_CHARS),
                answerSummary = "",
                intent = "explicit_mail_watch",
                deadlineAtMs = expiresAt,
                topicKey = "mail:watch:$watchId",
            ),
        )
        insertMailWatchLocked(watch)
        insertLoopLocked(loop)
        watch to loop
    }

    /** Only the creating device may resume a public story. Mute scrubs the question and query,
     * so resumption must supply fresh text and never retrieves scrubbed content. */
    internal fun editPublicStory(
        id: String, owner: String, revision: Long, resume: Boolean, question: String?, query: String?, now: Long,
    ): OpenLoopRecord? = transaction {
        val old = getLoopLocked(id) ?: return@transaction null
        val story = old.details.story ?: return@transaction null
        if (old.ownerId != owner || old.version != revision || old.expiresAtMs <= now ||
            old.kind != OpenLoopRecord.KIND_LATENT || old.sourceKind != OpenLoopRecord.SOURCE_PUBLIC ||
            old.authRef != null || old.conversationId != PRIMARY_CONVERSATION_ID.toString()) return@transaction null
        if (resume) {
            if (old.status != OpenLoopRecord.STATUS_MUTED || question.isNullOrBlank() || query.isNullOrBlank() ||
                countActiveOrObservingLocked() >= MAX_ACTIVE_OR_OBSERVING_LOOPS) return@transaction null
        } else if (old.status !in ACTIVE_OR_OBSERVING_STATUSES) return@transaction null
        val observe = story.mode == "observe"
        val updated = old.copy(
            version = old.version + 1,
            updatedAtMs = now,
            status = if (!resume) old.status else if (observe) OpenLoopRecord.STATUS_OBSERVING else OpenLoopRecord.STATUS_ACTIVE,
            nextCheckAtMs = if (!resume) old.nextCheckAtMs else if (observe) null else now + NEWS_FIRST_CHECK_DELAY_MS,
            attempts = if (resume) 0 else old.attempts,
            details = old.details.copy(questionSummary = question ?: old.details.questionSummary, searchQuery = query ?: old.details.searchQuery),
        )
        updateLoopLocked(updated)
        discardEvidenceForLoopLocked(id)
        updated
    }

    fun getLoop(id: String): OpenLoopRecord? = synchronized(lock) { getLoopLocked(id) }

    fun getMailWatch(id: String): MailWatchRecord? = synchronized(lock) { getMailWatchLocked(id) }

    fun listLoops(
        statuses: Set<String>? = null,
        conversationId: String? = null,
    ): List<OpenLoopRecord> = synchronized(lock) {
        val all = listLoopsByStatusLocked(statuses)
        if (conversationId == null) all else all.filter { it.conversationId == conversationId }
    }

    fun listMailWatches(
        includeInactive: Boolean = false,
        conversationId: String? = null,
    ): List<MailWatchRecord> = synchronized(lock) {
        val sql = if (includeInactive) {
            "SELECT * FROM mail_watches ORDER BY created_at_ms DESC"
        } else {
            "SELECT * FROM mail_watches WHERE status IN ('active','paused') ORDER BY created_at_ms DESC"
        }
        val items = db.prepare(sql).use { stmt ->
            buildList {
                while (stmt.step()) add(readMailWatchRow(stmt))
            }
        }
        if (conversationId == null) items else items.filter { it.conversationId == conversationId }
    }

    fun listPendingEvidence(
        loopId: String? = null,
        nowMs: Long = System.currentTimeMillis(),
        deliveryMode: String? = "push",
    ): List<PendingLoopEvidence> = synchronized(lock) {
        val sql = if (loopId != null) {
            "SELECT * FROM open_loop_evidence WHERE loop_id=? AND status='pending' AND expires_at_ms>? ORDER BY created_at_ms ASC"
        } else {
            "SELECT * FROM open_loop_evidence WHERE status='pending' AND expires_at_ms>? ORDER BY created_at_ms ASC"
        }
        db.prepare(sql).use { stmt ->
            var idx = 1
            if (loopId != null) stmt.bindText(idx++, loopId)
            stmt.bindLong(idx, nowMs)
            buildList {
                while (stmt.step()) {
                    val row = readEvidenceRow(stmt)
                    if (deliveryMode == null || row.payload.deliveryMode == deliveryMode) add(row)
                }
            }
        }
    }

    fun listDeliveredFacts(nowMs: Long): List<PendingLoopEvidence> = synchronized(lock) {
        db.prepare("""
            SELECT e.* FROM open_loop_evidence e JOIN open_loops l ON l.id=e.loop_id
            WHERE e.status='delivered' AND e.source_kind='public' AND e.expires_at_ms>?
              AND l.status NOT IN ('revoked','muted') AND l.kind='latent'
            ORDER BY e.created_at_ms DESC LIMIT 100
        """.trimIndent()).use { stmt ->
            stmt.bindLong(1, nowMs)
            buildList {
                while (stmt.step()) {
                    val row = readEvidenceRow(stmt)
                    if (!row.payload.isPrivate) add(row)
                }
            }
        }
    }

    internal fun adoptHeldEvidence(evidenceId: String, eventId: String, nowMs: Long): Boolean = transaction {
        val held = db.prepare("SELECT * FROM open_loop_evidence WHERE id=? AND status='pending' AND expires_at_ms>?").use {
            it.bindText(1, evidenceId)
            it.bindLong(2, nowMs)
            if (it.step()) readEvidenceRow(it) else null
        } ?: return@transaction false
        val loop = getLoopLocked(held.loopId) ?: return@transaction false
        val reply = dialogue.findEvent(eventId) ?: return@transaction false
        if (held.payload.deliveryMode != "hold_for_chat" || held.payload.isPrivate ||
            loop.kind != OpenLoopRecord.KIND_LATENT || loop.status !in ACTIVE_OR_OBSERVING_STATUSES + OpenLoopRecord.STATUS_EXPIRED ||
            reply.kind != DialogueEventKinds.ASSISTANT_REPLY || reply.privateAudienceOnly ||
            (reply.conversationId ?: PRIMARY_CONVERSATION_ID.toString()) != loop.conversationId) return@transaction false
        val input = reply.causedByInputId?.let(dialogue::findById) ?: return@transaction false
        if (input.deviceId != loop.ownerId || input.privateAudienceOnly || input.kind != "message" ||
            !reply.id.startsWith("reply:${input.id}:") || !reply.mentionsHeldFact(held.payload.summary)) return@transaction false
        saveEvidenceLocked(held.copy(
            status = PendingLoopEvidence.STATUS_DELIVERED, createdAtMs = nowMs, expiresAtMs = nowMs + FACT_RETENTION_MS,
            payload = held.payload.copy(adoptedByEventId = eventId),
        ))
        updateLoopLocked(loop.copy(
            version = loop.version + 1, updatedAtMs = nowMs,
            status = if (held.payload.resolvesLoop) OpenLoopRecord.STATUS_RESOLVED else loop.status,
            nextCheckAtMs = loop.nextCheckAtMs.takeUnless { held.payload.resolvesLoop },
            details = loop.details.copy(
                deliveredFactKeys = (loop.details.deliveredFactKeys + held.factKey).distinct().takeLast(MAX_FACT_FINGERPRINTS),
                story = loop.details.story?.let { it.withProgress(null, it.nextMilestoneAtMs, held.payload.summary) },
            ),
        ))
        true
    }

    /**
     * 选择下一个到期的待检查 OpenLoop（§4.1 优先级公式）。
     * 对持续邮件监看：若存在其他到期项且 `mailSpreadIntervalMs > 0`，按上次检查时间摊开，给其他事项留机会。
     */
    fun selectNextDueLoop(
        nowMs: Long,
        mailSpreadIntervalMs: Long = 0L,
        includePublicLoops: Boolean = true,
        pairedDeviceIds: Set<String>? = null,
    ): OpenLoopRecord? = transaction {
        expireStaleLocked(nowMs)
        val candidates = listLoopsByStatusLocked(setOf(OpenLoopRecord.STATUS_ACTIVE))
            .filter { loop ->
                (includePublicLoops || loop.kind == OpenLoopRecord.KIND_MAIL_WATCH) &&
                    (loop.details.story?.origin != "local" || pairedDeviceIds == null || loop.ownerId in pairedDeviceIds) &&
                    (loop.kind != OpenLoopRecord.KIND_MAIL_WATCH ||
                        loop.authRef?.let(::getMailWatchLocked)?.status == MailWatchRecord.STATUS_ACTIVE) &&
                    loop.expiresAtMs > nowMs &&
                    loop.attempts < loop.maxAttempts &&
                    (loop.nextCheckAtMs == null || loop.nextCheckAtMs <= nowMs)
            }
        if (candidates.isEmpty()) return@transaction null

        val nonMailDue = candidates.filter { it.kind != OpenLoopRecord.KIND_MAIL_WATCH }
        val filtered = if (nonMailDue.isNotEmpty() && mailSpreadIntervalMs > 0L) {
            candidates.filter { loop ->
                if (loop.kind != OpenLoopRecord.KIND_MAIL_WATCH) true
                else {
                    val last = loop.lastCheckedAtMs
                    last == null || (nowMs - last) >= mailSpreadIntervalMs
                }
            }.ifEmpty { candidates }
        } else {
            candidates
        }

        filtered.sortedWith(
            compareBy<OpenLoopRecord> { it.details.deadlineAtMs == null }
                .thenBy { it.details.deadlineAtMs ?: Long.MAX_VALUE }
                .thenByDescending { computePriorityScore(it, nowMs) }
                .thenBy { it.lastCheckedAtMs ?: it.createdAtMs }
        ).firstOrNull()
    }

    /** Persist the attempt before starting public I/O so a crash or a suppressed delivery cannot reset its cap. */
    fun claimPublicAttempt(
        loopId: String,
        expectedVersion: Long,
        nowMs: Long,
        consumeDig: () -> Boolean,
    ): OpenLoopRecord? = transaction {
        val loop = getLoopLocked(loopId) ?: return@transaction null
        if (dialogue.findEvent(loop.anchorEventId)?.privateAudienceOnly == true) {
            expireLoopLocked(loop, nowMs)
            return@transaction null
        }
        if (loop.kind != OpenLoopRecord.KIND_LATENT || loop.status != OpenLoopRecord.STATUS_ACTIVE ||
            loop.version != expectedVersion || loop.expiresAtMs <= nowMs || loop.attempts >= loop.maxAttempts ||
            (loop.nextCheckAtMs ?: 0) > nowMs || !consumeDig()
        ) return@transaction null
        val claimed = loop.copy(
            version = loop.version + 1,
            attempts = loop.attempts + 1,
            nextCheckAtMs = loop.followUpAt(nowMs),
            lastCheckedAtMs = nowMs,
            updatedAtMs = nowMs,
        )
        updateLoopLocked(claimed)
        claimed
    }

    /**
     * 记录一次实际补挖尝试（包括无增量或模型判定静默）；并更新下次检查时间与事实指纹（上限 32）。
     */
    fun recordDigAttempt(
        loopId: String,
        expectedVersion: Long,
        nowMs: Long,
        newFingerprint: String? = null,
        resolved: Boolean = false,
        state: String? = null,
        nextCheckOverrideMs: Long? = null,
    ): OpenLoopRecord? = transaction {
        val current = getLoopLocked(loopId) ?: return@transaction null
        if (current.version != expectedVersion || current.status != OpenLoopRecord.STATUS_ACTIVE) {
            return@transaction null
        }
        val nextAttempts = if (current.kind == OpenLoopRecord.KIND_MAIL_WATCH) current.attempts + 1 else current.attempts
        val nextFingerprints = if (!newFingerprint.isNullOrBlank()) {
            (current.details.seenFingerprints.filterNot { it == newFingerprint } + newFingerprint).takeLast(MAX_FACT_FINGERPRINTS)
        } else {
            current.details.seenFingerprints
        }
        val exhausted = current.kind == OpenLoopRecord.KIND_LATENT && nextAttempts >= current.maxAttempts
        val nextStatus = when {
            resolved -> OpenLoopRecord.STATUS_RESOLVED
            exhausted && current.details.story == null -> OpenLoopRecord.STATUS_EXPIRED
            else -> OpenLoopRecord.STATUS_ACTIVE
        }
        val nextCheck = when {
            nextStatus != OpenLoopRecord.STATUS_ACTIVE || exhausted -> null
            nextCheckOverrideMs != null && nextCheckOverrideMs > nowMs -> nextCheckOverrideMs
            current.kind == OpenLoopRecord.KIND_MAIL_WATCH -> nowMs
            else -> current.followUpAt(nowMs)
        }
        val updated = current.copy(
            status = nextStatus,
            version = current.version + 1L,
            attempts = nextAttempts,
            nextCheckAtMs = nextCheck,
            lastCheckedAtMs = nowMs,
            updatedAtMs = nowMs,
            details = current.details.copy(
                seenFingerprints = nextFingerprints,
                story = current.details.story?.withProgress(state, nextCheckOverrideMs),
            ),
        )
        updateLoopLocked(updated)
        updated
    }

    /** Use the same owner/ledger and quote rules at admission, scoring and the final publish check. */
    internal fun publicTarget(
        ownerId: String, conversationId: String, ledger: String, quote: String?, text: String,
        allowImplicit: Boolean = false, nowMs: Long = System.currentTimeMillis(),
    ): OpenLoopRecord? = synchronized(lock) {
        val held = if (allowImplicit) listPendingEvidence(nowMs = nowMs, deliveryMode = "hold_for_chat")
            .filter { it.conversationId == conversationId }.mapNotNull { getLoopLocked(it.loopId) }
            .filter { it.status == OpenLoopRecord.STATUS_EXPIRED }.distinctBy { it.id } else emptyList()
        val scope = (listLoopsByStatusLocked(ACTIVE_OR_OBSERVING_STATUSES) + held).filter {
            it.conversationId == conversationId && it.ownerId == ownerId && it.originLedgerId == ledger
        }
        val candidates = scope.filter { it.kind == OpenLoopRecord.KIND_LATENT }
        val signals = SIGNAL.findAll(text).map { it.value }.distinct().take(2).toList()
        if (quote == null && signals.size > 1) return@synchronized null
        val signal = signals.singleOrNull()
        val ref = quote ?: signal?.let { "proactive:$it" }
        if (ref != null) {
            val event = dialogue.findEvent(ref)
            if (event?.privateAudienceOnly == true) return@synchronized null
            val key = event?.proactive?.topicKey
            if (event == null && signal != null && quote == null) {
                val pending = listPendingEvidence(nowMs = nowMs, deliveryMode = null)
                    .singleOrNull { !it.payload.isPrivate && it.payload.signalId == signal }
                return@synchronized candidates.singleOrNull { it.id == pending?.loopId }
            }
            return@synchronized candidates.singleOrNull {
                if (key != null) it.details.topicKey == key else it.anchorEventId == ref || ref == "watch:${it.id}"
            }
        }
        val explicit = candidates.filter { it.id in text || it.details.topicKey.isNotEmpty() && it.details.topicKey in text }
        if (explicit.isNotEmpty() || "openloop:" in text || "loop_" in text) return@synchronized explicit.singleOrNull()
        val subject = RESOLUTION_OR_STOP_REGEX.replace(text, "").trim('，', '。', '！', ',', '.', ' ', '了', '吧', '的')
        val matches = candidates.filter { loop ->
            val story = loop.details.story
            listOfNotNull(story?.subjectKey, story?.facet, loop.details.questionSummary, loop.details.searchQuery).any {
                it.length >= 2 && (text.contains(it, true) || subject.length >= 2 && it.contains(subject, true))
            }
        }
        if (matches.isNotEmpty()) return@synchronized matches.singleOrNull()
        candidates.singleOrNull()?.takeIf {
            allowImplicit && scope.size == 1 && (GENERIC_STOP.matches(subject) || !isUserResolutionOrStopText(text))
        }
    }

    internal fun stopPublicTarget(
        ownerId: String, conversationId: String, ledger: String, quote: String?, text: String,
        headSeq: Long, nowMs: Long,
    ): Boolean = transaction {
        val target = publicTarget(ownerId, conversationId, ledger, quote, text, allowImplicit = true, nowMs = nowMs)
            ?: return@transaction false
        if (target.sourceHeadSeq > headSeq || headSeq > 0 && alreadyStoppedLocked(conversationId, headSeq)) return@transaction false
        stopLocked(target, headSeq, nowMs)
        true
    }

    private fun alreadyStoppedLocked(conversation: String, seq: Long) =
        db.prepare("""SELECT 1 FROM open_loops WHERE conversation_id=? AND source_head_seq=? AND status='resolved' AND kind='latent'
            AND json_extract(record_json,'$.searchQuery') IS NULL AND json_extract(record_json,'$.targetUrl') IS NULL LIMIT 1""").use {
            it.bindText(1, conversation)
            it.bindLong(2, seq)
            it.step()
        }

    private fun stopLocked(loop: OpenLoopRecord, seq: Long, nowMs: Long) {
        updateLoopLocked(loop.copy(
            status = OpenLoopRecord.STATUS_RESOLVED, version = loop.version + 1, sourceHeadSeq = seq,
            nextCheckAtMs = null, updatedAtMs = nowMs,
            details = loop.details.copy(searchQuery = null, targetUrl = null),
        ))
        discardEvidenceForLoopLocked(loop.id)
    }

    fun closeLoop(
        loopId: String,
        targetStatus: String,
        nowMs: Long = System.currentTimeMillis(),
        expectedVersion: Long? = null,
        scoringHeadSeq: Long? = null,
    ): Boolean = transaction {
        val current = getLoopLocked(loopId) ?: return@transaction false
        if (expectedVersion != null && current.version != expectedVersion) return@transaction false
        if (scoringHeadSeq != null && (dialogue.latestOwnerUserEventLocked(current.conversationId)?.seq ?: 0L) > scoringHeadSeq) {
            return@transaction false
        }
        if (current.status == targetStatus) return@transaction false
        val scrubBody = targetStatus in setOf(OpenLoopRecord.STATUS_REVOKED, OpenLoopRecord.STATUS_EXPIRED) ||
            (current.kind == OpenLoopRecord.KIND_LATENT && targetStatus == OpenLoopRecord.STATUS_MUTED)
        val updated = current.copy(
            status = targetStatus,
            version = current.version + 1L,
            anchorPreview = if (scrubBody) "" else current.anchorPreview,
            nextCheckAtMs = null,
            updatedAtMs = nowMs,
            details = if (scrubBody) {
                current.details.copy(questionSummary = "", answerSummary = "", searchQuery = null, targetUrl = null,
                    story = if (targetStatus == OpenLoopRecord.STATUS_REVOKED) null else current.details.story)
            } else {
                current.details
            },
        )
        updateLoopLocked(updated)
        discardEvidenceForLoopLocked(loopId)
        if (current.authRef != null) {
            val watch = getMailWatchLocked(current.authRef)
            if (watch != null && watch.status in setOf(MailWatchRecord.STATUS_ACTIVE, MailWatchRecord.STATUS_PAUSED)) {
                val nextWatchStatus = when (targetStatus) {
                    OpenLoopRecord.STATUS_RESOLVED -> MailWatchRecord.STATUS_COMPLETED
                    OpenLoopRecord.STATUS_EXPIRED -> MailWatchRecord.STATUS_EXPIRED
                    else -> MailWatchRecord.STATUS_REVOKED
                }
                updateMailWatchLocked(
                    watch.copy(
                        status = nextWatchStatus,
                        version = watch.version + 1L,
                        pendingNextPageToken = null,
                        updatedAtMs = nowMs,
                    )
                )
            }
        }
        true
    }

    /**
     * 主动删除会话时同步撤销该会话下的所有 OpenLoop 与 MailWatch，并清理锚点预览与待处理证据（§4.1）。
     */
    fun revokeConversation(conversationId: String, nowMs: Long = System.currentTimeMillis()): Int = transaction {
        val cleanConv = conversationId.trim()
        val loops = listLoopsByStatusLocked(null).filter { it.conversationId == cleanConv }
        var revoked = 0
        for (loop in loops) {
            if (loop.status != OpenLoopRecord.STATUS_REVOKED) {
                updateLoopLocked(
                    loop.copy(
                        status = OpenLoopRecord.STATUS_REVOKED,
                        version = loop.version + 1L,
                        anchorPreview = "",
                        nextCheckAtMs = null,
                        updatedAtMs = nowMs,
                        details = loop.details.copy(questionSummary = "", answerSummary = "", searchQuery = null, targetUrl = null, story = null),
                    )
                )
                discardEvidenceForLoopLocked(loop.id)
                revoked += 1
            }
        }
        val watches = db.prepare("SELECT * FROM mail_watches WHERE conversation_id=?").use { stmt ->
            stmt.bindText(1, cleanConv)
            buildList { while (stmt.step()) add(readMailWatchRow(stmt)) }
        }
        for (watch in watches) {
            if (watch.status != MailWatchRecord.STATUS_REVOKED) {
                updateMailWatchLocked(
                    watch.copy(
                        status = MailWatchRecord.STATUS_REVOKED,
                        version = watch.version + 1L,
                        pendingNextPageToken = null,
                        updatedAtMs = nowMs,
                        filter = watch.filter.copy(summary = ""),
                    )
                )
            }
        }
        revoked
    }

    fun revokeMailWatch(watchId: String, reason: String = "revoked", nowMs: Long = System.currentTimeMillis()): Boolean = transaction {
        val watch = getMailWatchLocked(watchId) ?: return@transaction false
        if (watch.status == MailWatchRecord.STATUS_REVOKED) return@transaction false
        updateMailWatchLocked(
            watch.copy(
                status = MailWatchRecord.STATUS_REVOKED,
                version = watch.version + 1L,
                pendingNextPageToken = null,
                lastCheckStatus = reason,
                updatedAtMs = nowMs,
            )
        )
        watch.loopId?.let { loopId ->
            getLoopLocked(loopId)?.let { loop ->
                updateLoopLocked(
                    loop.copy(
                        status = OpenLoopRecord.STATUS_REVOKED,
                        version = loop.version + 1L,
                        anchorPreview = "",
                        nextCheckAtMs = null,
                        updatedAtMs = nowMs,
                        details = loop.details.copy(questionSummary = "", answerSummary = ""),
                    )
                )
                discardEvidenceForLoopLocked(loopId)
            }
        }
        true
    }

    /** Observe every accepted capability advertisement, including revocation and rebinds between ticks. */
    fun reconcileMailWatchAuthorization(deviceId: String, binding: String?, enabled: Boolean, nowMs: Long) = synchronized(lock) {
        for (watch in listMailWatches(includeInactive = false)) {
            if (watch.pairedDeviceId != deviceId) continue
            val rebound = !watch.accountBinding.equals(binding, ignoreCase = true)
            if (enabled && !rebound) continue
            updateMailWatchCheckStatus(
                watch.id, watch.version, if (rebound) "account_binding_changed" else "consent_disabled",
                pauseOrRevoke = MailWatchRecord.STATUS_REVOKED,
                clearCursorOnBindingChange = true, clearPendingCandidates = true, nowMs = nowMs,
            )
        }
    }

    /**
     * 更新邮件 watch 的等待/错误状态（离线、钥匙串锁定、账号变更等，不推进稳定游标）。
     */
    fun updateMailWatchCheckStatus(
        watchId: String,
        expectedVersion: Long,
        statusLabel: String,
        pauseOrRevoke: String? = null,
        clearCursorOnBindingChange: Boolean = false,
        clearPendingCandidates: Boolean = false,
        nextCheckAtMs: Long? = null,
        nowMs: Long = System.currentTimeMillis(),
    ): MailWatchRecord? = transaction {
        val watch = getMailWatchLocked(watchId) ?: return@transaction null
        if (watch.version != expectedVersion) return@transaction null
        val nextStatus = pauseOrRevoke ?: watch.status
        val updated = watch.copy(
            status = nextStatus,
            version = watch.version + 1L,
            stableHistoryId = if (clearCursorOnBindingChange) null else watch.stableHistoryId,
            pendingStartHistoryId = if (clearCursorOnBindingChange) null else watch.pendingStartHistoryId,
            pendingNextPageToken = if (clearCursorOnBindingChange) null else watch.pendingNextPageToken,
            pendingHighWaterHistoryId = if (clearCursorOnBindingChange) null else watch.pendingHighWaterHistoryId,
            lastCheckStatus = statusLabel.take(64),
            pendingCandidates = if (clearPendingCandidates || clearCursorOnBindingChange) emptyList() else watch.pendingCandidates,
            updatedAtMs = nowMs,
        )
        updateMailWatchLocked(updated)
        if (nextCheckAtMs != null) {
            watch.loopId?.let(::getLoopLocked)?.let { loop ->
                updateLoopLocked(loop.copy(version = loop.version + 1, nextCheckAtMs = nextCheckAtMs))
            }
        }
        if (nextStatus == MailWatchRecord.STATUS_REVOKED) {
            watch.loopId?.let { loopId ->
                getLoopLocked(loopId)?.let { loop ->
                    updateLoopLocked(
                        loop.copy(
                            status = OpenLoopRecord.STATUS_REVOKED,
                            version = loop.version + 1L,
                            nextCheckAtMs = null,
                            updatedAtMs = nowMs,
                        )
                    )
                    discardEvidenceForLoopLocked(loopId)
                }
            }
        }
        updated
    }

    /**
     * 在同一 SQLite 事务内持久化一页 Gmail 增量结果（§2.5 & §2.6）：
     * - 写入稳定消息去重键（`watch_id + account_binding + message_id + change_type`），返回本页新增（未曾处理过）的键集合；
     * - 写入续读位点 `nextPageToken` 或在最后一页（`nextPageToken == null`）才把 `stableHistoryId` 提升到高水位并更新 `lastFullCheckAtMs`；
     * - 若发生过期 history 404 重建且存在超窗缺口，持久化 `gapDetected / gapFromMs / gapToMs` 供设置页诚实展示。
     */
    fun persistMailWatchPage(
        watchId: String,
        expectedVersion: Long,
        candidates: List<MailDeltaCandidateItem>,
        configVersion: Long,
        pageHighWaterHistoryId: String?,
        nextPageToken: String?,
        startHistoryIdForBatch: String?,
        gapDetected: Boolean = false,
        gapFromMs: Long? = null,
        gapToMs: Long? = null,
        checkStatus: String = "ok",
        nowMs: Long = System.currentTimeMillis(),
    ): MailWatchRecord? = transaction {
        val watch = getMailWatchLocked(watchId) ?: return@transaction null
        if (watch.version != expectedVersion || watch.status != MailWatchRecord.STATUS_ACTIVE ||
            watch.expiresAtMs <= nowMs || watch.pendingCandidates.isNotEmpty()
        ) {
            return@transaction null
        }

        val freshCandidates = mutableListOf<MailDeltaCandidateItem>()
        for (item in candidates) {
            val inserted = db.prepare(
                """
                INSERT OR IGNORE INTO mail_watch_dedup(watch_id, account_binding, message_id, change_type, processed_at_ms)
                VALUES(?,?,?,?,?) RETURNING message_id
                """.trimIndent()
            ).use { stmt ->
                stmt.bindText(1, watch.id)
                stmt.bindText(2, watch.accountBinding)
                stmt.bindText(3, item.mailRef)
                stmt.bindText(4, item.changeType)
                stmt.bindLong(5, nowMs)
                stmt.step()
            }
            if (inserted) {
                freshCandidates.add(item)
            }
        }

        val cleanToken = nextPageToken?.trim()?.takeIf { it.isNotEmpty() }
        val cleanHighWater = pageHighWaterHistoryId?.trim()?.takeIf { it.isNotEmpty() }
        val effectiveHighWater = cleanHighWater ?: watch.pendingHighWaterHistoryId

        val isFinalPage = cleanToken == null
        val updated = if (isFinalPage) {
            watch.copy(
                version = watch.version + 1L,
                stableHistoryId = effectiveHighWater ?: watch.stableHistoryId,
                pendingStartHistoryId = null,
                pendingNextPageToken = null,
                pendingHighWaterHistoryId = null,
                lastFullCheckAtMs = nowMs,
                lastCheckStatus = if (gapDetected) "history_gap" else checkStatus,
                gapDetected = gapDetected || watch.gapDetected,
                gapFromMs = if (gapDetected) (gapFromMs ?: watch.gapFromMs) else watch.gapFromMs,
                gapToMs = if (gapDetected) (gapToMs ?: watch.gapToMs) else watch.gapToMs,
                updatedAtMs = nowMs,
            )
        } else {
            // Mid-pagination: NEVER advance stableHistoryId until the last page completes!
            watch.copy(
                version = watch.version + 1L,
                pendingStartHistoryId = watch.pendingStartHistoryId ?: startHistoryIdForBatch ?: watch.stableHistoryId,
                pendingNextPageToken = cleanToken,
                pendingHighWaterHistoryId = effectiveHighWater,
                lastCheckStatus = "paginating",
                gapDetected = gapDetected || watch.gapDetected,
                gapFromMs = if (gapDetected) (gapFromMs ?: watch.gapFromMs) else watch.gapFromMs,
                gapToMs = if (gapDetected) (gapToMs ?: watch.gapToMs) else watch.gapToMs,
                updatedAtMs = nowMs,
            )
        }
        val durablePage = updated.copy(pendingCandidates = freshCandidates, pendingConfigVersion = configVersion)
        updateMailWatchLocked(durablePage)
        durablePage
    }

    fun isMailMessageAlreadyProcessed(watchId: String, accountBinding: String, messageId: String, changeType: String = "messageAdded"): Boolean =
        synchronized(lock) {
            db.prepare(
                "SELECT 1 FROM mail_watch_dedup WHERE watch_id=? AND account_binding=? AND message_id=? AND change_type=?"
            ).use { stmt ->
                stmt.bindText(1, watchId)
                stmt.bindText(2, accountBinding.lowercase())
                stmt.bindText(3, messageId)
                stmt.bindText(4, changeType)
                stmt.step()
            }
        }

    fun savePendingEvidence(
        loopId: String,
        conversationId: String,
        factKey: String,
        factVersion: String,
        sourceKind: String,
        payload: PendingEvidencePayload,
        expiresAtMs: Long,
        nowMs: Long = System.currentTimeMillis(),
    ): PendingLoopEvidence = transaction {
        val loop = requireNotNull(getLoopLocked(loopId))
        require(loop.status == OpenLoopRecord.STATUS_ACTIVE && loop.conversationId == conversationId && loop.sourceKind == sourceKind)
        val id = "ev_" + OrchestrationHash.sha256Hex("$loopId|$factKey|$factVersion").take(16)
        val record = PendingLoopEvidence(
            id = id,
            loopId = loopId,
            conversationId = conversationId,
            factKey = factKey,
            factVersion = factVersion,
            sourceKind = sourceKind,
            status = PendingLoopEvidence.STATUS_PENDING,
            expiresAtMs = minOf(expiresAtMs, nowMs + payload.lifetimeMs()),
            createdAtMs = nowMs,
            payload = payload,
        )
        saveEvidenceLocked(record)
        record
    }

    private fun PendingEvidencePayload.lifetimeMs() =
        if (timeSensitive) PUBLIC_OPEN_LOOP_EXPIRY_MS else FACT_RETENTION_MS

    private fun saveEvidenceLocked(record: PendingLoopEvidence) {
        db.prepare(
            """
            INSERT OR REPLACE INTO open_loop_evidence(
                id, loop_id, conversation_id, fact_key, fact_version, source_kind, status, expires_at_ms, created_at_ms, payload_json
            ) VALUES(?,?,?,?,?,?,?,?,?,?)
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, record.id)
            stmt.bindText(2, record.loopId)
            stmt.bindText(3, record.conversationId)
            stmt.bindText(4, record.factKey)
            stmt.bindText(5, record.factVersion)
            stmt.bindText(6, record.sourceKind)
            stmt.bindText(7, record.status)
            stmt.bindLong(8, record.expiresAtMs)
            stmt.bindLong(9, record.createdAtMs)
            stmt.bindText(10, json.encodeToString(record.payload))
            stmt.step()
        }
    }

    internal fun proactiveVoiceGuidance(conversationId: String, nowMs: Long): String =
        dialogue.proactiveVoiceHistory(nowMs, conversationId).guidance(nowMs)

    /**
     * 发布前单事务重核并提交（§4.3.4 & §4.3.5）：
     * 1. 在同一 SQLite 事务内重核 loop 状态/版本、关联 mailWatch 状态/版本与有效期、`source head`；
     * 2. 若自认领后有新用户输入：
     *    - 若用户表达了“解决了/我看到了/不用再查/取消跟进”等关闭意图 -> 立即关闭 loop、作废证据，返回 `Aborted`；
     *    - 若用户只是另聊无关话题 B -> 将证据保留为有期限 `pending` 并推进 `sourceHeadSeq`，供下次按 A 原上下文重评，返回 `DeferredForUnrelatedTurn`；
     * 3. 通过 `preCommitGateCheck`（调用外部单次 `evaluateAndConsumeHeartbeatDelivery`）后，在同一事务内：
     *    - 幂等追加 `proactive:<signalId>` 事件（带规范 `replyTo` 锚点与受众标记）；
     *    - 更新 loop 状态/指纹/已投递事实键与 evidence 为 `delivered`；
     *    - 若是 mailWatch 命中，同步将 watch 置为 `completed`。
     */
    fun commitProactiveDeliveryInTransaction(
        loopId: String,
        expectedLoopVersion: Long,
        expectedSourceHeadSeq: Long,
        expectedWatchVersion: Long? = null,
        evidenceId: String? = null,
        factKey: String,
        factVersion: String,
        payload: PendingEvidencePayload,
        evidenceExpiresAtMs: Long,
        nowMs: Long,
        resolveLoopOnPublish: Boolean,
        isExternalStateValid: () -> Boolean,
        voiceLimit: Int = app.amber.cloud.proactive.InterruptionBudgetConfig().dailyMaxPushes,
        consumeGateOnce: () -> RestraintVerdict.AllowedToPush?,
    ): OpenLoopCommitOutcome = transaction {
        expireStaleLocked(nowMs)
        val loop = getLoopLocked(loopId)
            ?: return@transaction OpenLoopCommitOutcome.Aborted("loop_not_found")
        if (loop.status == OpenLoopRecord.STATUS_RESOLVED && loop.sourceHeadSeq > expectedSourceHeadSeq) {
            return@transaction OpenLoopCommitOutcome.Aborted("user_resolved_before_publish")
        }
        if (loop.status != OpenLoopRecord.STATUS_ACTIVE || loop.expiresAtMs <= nowMs) {
            evidenceId?.let { markEvidenceStatusLocked(it, PendingLoopEvidence.STATUS_DISCARDED) }
            return@transaction OpenLoopCommitOutcome.Aborted("loop_inactive_or_expired")
        }
        if (loop.version != expectedLoopVersion) {
            return@transaction OpenLoopCommitOutcome.Aborted("loop_version_changed")
        }

        val watch = loop.authRef?.let(::getMailWatchLocked)
        if (loop.kind == OpenLoopRecord.KIND_MAIL_WATCH) {
            if (watch == null || watch.status != MailWatchRecord.STATUS_ACTIVE || watch.expiresAtMs <= nowMs) {
                evidenceId?.let { markEvidenceStatusLocked(it, PendingLoopEvidence.STATUS_DISCARDED) }
                return@transaction OpenLoopCommitOutcome.Aborted("mail_watch_revoked_or_expired")
            }
            if (expectedWatchVersion != null && watch.version != expectedWatchVersion) {
                return@transaction OpenLoopCommitOutcome.Aborted("mail_watch_version_changed")
            }
        }

        if (!isExternalStateValid()) {
            if (watch != null && watch.pendingCandidates.isNotEmpty()) {
                updateMailWatchLocked(watch.copy(version = watch.version + 1, pendingCandidates = emptyList()))
            }
            evidenceId?.let { markEvidenceStatusLocked(it, PendingLoopEvidence.STATUS_DISCARDED) }
            return@transaction OpenLoopCommitOutcome.Aborted("config_or_auth_revoked")
        }

        val savedId = evidenceId ?: ("ev_" + OrchestrationHash.sha256Hex("${loop.id}|$factKey|$factVersion").take(16))
        val prior = evidenceId?.let { listPendingEvidence(loop.id, nowMs).find { it.id == evidenceId } }
        if (evidenceId != null && (prior == null || prior.payload != payload)) {
            return@transaction OpenLoopCommitOutcome.Aborted("stale_evidence")
        }
        val evidence = prior ?: PendingLoopEvidence(
            savedId, loop.id, loop.conversationId, factKey, factVersion, loop.sourceKind,
            PendingLoopEvidence.STATUS_PENDING, minOf(evidenceExpiresAtMs, loop.expiresAtMs), nowMs, payload,
        )
        // Re-check source head in dialogue_events inside the exact commit transaction.
        val latestUser = dialogue.latestOwnerUserEventLocked(loop.conversationId)
        val latestSeq = latestUser?.seq ?: 0L
        if (latestSeq > expectedSourceHeadSeq) {
            val stopped = watch == null && dialogue.hasInterveningOwnerInputLocked(
                loop.conversationId, expectedSourceHeadSeq, includePrivate = false,
            ) { event ->
                if (!isUserResolutionOrStopText(event.text)) return@hasInterveningOwnerInputLocked false
                val input = dialogue.findById(event.id)
                val seq = dialogue.findEvent(event.id)?.seq ?: return@hasInterveningOwnerInputLocked false
                !alreadyStoppedLocked(loop.conversationId, seq) && publicTarget(
                    input?.deviceId ?: loop.ownerId, loop.conversationId,
                    event.ledgerId ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID, event.replyTo?.eventId, event.text, true, nowMs,
                )?.id == loop.id
            }
            if (stopped) {
                stopLocked(loop, latestSeq, nowMs)
                return@transaction OpenLoopCommitOutcome.Aborted("user_resolved_before_publish")
            }
        }
        val story = loop.details.story
        val local = story?.origin == "local"
        val anchor = if (local) null else dialogue.resolveAuthorizedReplyTo(
            DialogueReplyRefInput(loop.conversationId, loop.originLedgerId, loop.anchorEventId),
            expectedConversationId = loop.conversationId,
            viewerDeviceId = loop.ownerId,
        )
        if (!local && (anchor?.role != "user" || !payload.isPrivate && dialogue.findEvent(loop.anchorEventId)?.privateAudienceOnly == true)) {
            evidenceId?.let { markEvidenceStatusLocked(it, PendingLoopEvidence.STATUS_DISCARDED) }
            return@transaction OpenLoopCommitOutcome.Aborted("anchor_unavailable")
        }
        if (payload.isPrivate != (watch != null) || payload.deliveryMode !in setOf("push", "hold_for_chat", "silent_note") ||
            (payload.isPrivate && payload.deliveryMode != "push")) return@transaction OpenLoopCommitOutcome.Aborted("invalid_delivery_scope")
        if (latestSeq > expectedSourceHeadSeq && payload.deliveryMode == "push") {
            // A busy turn can defer delivery, never extend its original expiry.
            if (prior == null) saveEvidenceLocked(evidence)
            updateLoopLocked(
                loop.copy(
                    version = loop.version + 1L,
                    sourceHeadSeq = latestSeq,
                    updatedAtMs = nowMs,
                )
            )
            if (watch != null && watch.pendingCandidates.isNotEmpty()) {
                updateMailWatchLocked(watch.copy(version = watch.version + 1L, pendingCandidates = emptyList()))
            }
            return@transaction OpenLoopCommitOutcome.DeferredForUnrelatedTurn(savedId, latestSeq)
        }

        if (evidenceId != null && latestUser != null && dialogue.findById(latestUser.id) != null &&
            dialogue.disposition(latestUser.id) == "received"
        ) {
            return@transaction OpenLoopCommitOutcome.DeferredForUnrelatedTurn(evidenceId, latestSeq)
        }

        val eventId = "proactive:${payload.signalId}"
        if (dialogue.hasEvent(eventId)) {
            evidenceId?.let { markEvidenceStatusLocked(it, PendingLoopEvidence.STATUS_DELIVERED) }
            return@transaction OpenLoopCommitOutcome.AlreadyPublished(eventId)
        }

        val held = payload.deliveryMode == "hold_for_chat"
        val gateVerdict = if (held) null else consumeGateOnce()
            ?: return@transaction OpenLoopCommitOutcome.Aborted("restraint_gate_suppressed")
        val nextFingerprints = (loop.details.seenFingerprints.filterNot { it == payload.factFingerprint } + payload.factFingerprint)
            .takeLast(MAX_FACT_FINGERPRINTS)
        val nextCheck = if (loop.attempts < loop.maxAttempts) loop.followUpAt(nowMs, payload.nextMilestoneAtMs) else null
        if (held || (!payload.isPrivate && gateVerdict?.silentNoteOnly == true)) {
            // A newer decision replaces the unsent version of this story, even during quiet hours.
            discardEvidenceForLoopLocked(loop.id)
            if (held) {
                saveEvidenceLocked(evidence.copy(expiresAtMs = nowMs + payload.lifetimeMs()))
            }
            updateLoopLocked(loop.copy(
                version = loop.version + 1, nextCheckAtMs = nextCheck, updatedAtMs = nowMs,
                details = loop.details.copy(
                    seenFingerprints = nextFingerprints,
                    story = story?.withProgress(payload.state, payload.nextMilestoneAtMs),
                ),
            ))
            return@transaction OpenLoopCommitOutcome.Saved(if (held) "hold_for_chat" else "silent_note")
        }
        checkNotNull(gateVerdict)
        val topicKey = loop.details.topicKey.ifBlank {
            if (payload.isPrivate) "mail:watch:${loop.authRef ?: loop.id}" else "openloop:${loop.id}"
        }
        val safeTitle = CredentialRedactor.redact(payload.title).trim().ifBlank { "补充进展" }.take(100)
        val safeBody = CredentialRedactor.redact(payload.deliveryText).trim().take(4_000)
        val resolvedSourceLabel = if (payload.isPrivate || story != null) {
            payload.sourceLabel
        } else {
            when (loop.details.intent) {
                INTENT_RECALL_GAP -> "帮你补上"
                INTENT_NEWS_FOLLOWUP -> "新闻后续"
                else -> payload.sourceLabel
            }
        }.take(24)
        val event = DialogueEvent(
            id = eventId,
            kind = DialogueEventKinds.PROACTIVE_MESSAGE,
            role = "assistant",
            text = safeBody,
            createdAtMs = nowMs,
            sourceRefs = payload.sourceUrl?.takeUnless { payload.isPrivate }?.let(::listOf),
            omitOriginSuffix = !payload.isPrivate,
            sourceKind = if (payload.isPrivate) null else "open_loop_storyline",
            localDeviceId = story?.localDeviceId,
            localConversationId = story?.localConversationId,
            localAnchorMessageId = story?.localAnchorMessageId,
            voiceMessage = payload.voiceMessage?.forProactiveDelivery(
                safeBody, !payload.isPrivate && !gateVerdict.silentDelivery &&
                    dialogue.proactiveVoiceHistory(nowMs, loop.conversationId).count < voiceLimit,
            ),
            topicId = eventId,
            workItemId = null,
            conversationId = loop.conversationId,
            ledgerId = loop.originLedgerId,
            proactive = ProactiveEventMeta(
                signalId = payload.signalId,
                topicKey = topicKey.take(160),
                category = if (payload.isPrivate) "MAIL_WATCH" else "OPEN_LOOP",
                title = safeTitle,
                urgency = if (gateVerdict.silentNoteOnly) "digest" else "normal",
                silent = payload.isPrivate || gateVerdict.silentDelivery || gateVerdict.silentNoteOnly,
                sourceLabel = resolvedSourceLabel,
                actions = listOf("act", "mute"),
                expiresAtMs = if (payload.isPrivate) null else nowMs + PUBLIC_OPEN_LOOP_EXPIRY_MS,
            ),
            replyTo = anchor,
            audienceOwnerId = if (payload.isPrivate) loop.ownerId else null,
            privateAudienceOnly = payload.isPrivate,
            mailConsentReceipt = if (payload.isPrivate && payload.mailModelDestination != null) {
                loop.authRef?.let(::getMailWatchLocked)?.let { source ->
                    app.amber.cloud.gateway.DeviceToolMailbox.mailReceipt(source.pairedDeviceId, source.accountBinding, payload.mailModelDestination, "mailWatch")
                }
            } else null,
        )
        val inserted = dialogue.appendEventInActiveTransactionLocked(event)
        if (!inserted) {
            return@transaction OpenLoopCommitOutcome.AlreadyPublished(eventId)
        }

        val nextDelivered = (loop.details.deliveredFactKeys + factKey).distinct().takeLast(MAX_FACT_FINGERPRINTS)
        val nextAttempts = if (loop.kind == OpenLoopRecord.KIND_MAIL_WATCH) loop.attempts + 1 else loop.attempts
        val nextLoopStatus = when {
            resolveLoopOnPublish || loop.kind == OpenLoopRecord.KIND_MAIL_WATCH -> OpenLoopRecord.STATUS_RESOLVED
            nextAttempts >= loop.maxAttempts && story == null -> OpenLoopRecord.STATUS_EXPIRED
            else -> OpenLoopRecord.STATUS_ACTIVE
        }
        val updatedLoop = loop.copy(
            status = nextLoopStatus,
            attempts = nextAttempts,
            version = loop.version + 1L,
            sourceHeadSeq = maxOf(loop.sourceHeadSeq, latestSeq),
            nextCheckAtMs = nextCheck.takeIf { nextLoopStatus == OpenLoopRecord.STATUS_ACTIVE },
            lastCheckedAtMs = nowMs,
            updatedAtMs = nowMs,
            details = loop.details.copy(
                seenFingerprints = nextFingerprints,
                deliveredFactKeys = nextDelivered,
                story = story?.withProgress(payload.state, payload.nextMilestoneAtMs, payload.summary),
            ),
        )
        updateLoopLocked(updatedLoop)

        discardEvidenceForLoopLocked(loop.id)
        saveEvidenceLocked(evidence.copy(
            status = PendingLoopEvidence.STATUS_DELIVERED,
            expiresAtMs = if (payload.isPrivate) evidence.expiresAtMs else nowMs + FACT_RETENTION_MS,
            createdAtMs = nowMs,
            payload = payload.copy(voiceMessage = event.voiceMessage, adoptedByEventId = eventId),
        ))

        if (watch != null && watch.status == MailWatchRecord.STATUS_ACTIVE) {
            updateMailWatchLocked(
                watch.copy(
                    status = MailWatchRecord.STATUS_COMPLETED,
                    version = watch.version + 1L,
                    pendingNextPageToken = null,
                    lastCheckStatus = "matched_delivered",
                    updatedAtMs = nowMs,
                )
            )
        }

        val persistedEvent = dialogue.findEvent(eventId) ?: event
        OpenLoopCommitOutcome.Published(persistedEvent, updatedLoop)
    }

    fun expireStale(nowMs: Long = System.currentTimeMillis()): Int = transaction {
        expireStaleLocked(nowMs)
    }

    private fun expireStaleLocked(nowMs: Long): Int {
        var expiredCount = 0
        val loops = listLoopsByStatusLocked(ACTIVE_OR_OBSERVING_STATUSES)
        for (loop in loops) {
            if (loop.expiresAtMs <= nowMs) {
                expireLoopLocked(loop, nowMs)
                expiredCount += 1
            }
        }
        val watches = db.prepare("SELECT * FROM mail_watches WHERE status IN ('active','paused') AND expires_at_ms <= ?").use { stmt ->
            stmt.bindLong(1, nowMs)
            buildList { while (stmt.step()) add(readMailWatchRow(stmt)) }
        }
        for (watch in watches) {
            updateMailWatchLocked(
                watch.copy(
                    status = MailWatchRecord.STATUS_EXPIRED,
                    version = watch.version + 1L,
                    pendingNextPageToken = null,
                    lastCheckStatus = "expired",
                    updatedAtMs = nowMs,
                    filter = watch.filter.copy(summary = ""),
                )
            )
        }
        db.prepare("DELETE FROM open_loop_evidence WHERE expires_at_ms<=?").use { stmt ->
            stmt.bindLong(1, nowMs)
            stmt.step()
        }
        return expiredCount
    }

    private fun expireLoopLocked(loop: OpenLoopRecord, nowMs: Long) {
        updateLoopLocked(
            loop.copy(
                status = OpenLoopRecord.STATUS_EXPIRED,
                version = loop.version + 1L,
                anchorPreview = "",
                nextCheckAtMs = null,
                updatedAtMs = nowMs,
                details = loop.details.copy(questionSummary = "", answerSummary = "", searchQuery = null, targetUrl = null),
            )
        )
        discardEvidenceForLoopLocked(loop.id, preserveHeld = true)
    }

    private fun discardEvidenceForLoopLocked(loopId: String, preserveHeld: Boolean = false) {
        val filter = if (preserveHeld) " AND COALESCE(json_extract(payload_json,'$.deliveryMode'),'push')!='hold_for_chat'" else ""
        db.prepare("DELETE FROM open_loop_evidence WHERE loop_id=? AND status='pending'$filter").use { stmt ->
            stmt.bindText(1, loopId)
            stmt.step()
        }
    }

    private fun markEvidenceStatusLocked(evidenceId: String, status: String) {
        val sql = if (status == PendingLoopEvidence.STATUS_DISCARDED) {
            "DELETE FROM open_loop_evidence WHERE id=?"
        } else {
            "UPDATE open_loop_evidence SET status=? WHERE id=?"
        }
        db.prepare(sql).use { stmt ->
            var index = 1
            if (status != PendingLoopEvidence.STATUS_DISCARDED) stmt.bindText(index++, status)
            stmt.bindText(index, evidenceId)
            stmt.step()
        }
    }

    private fun countActiveOrObservingLocked(): Int =
        db.prepare("SELECT COUNT(*) FROM open_loops WHERE status IN ('active','observing')").use { stmt ->
            if (stmt.step()) stmt.getLong(0).toInt() else 0
        }

    private fun getLoopLocked(id: String): OpenLoopRecord? =
        db.prepare("SELECT * FROM open_loops WHERE id=?").use { stmt ->
            stmt.bindText(1, id)
            if (stmt.step()) readLoopRow(stmt) else null
        }

    private fun listLoopsByStatusLocked(statuses: Set<String>?): List<OpenLoopRecord> {
        val sql = if (statuses.isNullOrEmpty()) {
            "SELECT * FROM open_loops ORDER BY updated_at_ms DESC"
        } else {
            val placeholders = statuses.joinToString(",") { "'$it'" }
            "SELECT * FROM open_loops WHERE status IN ($placeholders) ORDER BY updated_at_ms DESC"
        }
        return db.prepare(sql).use { stmt ->
            buildList { while (stmt.step()) add(readLoopRow(stmt)) }
        }
    }

    private fun insertLoopLocked(record: OpenLoopRecord) {
        db.prepare(
            """
            INSERT INTO open_loops(
                id, owner_id, conversation_id, origin_ledger_id, anchor_event_id, anchor_role, anchor_preview,
                kind, status, version, completeness, stakes, source_kind, auth_ref, source_head_seq,
                next_check_at_ms, expires_at_ms, attempts, max_attempts, reactivated_count,
                last_relevant_chat_at_ms, last_checked_at_ms, created_at_ms, updated_at_ms, record_json
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """.trimIndent()
        ).use { stmt ->
            bindLoop(stmt, record)
            stmt.step()
        }
    }

    private fun updateLoopLocked(record: OpenLoopRecord) {
        db.prepare(
            """
            UPDATE open_loops SET
                owner_id=?, conversation_id=?, origin_ledger_id=?, anchor_event_id=?, anchor_role=?, anchor_preview=?,
                kind=?, status=?, version=?, completeness=?, stakes=?, source_kind=?, auth_ref=?, source_head_seq=?,
                next_check_at_ms=?, expires_at_ms=?, attempts=?, max_attempts=?, reactivated_count=?,
                last_relevant_chat_at_ms=?, last_checked_at_ms=?, created_at_ms=?, updated_at_ms=?, record_json=?
            WHERE id=?
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, record.ownerId)
            stmt.bindText(2, record.conversationId)
            stmt.bindText(3, record.originLedgerId)
            stmt.bindText(4, record.anchorEventId)
            stmt.bindText(5, record.anchorRole)
            stmt.bindText(6, record.anchorPreview)
            stmt.bindText(7, record.kind)
            stmt.bindText(8, record.status)
            stmt.bindLong(9, record.version)
            stmt.bindLong(10, record.completeness.toLong())
            stmt.bindLong(11, record.stakes.toLong())
            stmt.bindText(12, record.sourceKind)
            if (record.authRef != null) stmt.bindText(13, record.authRef) else stmt.bindNull(13)
            stmt.bindLong(14, record.sourceHeadSeq)
            if (record.nextCheckAtMs != null) stmt.bindLong(15, record.nextCheckAtMs) else stmt.bindNull(15)
            stmt.bindLong(16, record.expiresAtMs)
            stmt.bindLong(17, record.attempts.toLong())
            stmt.bindLong(18, record.maxAttempts.toLong())
            stmt.bindLong(19, record.reactivatedCount.toLong())
            stmt.bindLong(20, record.lastRelevantChatAtMs)
            if (record.lastCheckedAtMs != null) stmt.bindLong(21, record.lastCheckedAtMs) else stmt.bindNull(21)
            stmt.bindLong(22, record.createdAtMs)
            stmt.bindLong(23, record.updatedAtMs)
            stmt.bindText(24, json.encodeToString(record.details))
            stmt.bindText(25, record.id)
            stmt.step()
        }
    }

    private fun bindLoop(stmt: androidx.sqlite.SQLiteStatement, record: OpenLoopRecord) {
        stmt.bindText(1, record.id)
        stmt.bindText(2, record.ownerId)
        stmt.bindText(3, record.conversationId)
        stmt.bindText(4, record.originLedgerId)
        stmt.bindText(5, record.anchorEventId)
        stmt.bindText(6, record.anchorRole)
        stmt.bindText(7, record.anchorPreview)
        stmt.bindText(8, record.kind)
        stmt.bindText(9, record.status)
        stmt.bindLong(10, record.version)
        stmt.bindLong(11, record.completeness.toLong())
        stmt.bindLong(12, record.stakes.toLong())
        stmt.bindText(13, record.sourceKind)
        if (record.authRef != null) stmt.bindText(14, record.authRef) else stmt.bindNull(14)
        stmt.bindLong(15, record.sourceHeadSeq)
        if (record.nextCheckAtMs != null) stmt.bindLong(16, record.nextCheckAtMs) else stmt.bindNull(16)
        stmt.bindLong(17, record.expiresAtMs)
        stmt.bindLong(18, record.attempts.toLong())
        stmt.bindLong(19, record.maxAttempts.toLong())
        stmt.bindLong(20, record.reactivatedCount.toLong())
        stmt.bindLong(21, record.lastRelevantChatAtMs)
        if (record.lastCheckedAtMs != null) stmt.bindLong(22, record.lastCheckedAtMs) else stmt.bindNull(22)
        stmt.bindLong(23, record.createdAtMs)
        stmt.bindLong(24, record.updatedAtMs)
        stmt.bindText(25, json.encodeToString(record.details))
    }

    private fun readLoopRow(stmt: androidx.sqlite.SQLiteStatement): OpenLoopRecord = OpenLoopRecord(
        id = stmt.getText(0),
        ownerId = stmt.getText(1),
        conversationId = stmt.getText(2),
        originLedgerId = stmt.getText(3),
        anchorEventId = stmt.getText(4),
        anchorRole = stmt.getText(5),
        anchorPreview = stmt.getText(6),
        kind = stmt.getText(7),
        status = stmt.getText(8),
        version = stmt.getLong(9),
        completeness = stmt.getLong(10).toInt(),
        stakes = stmt.getLong(11).toInt(),
        sourceKind = stmt.getText(12),
        authRef = if (stmt.isNull(13)) null else stmt.getText(13),
        sourceHeadSeq = stmt.getLong(14),
        nextCheckAtMs = if (stmt.isNull(15)) null else stmt.getLong(15),
        expiresAtMs = stmt.getLong(16),
        attempts = stmt.getLong(17).toInt(),
        maxAttempts = stmt.getLong(18).toInt(),
        reactivatedCount = stmt.getLong(19).toInt(),
        lastRelevantChatAtMs = stmt.getLong(20),
        lastCheckedAtMs = if (stmt.isNull(21)) null else stmt.getLong(21),
        createdAtMs = stmt.getLong(22),
        updatedAtMs = stmt.getLong(23),
        details = runCatching { json.decodeFromString<OpenLoopDetails>(stmt.getText(24)) }.getOrDefault(OpenLoopDetails()),
    )

    @Serializable
    private data class MailWatchBlob(
        val filter: MailWatchFilter = MailWatchFilter(),
        val loopId: String? = null,
        val pendingCandidates: List<MailDeltaCandidateItem> = emptyList(),
        val pendingConfigVersion: Long? = null,
    )

    private fun getMailWatchLocked(id: String): MailWatchRecord? =
        db.prepare("SELECT * FROM mail_watches WHERE id=?").use { stmt ->
            stmt.bindText(1, id)
            if (stmt.step()) readMailWatchRow(stmt) else null
        }

    private fun insertMailWatchLocked(record: MailWatchRecord) {
        db.prepare(
            """
            INSERT INTO mail_watches(
                id, owner_id, conversation_id, origin_ledger_id, anchor_event_id, paired_device_id, account_binding,
                status, version, stable_history_id, pending_start_history_id, pending_next_page_token, pending_high_water_history_id,
                last_full_check_at_ms, last_check_status, gap_detected, gap_from_ms, gap_to_ms,
                expires_at_ms, created_at_ms, updated_at_ms, record_json
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, record.id)
            stmt.bindText(2, record.ownerId)
            stmt.bindText(3, record.conversationId)
            stmt.bindText(4, record.originLedgerId)
            stmt.bindText(5, record.anchorEventId)
            stmt.bindText(6, record.pairedDeviceId)
            stmt.bindText(7, record.accountBinding)
            stmt.bindText(8, record.status)
            stmt.bindLong(9, record.version)
            if (record.stableHistoryId != null) stmt.bindText(10, record.stableHistoryId) else stmt.bindNull(10)
            if (record.pendingStartHistoryId != null) stmt.bindText(11, record.pendingStartHistoryId) else stmt.bindNull(11)
            if (record.pendingNextPageToken != null) stmt.bindText(12, record.pendingNextPageToken) else stmt.bindNull(12)
            if (record.pendingHighWaterHistoryId != null) stmt.bindText(13, record.pendingHighWaterHistoryId) else stmt.bindNull(13)
            if (record.lastFullCheckAtMs != null) stmt.bindLong(14, record.lastFullCheckAtMs) else stmt.bindNull(14)
            stmt.bindText(15, record.lastCheckStatus)
            stmt.bindLong(16, if (record.gapDetected) 1L else 0L)
            if (record.gapFromMs != null) stmt.bindLong(17, record.gapFromMs) else stmt.bindNull(17)
            if (record.gapToMs != null) stmt.bindLong(18, record.gapToMs) else stmt.bindNull(18)
            stmt.bindLong(19, record.expiresAtMs)
            stmt.bindLong(20, record.createdAtMs)
            stmt.bindLong(21, record.updatedAtMs)
            stmt.bindText(22, json.encodeToString(MailWatchBlob(record.filter, record.loopId, record.pendingCandidates, record.pendingConfigVersion)))
            stmt.step()
        }
    }

    private fun updateMailWatchLocked(record: MailWatchRecord) {
        db.prepare(
            """
            UPDATE mail_watches SET
                status=?, version=?, stable_history_id=?, pending_start_history_id=?, pending_next_page_token=?,
                pending_high_water_history_id=?, last_full_check_at_ms=?, last_check_status=?, gap_detected=?,
                gap_from_ms=?, gap_to_ms=?, expires_at_ms=?, updated_at_ms=?, record_json=?
            WHERE id=?
            """.trimIndent()
        ).use { stmt ->
            stmt.bindText(1, record.status)
            stmt.bindLong(2, record.version)
            if (record.stableHistoryId != null) stmt.bindText(3, record.stableHistoryId) else stmt.bindNull(3)
            if (record.pendingStartHistoryId != null) stmt.bindText(4, record.pendingStartHistoryId) else stmt.bindNull(4)
            if (record.pendingNextPageToken != null) stmt.bindText(5, record.pendingNextPageToken) else stmt.bindNull(5)
            if (record.pendingHighWaterHistoryId != null) stmt.bindText(6, record.pendingHighWaterHistoryId) else stmt.bindNull(6)
            if (record.lastFullCheckAtMs != null) stmt.bindLong(7, record.lastFullCheckAtMs) else stmt.bindNull(7)
            stmt.bindText(8, record.lastCheckStatus)
            stmt.bindLong(9, if (record.gapDetected) 1L else 0L)
            if (record.gapFromMs != null) stmt.bindLong(10, record.gapFromMs) else stmt.bindNull(10)
            if (record.gapToMs != null) stmt.bindLong(11, record.gapToMs) else stmt.bindNull(11)
            stmt.bindLong(12, record.expiresAtMs)
            stmt.bindLong(13, record.updatedAtMs)
            val candidates = if (record.status == MailWatchRecord.STATUS_ACTIVE) record.pendingCandidates else emptyList()
            stmt.bindText(14, json.encodeToString(MailWatchBlob(record.filter, record.loopId, candidates, record.pendingConfigVersion.takeIf { candidates.isNotEmpty() })))
            stmt.bindText(15, record.id)
            stmt.step()
        }
    }

    private fun readMailWatchRow(stmt: androidx.sqlite.SQLiteStatement): MailWatchRecord {
        val blob = runCatching { json.decodeFromString<MailWatchBlob>(stmt.getText(21)) }.getOrDefault(MailWatchBlob())
        return MailWatchRecord(
            id = stmt.getText(0),
            ownerId = stmt.getText(1),
            conversationId = stmt.getText(2),
            originLedgerId = stmt.getText(3),
            anchorEventId = stmt.getText(4),
            pairedDeviceId = stmt.getText(5),
            accountBinding = stmt.getText(6),
            status = stmt.getText(7),
            version = stmt.getLong(8),
            stableHistoryId = if (stmt.isNull(9)) null else stmt.getText(9),
            pendingStartHistoryId = if (stmt.isNull(10)) null else stmt.getText(10),
            pendingNextPageToken = if (stmt.isNull(11)) null else stmt.getText(11),
            pendingHighWaterHistoryId = if (stmt.isNull(12)) null else stmt.getText(12),
            lastFullCheckAtMs = if (stmt.isNull(13)) null else stmt.getLong(13),
            lastCheckStatus = stmt.getText(14),
            gapDetected = stmt.getLong(15) != 0L,
            gapFromMs = if (stmt.isNull(16)) null else stmt.getLong(16),
            gapToMs = if (stmt.isNull(17)) null else stmt.getLong(17),
            expiresAtMs = stmt.getLong(18),
            createdAtMs = stmt.getLong(19),
            updatedAtMs = stmt.getLong(20),
            filter = blob.filter,
            loopId = blob.loopId,
            pendingCandidates = blob.pendingCandidates,
            pendingConfigVersion = blob.pendingConfigVersion,
        )
    }

    private fun readEvidenceRow(stmt: androidx.sqlite.SQLiteStatement): PendingLoopEvidence = PendingLoopEvidence(
        id = stmt.getText(0),
        loopId = stmt.getText(1),
        conversationId = stmt.getText(2),
        factKey = stmt.getText(3),
        factVersion = stmt.getText(4),
        sourceKind = stmt.getText(5),
        status = stmt.getText(6),
        expiresAtMs = stmt.getLong(7),
        createdAtMs = stmt.getLong(8),
        payload = json.decodeFromString(stmt.getText(9)),
    )

    companion object {
        const val FACT_RETENTION_MS = 14L * 86_400_000
        const val MAX_ACTIVE_OR_OBSERVING_LOOPS = 20
        const val MAX_FACT_FINGERPRINTS = 32
        const val MAX_SUMMARY_CHARS = 120
        const val DEFAULT_MAIL_WATCH_HOURS = 72
        const val MAX_MAIL_WATCH_HOURS = 168 // 7 days

        const val PARTIAL_REPLY_DELAY_MS = 2L * 3_600_000L
        const val LOW_COMPLETENESS_RETRY_GAP_MS = 6L * 3_600_000L
        const val NEWS_FIRST_CHECK_DELAY_MS = 12L * 3_600_000L
        const val OBSERVING_LIFETIME_MS = 72L * 3_600_000L
        const val PUBLIC_OPEN_LOOP_EXPIRY_MS = 72L * 3_600_000L
        const val MAX_LATENT_LIFETIME_MS = 7L * 24L * 3_600_000L

        const val INTENT_RECALL_GAP = "recall_gap"
        const val INTENT_NEWS_FOLLOWUP = "news_followup"

        val ACTIVE_OR_OBSERVING_STATUSES = setOf(
            OpenLoopRecord.STATUS_ACTIVE,
            OpenLoopRecord.STATUS_OBSERVING,
        )

        private val SIGNAL = Regex("""(?<![a-zA-Z0-9_])hb_[a-zA-Z0-9_-]+""")
        private val GENERIC_STOP = Regex("""[\s，。！,.!?、我已經经这个那件事了就行吧啦好你再也都]*""")
        private val RESOLUTION_OR_STOP_REGEX = Regex(
            pattern = """(解决了|已解决|我看到了|已经看到|不用再查|别再跟了|不用再跟|别再盯|别盯了|停止跟进|停止关注|取消关注|不用盯了|别再查|别查了|不用跟进|不再跟进|取消跟进|算了不用|已经搞定|搞定了|没事了|不用管了|\b(?:solved|resolved|never\s*mind|stop\s+checking|no\s+need\s+to\s+check|cancel\s+(?:the\s+)?(?:watch|follow[- ]?up)|i\s+saw\s+it)\b)""",
            option = RegexOption.IGNORE_CASE,
        )

        fun isUserResolutionOrStopText(text: String): Boolean {
            val trimmed = text.trim()
            if (trimmed.isEmpty()) return false
            return RESOLUTION_OR_STOP_REGEX.containsMatchIn(trimmed)
        }
    }
}

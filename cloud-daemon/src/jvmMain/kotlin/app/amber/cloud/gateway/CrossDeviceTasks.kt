package app.amber.cloud.gateway

import app.amber.cloud.orchestration.OutwardTextSanitizer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*

@Serializable
internal data class TaskStep(val stepId: String, val title: String, val status: String)

@Serializable
internal data class TaskProgress(
    val phase: String,
    val statusLine: String? = null,
    val workItemId: String? = null,
    val approvalId: String? = null,
    val startedAtMs: Long? = null,
    val updatedAtMs: Long? = null,
    val finishedAtMs: Long? = null,
    val revision: Long? = null,
    val steps: List<TaskStep>? = null,
) {
    fun valid(): Boolean {
        if (phase !in PHASES || revision != null && revision !in 0..9_007_199_254_740_991L) return false
        if (listOfNotNull(workItemId, approvalId).any { !validId(it) }) return false
        if (steps == null) return true
        return steps.size <= 64 && steps.distinctBy { it.stepId }.size == steps.size &&
            steps.all { validId(it.stepId) && it.status in CrossDeviceOrchestrationCard.VALID_STEP_STATUSES }
    }

    private fun validId(id: String) = id.isNotBlank() && id.length <= 256 && id.none(Char::isISOControl)
}

private val PHASES = setOf("queued", "running", "waiting_approval", "completed", "failed", "cancelled")
private val technicalText = Regex(
    """(?i)[{}\[\]`$|;\r\n]|[a-z0-9]+_[a-z0-9_]+|https?://|(?:^|\s)(?:sudo|curl|bash|zsh|sh|rm|ls|git|python3?|node|cat|grep|find|ssh|npm|cd)\s|(?:^|\s)(?:--?\w|[/~])|(?:query|token|password|key)\s*[:=]""",
)

internal fun taskLabel(text: String?, fallback: String): String {
    val label = text?.trim()?.takeIf { it.isNotEmpty() && it.length <= 120 } ?: return fallback
    // Reject the entire line, including any arguments following a tool name.
    return if (technicalText.containsMatchIn(label) || OutwardTextSanitizer.sanitize(label) != label) fallback else label
}

private fun phaseLabel(phase: String) = when (phase) {
    "queued" -> "等待设备接手"
    "running" -> "正在处理"
    "waiting_approval" -> "正在等你确认"
    "completed" -> "已完成"
    "cancelled" -> "已取消"
    else -> "处理失败"
}

@Serializable
internal data class TaskSnapshot(
    val taskId: String,
    val callId: String? = null,
    val roundtripId: String? = null,
    val conversationId: String?,
    val originDeviceId: String,
    val targetDeviceId: String,
    val targetDeviceName: String,
    val workItemId: String? = null,
    val status: String = "pending",
    val phase: String = "queued",
    val statusLine: String = phaseLabel(phase),
    val startedAtMs: Long,
    val updatedAtMs: Long = startedAtMs,
    val finishedAtMs: Long? = null,
    val serverTimeMs: Long = startedAtMs,
    val durationMs: Long? = null,
    val revision: Long = 0,
    val approvalId: String? = null,
    val steps: List<TaskStep> = emptyList(),
) {
    fun advance(update: TaskProgress, now: Long): TaskSnapshot {
        val terminal = update.phase in setOf("completed", "failed", "cancelled")
        val time = maxOf(now, updatedAtMs)
        val start = update.startedAtMs?.takeIf { revision == 0L && it in 1..time } ?: startedAtMs
        val end = if (terminal) (update.finishedAtMs ?: time).coerceIn(start, time) else null
        val incoming = update.steps?.map { it.copy(title = taskLabel(it.title, "处理任务")) } ?: steps
        val current = incoming.indexOfFirst { it.status == "waiting_approval" }.takeIf { it >= 0 }
            ?: incoming.indexOfFirst { it.status == "running" }
        val nextSteps = incoming.mapIndexed { index, step ->
            when {
                terminal && step.status in setOf("running", "waiting_approval") ->
                    step.copy(status = when (update.phase) { "completed" -> "done"; "failed" -> "failed"; else -> "skipped" })
                index == current && update.phase == "waiting_approval" -> step.copy(status = "waiting_approval")
                index == current && update.phase == "running" -> step.copy(status = "running")
                else -> step
            }
        }
        return copy(
            workItemId = update.workItemId ?: workItemId,
            phase = update.phase,
            statusLine = taskLabel(update.statusLine, if (phase == update.phase) statusLine else phaseLabel(update.phase)),
            status = if (!terminal) "pending" else if (update.phase == "completed") "completed" else "failed",
            startedAtMs = start, updatedAtMs = (update.updatedAtMs ?: now).coerceIn(maxOf(start, updatedAtMs), time),
            serverTimeMs = now, finishedAtMs = end, durationMs = end?.minus(start),
            revision = maxOf(revision + 1, update.revision ?: 0),
            approvalId = if (update.phase == "waiting_approval") update.approvalId ?: approvalId else null,
            steps = nextSteps,
        )
    }
}

// Keep routing and timeout state out of the public snapshot. Never persist invocation arguments or device tokens.
@Serializable
internal data class StoredTask(
    val snapshot: TaskSnapshot,
    val deadlineMs: Long,
    val createdMs: Long = snapshot.startedAtMs,
    val tool: String? = null,
    val acceptedWorkId: String? = null,
    val workerId: String? = null,
    val workerStepId: String? = null,
    val reportRevision: Long? = null,
    val fixedDeadline: Boolean = false,
    val report: ReportStart? = null,
    val handoffId: String? = null,
    val resultEventId: String? = null,
) {
    fun renew(now: Long) = if (fixedDeadline) deadlineMs else minOf(createdMs + MAX_TASK_MS, maxOf(deadlineMs, now + IDLE_MS))
}

internal const val MAX_TASK_MS = 300 * 60_000L
internal const val IDLE_MS = 30 * 60_000L
internal const val TASK_RETENTION_MS = 60 * 60_000L
internal val taskJson = Json { encodeDefaults = true; ignoreUnknownKeys = true }

/** Serializes task transitions with mailbox acceptance, result validation, cancellation and expiry. */
internal class CrossDeviceTasks(private val state: CloudGatewayState) {
    private val mailbox = state.deviceToolMailbox
    private val store = state.macMergeStore
    private val active = store.readTasks(activeOnly = true).associateByTo(mutableMapOf()) { it.snapshot.taskId }
    private val now get() = mailbox.clockMs()

    fun restore() {
        state.handoffStore.restorePackets(store.pendingReturns(now))
        if (active.isEmpty()) return
        val devices = state.loadDevicesStrict().associateBy { it.id }
        for (task in active.values.toList()) {
            val snap = task.snapshot
            val requester = devices[snap.originDeviceId]
            if (requester == null || snap.targetDeviceId !in devices) {
                val receipt = snap.callId?.let { taskJson.encodeToJsonElement(ClientDeviceCallResponse(
                    it, "failed", error = ClientDeviceCallError("call_cancelled", "设备调用已取消"),
                )) }
                finish(task, "cancelled", result = receipt)
            } else if (snap.callId != null) {
                mailbox.restoreCall(task, requester)
            }
        }
        mailbox.expireStaleCalls()
        state.handoffStore.restorePackets(store.pendingRequests(now))
    }

    fun begin(task: StoredTask, request: JsonElement? = null) {
        store.writeTask(task, request = request)
        if (task.report != null && task.snapshot.revision == task.report.revision) DeliveryCounts.add("execute_start")
        active[task.snapshot.taskId] = task
    }

    fun recordingApproved(id: String) {
        val task = active[id] ?: return
        begin(task.copy(snapshot = task.snapshot.advance(TaskProgress("queued"), now)))
    }

    fun receipt(requester: PairedDevice, id: String): ClientDeviceCallResponse? {
        val task = store.readTask(id, now) ?: return null
        val snap = task.snapshot
        // Preserve the short private screen relay lookup window, even when a snapshot is retained longer.
        if ((task.tool == DeviceToolMailbox.SCREEN_SNAPSHOT_TOOL ||
                task.tool == DeviceToolMailbox.LEGACY_SCREEN_SNAPSHOT_TOOL ||
                task.tool == DeviceToolMailbox.SCREEN_RECORD_TOOL) &&
            now - snap.serverTimeMs >= DeviceToolMailbox.TERMINAL_RETENTION_MS) return null
        if (snap.callId != id || snap.originDeviceId != requester.id || snap.status == "pending") return null
        return store.taskResult(id)?.let { taskJson.decodeFromJsonElement<ClientDeviceCallResponse>(it) }
    }

    fun receipts(requester: PairedDevice, since: Long) =
        store.receipts(requester.id, maxOf(since, now - TASK_RETENTION_MS - 1), now)
            .filterNot { store.reports.read(it.callId)?.detailOnly == true }

    fun accepted(id: String, workId: String, deadline: Long) {
        val task = active[id] ?: return
        val snap = task.snapshot
        val next = if (snap.phase == "queued") snap.advance(TaskProgress("running", workItemId = workId), now)
            else snap.copy(workItemId = workId)
        begin(task.copy(snapshot = next, deadlineMs = deadline, acceptedWorkId = workId))
    }

    fun handoff(
        item: HandoffItem, targetName: String, report: ReportStart? = null, eventId: String? = null,
    ): Boolean = synchronized(mailbox.lock) {
        val id = item.roundtripId ?: return true
        val target = item.targetDeviceId ?: return true
        mailbox.expireStaleCalls()
        val existing = active[id] ?: store.readTask(id, now)
        if (item.kind == HandoffStore.KIND_RETURN_RESULT) {
            // The short-lived snapshot may have expired before the executor returned.
            val snap = existing?.snapshot
            if (snap != null && (snap.roundtripId != id || snap.targetDeviceId != item.sourceDeviceId ||
                snap.originDeviceId != target || snap.conversationId != item.targetConversationId)) return false
            if (snap?.status == "pending") {
                finish(existing.copy(resultEventId = eventId), item.phase ?: "completed", result = taskJson.encodeToJsonElement(item))
            } else {
                store.attachLateReturn(item, eventId)?.let(::publishProgress)
            }
        } else if (item.kind == HandoffStore.KIND_CONTINUE && item.sourceConversationId != null) {
            if (report != null && (existing != null || report.origin.conversationId != item.sourceConversationId)) return false
            // Legacy senders can fan out an ID. Only the first delivery owns progress and approvals.
            if (existing != null) return existing.snapshot.let {
                it.roundtripId == id && it.originDeviceId == item.sourceDeviceId && it.conversationId == item.sourceConversationId
            }
            begin(StoredTask(TaskSnapshot(
                taskId = id, roundtripId = id, conversationId = item.sourceConversationId,
                originDeviceId = item.sourceDeviceId, targetDeviceId = target, targetDeviceName = targetName,
                startedAtMs = item.createdAtMs, workItemId = item.workItemId, revision = report?.revision ?: 0,
            ), item.createdAtMs + IDLE_MS, report = report, handoffId = item.id),
                if (report == null) null else taskJson.encodeToJsonElement(item))
        }
        true
    }

    fun reportApproval(device: PairedDevice, request: DeviceApprovalReportRequest): Result<StoredDeviceApproval> =
        synchronized(mailbox.lock) {
            mailbox.expireStaleCalls()
            val id = request.callId ?: request.roundtripId
            val task = id?.let(active::get)
            val snap = task?.snapshot
            if (id != null && (snap == null || snap.finishedAtMs != null || snap.targetDeviceId != device.id ||
                    snap.approvalId == DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX + id ||
                    request.callId != snap.callId || request.roundtripId != snap.roundtripId)) {
                return Result.failure(IllegalArgumentException("task_not_found"))
            }
            val result = store.reportDeviceApproval(device, request, now, snap)
            val approval = result.getOrNull() ?: return result
            if (task != null && approval.status == "pending") {
                val waiting = advance(task, TaskProgress("waiting_approval", approvalId = approval.id,
                    workItemId = approval.workItemId))
                if (task.workerId != null && task.workerStepId != null) {
                    state.orchestrationTracker.markStepWaitingApproval(task.workerId, task.workerStepId)?.let { card ->
                        state.publishOrchestrationCard(card, waiting.conversationId, waiting.originDeviceId)
                    }
                }
            }
            result
        }

    fun progress(device: PairedDevice, id: String, call: Boolean, update: TaskProgress): TaskSnapshot? = synchronized(mailbox.lock) {
        mailbox.expireStaleCalls()
        val task = active[id] ?: store.readTask(id, now) ?: return null
        val snap = task.snapshot
        if (snap.targetDeviceId != device.id || (snap.callId != null) != call ||
            snap.approvalId == DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX + id) return null
        if (snap.finishedAtMs != null || update.revision != null && update.revision <= (task.reportRevision ?: -1L) ||
            update.phase == "queued" && snap.phase != "queued") return snap.copy(serverTimeMs = now)
        val approval = snap.approvalId?.let(store::getDeviceApproval)
        if (approval?.status == "pending" && (update.phase in setOf("running", "queued") ||
                update.phase == "waiting_approval" && update.approvalId != null && update.approvalId != approval.id)) {
            return snap.copy(serverTimeMs = now)
        }
        if (update.approvalId != null) {
            val linked = store.getDeviceApproval(update.approvalId)
            if (linked != null && (linked.ownerDeviceId != device.id || linked.callId != snap.callId ||
                    linked.roundtripId != snap.roundtripId)) return null
        }
        val reported = update.copy(
            workItemId = task.acceptedWorkId ?: update.workItemId,
            steps = update.steps?.takeUnless { it.isEmpty() && task.workerStepId != null },
        )
        advance(task.copy(reportRevision = update.revision ?: (task.reportRevision ?: 0) + 1), reported)
    }

    private fun advance(task: StoredTask, update: TaskProgress): TaskSnapshot {
        val time = now
        val snap = task.snapshot.advance(update, time)
        val deadline = task.renew(time)
        // A progress frame has no result. Keep the old caller pending until the validated /result arrives.
        val next = if (snap.callId != null && snap.finishedAtMs != null) snap.copy(status = "pending") else snap
        val updated = task.copy(snapshot = next, deadlineMs = deadline)
        if (snap.phase == "cancelled" && snap.callId != null) {
            active[snap.callId] = updated
            try {
                mailbox.cancelCall(snap.callId)
            } catch (error: Throwable) {
                active[snap.callId] = task
                throw error
            }
            return requireNotNull(store.readTask(snap.taskId, time)).snapshot
        }
        save(updated)
        snap.callId?.let { mailbox.renewCall(it, deadline) }
        return next
    }

    fun settle(response: ClientDeviceCallResponse, phase: String, expired: Boolean, durationMs: Long?, eventId: String?) {
        val task = active[response.callId] ?: return
        finish(task.copy(resultEventId = eventId), phase, expired, taskJson.encodeToJsonElement(response), durationMs)
    }

    private fun finish(task: StoredTask, phase: String, expired: Boolean = false, result: JsonElement? = null, durationMs: Long? = null) {
        val snap = task.snapshot
        val next = snap.advance(TaskProgress(phase, finishedAtMs = snap.finishedAtMs), now)
        save(task.copy(snapshot = next.copy(durationMs = durationMs ?: next.durationMs)), result, expired,
            notify = snap.roundtripId != null || task.reportRevision != null || snap.approvalId != null || snap.finishedAtMs != null)
    }

    private fun save(task: StoredTask, result: JsonElement? = null, expired: Boolean = false, notify: Boolean = true) {
        val snap = task.snapshot
        val closed = store.writeTask(task, result, expired)
        if (snap.status == "pending") active[snap.taskId] = task else active.remove(snap.taskId)
        for (item in closed) state.publishApprovalStatusSynced(
            item.id, item.status, "cloud-daemon", item.ownerDeviceId, item.conversationId, item.toolCallId,
        )
        if (notify) publishProgress(snap)
    }

    private fun publishProgress(snap: TaskSnapshot) {
        state.eventBus.publish(
            type = CrossDeviceEventBus.EVENT_DEVICE_CALL_PROGRESS,
            payload = taskJson.encodeToJsonElement(snap), targetDeviceId = snap.originDeviceId, conversationId = snap.conversationId,
        )
    }

    fun expire(nowMs: Long) {
        active.values.filter { it.snapshot.roundtripId != null && it.deadlineMs <= nowMs }.forEach { finish(it, "failed", true) }
        store.pruneTasks(nowMs)
    }

    fun unpair(deviceId: String) {
        active.values.filter { it.snapshot.originDeviceId == deviceId || it.snapshot.targetDeviceId == deviceId }
            .forEach { finish(it, "cancelled") }
    }

    fun list(device: PairedDevice): List<TaskSnapshot> = synchronized(mailbox.lock) {
        mailbox.expireStaleCalls()
        val time = now
        store.readTasks(origin = device.id).map { it.snapshot.copy(serverTimeMs = time) }
    }

    fun hasTask(id: String) = store.readTask(id, now) != null

    fun claimAutonomy(key: String, callId: String): Boolean = store.reports.transaction {
        store.reports.write("INSERT OR IGNORE INTO autonomy_claim VALUES(?, ?)", key, callId)
    }

    fun knownReport(id: String) = store.reports.read(id)

    fun replayCall(row: ReportRecord): ClientDeviceCallResponse {
        val stored = store.reports.result(row)?.let { taskJson.decodeFromJsonElement<ClientDeviceCallResponse>(it) }
        if (stored != null && !row.detailOnly) return stored
        val status = stored?.status ?: if (row.resultRef == null) "pending" else "completed"
        return ClientDeviceCallResponse(row.start.taskId, status)
    }

    fun payload(device: PairedDevice, id: String, call: Boolean, reports: Boolean = false): JsonObject? = synchronized(mailbox.lock) {
        mailbox.expireStaleCalls()
        val task = active[id] ?: store.readTask(id, now) ?: return null
        val snap = task.snapshot
        if (snap.originDeviceId != device.id || (snap.callId != null) != call) return null
        val result = if (snap.status == "pending" || task.report?.deliveryMode?.let { it != "raw" } == true) null
            else store.taskResult(id)
        val snapshot = taskJson.encodeToJsonElement(snap.copy(serverTimeMs = now)).jsonObject
        val fields = if (!reports) snapshot else store.reports.decorate(snapshot, id, device.id,
            if (result == null) "progress" else "raw_result")
        if (call) JsonObject(mapOf("result" to JsonNull, "error" to JsonNull) + (result as? JsonObject).orEmpty() + fields)
        else if (result != null) JsonObject(fields + ("result" to result)) else fields
    }
}

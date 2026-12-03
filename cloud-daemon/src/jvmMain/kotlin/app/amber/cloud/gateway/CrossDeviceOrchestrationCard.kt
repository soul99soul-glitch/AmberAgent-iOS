package app.amber.cloud.gateway

import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

@Serializable
data class OrchestrationCardAttachment(
    val relayId: String,
    val mimeType: String,
    val name: String? = null,
)

@Serializable
data class OrchestrationStepState(
    val stepId: String,
    val title: String,
    val targetDeviceId: String,
    val targetDeviceName: String,
    val tool: String,
    val status: String,
    val callId: String? = null,
    val outputSummary: String? = null,
    val relayId: String? = null,
)

@Serializable
data class OrchestrationFinalResult(
    val summary: String,
    val attachments: List<OrchestrationCardAttachment> = emptyList(),
)

@Serializable
data class OrchestrationCardPayload(
    val taskId: String,
    val currentStepIndex: Int,
    val steps: List<OrchestrationStepState>,
    val finalResult: OrchestrationFinalResult? = null,
)

@Serializable
data class CrossDeviceOrchestrationCard(
    val kind: String = KIND_ORCHESTRATION,
    val cardId: String,
    val sourceDeviceId: String,
    val sourceDeviceName: String,
    val title: String,
    val status: String,
    val createdAt: Long,
    val payload: OrchestrationCardPayload,
) {
    companion object {
        const val KIND_ORCHESTRATION = "orchestration"
        val VALID_CARD_STATUSES = setOf("pending", "running", "done", "failed", "expired")
        val VALID_STEP_STATUSES = setOf("pending", "running", "waiting_approval", "done", "failed", "skipped")
    }
}

internal class WorkerDeviceCallAuthContext(
    val workItemId: String,
    val ownerAuthorized: Boolean,
    val conversationId: String?,
    val sourceDeviceId: String?,
    val sourceDeviceName: String?,
    val taskTitle: String,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<WorkerDeviceCallAuthContext>
}

/**
 * Lightweight in-memory step tracker for linear cross-device orchestration inside a Cloud Worker.
 * Zero new SQLite tables and zero DAG/engine state: mirrors active Worker `device_call` steps
 * into `CrossDeviceOrchestrationCard` payloads emitted over SSE (`orchestration.step_updated`).
 */
class WorkItemOrchestrationTracker(
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    private val lock = Any()

    private data class TrackedTask(
        val cardId: String,
        val sourceDeviceId: String,
        val sourceDeviceName: String,
        val title: String,
        val conversationId: String?,
        val createdAtMs: Long,
        val steps: MutableList<OrchestrationStepState> = mutableListOf(),
        val attachments: MutableList<OrchestrationCardAttachment> = mutableListOf(),
    )

    private val tasksByWorkItem = LinkedHashMap<String, TrackedTask>()

    fun beginStep(
        workItemId: String,
        sourceDeviceId: String,
        sourceDeviceName: String,
        taskTitle: String,
        conversationId: String?,
        stepId: String?,
        stepTitle: String?,
        targetDeviceId: String,
        targetDeviceName: String,
        tool: String,
    ): Pair<String, CrossDeviceOrchestrationCard> = synchronized(lock) {
        val now = clockMs()
        val task = tasksByWorkItem.getOrPut(workItemId) {
            pruneOldLocked()
            TrackedTask(
                cardId = "orch_$workItemId",
                sourceDeviceId = sourceDeviceId,
                sourceDeviceName = sourceDeviceName,
                title = CredentialRedactor.redact(taskTitle).trim().ifEmpty { "跨设备编排任务" }.take(160),
                conversationId = conversationId,
                createdAtMs = now,
            )
        }
        val resolvedStepId = stepId?.trim()?.takeIf { it.isNotEmpty() } ?: "s${task.steps.size + 1}"
        val resolvedStepTitle = stepTitle?.trim()?.takeIf { it.isNotEmpty() }
            ?.let { CredentialRedactor.redact(it).take(120) }
            ?: "$targetDeviceName · $tool"
        val existingIdx = task.steps.indexOfFirst { it.stepId == resolvedStepId }
        val step = OrchestrationStepState(
            stepId = resolvedStepId,
            title = resolvedStepTitle,
            targetDeviceId = targetDeviceId,
            targetDeviceName = targetDeviceName,
            tool = tool,
            status = "running",
        )
        val stepIndex = if (existingIdx >= 0) {
            task.steps[existingIdx] = step
            existingIdx
        } else {
            task.steps.add(step)
            task.steps.lastIndex
        }
        resolvedStepId to toCardLocked(task, status = "running", currentStepIndex = stepIndex, finalResult = null)
    }

    fun completeStep(
        workItemId: String,
        stepId: String,
        stepStatus: String,
        callId: String?,
        outputSummary: String?,
        relayId: String?,
        attachments: List<OrchestrationCardAttachment> = emptyList(),
    ): CrossDeviceOrchestrationCard? = synchronized(lock) {
        val task = tasksByWorkItem[workItemId] ?: return@synchronized null
        val idx = task.steps.indexOfFirst { it.stepId == stepId }
        if (idx < 0) return@synchronized null
        val safeStatus = stepStatus.takeIf { it in CrossDeviceOrchestrationCard.VALID_STEP_STATUSES } ?: "failed"
        task.steps[idx] = task.steps[idx].copy(
            status = safeStatus,
            callId = callId ?: task.steps[idx].callId,
            outputSummary = outputSummary?.let { CredentialRedactor.redact(it).trim().take(400) }?.takeIf { it.isNotEmpty() },
            relayId = relayId?.trim()?.takeIf { it.isNotEmpty() },
        )
        for (att in attachments) {
            if (task.attachments.none { it.relayId == att.relayId }) {
                task.attachments.add(att)
            }
        }
        toCardLocked(task, status = "running", currentStepIndex = idx, finalResult = null)
    }

    fun markStepWaitingApproval(
        workItemId: String,
        stepId: String,
    ): CrossDeviceOrchestrationCard? = synchronized(lock) {
        val task = tasksByWorkItem[workItemId] ?: return@synchronized null
        val idx = task.steps.indexOfFirst { it.stepId == stepId }
        if (idx < 0) return@synchronized null
        task.steps[idx] = task.steps[idx].copy(status = "waiting_approval")
        toCardLocked(task, status = "running", currentStepIndex = idx, finalResult = null)
    }

    fun finishWorkItem(
        workItemId: String,
        outcome: String,
        summary: String,
    ): Pair<String?, CrossDeviceOrchestrationCard>? = synchronized(lock) {
        val task = tasksByWorkItem.remove(workItemId) ?: return@synchronized null
        val cardStatus = when (outcome.trim().lowercase()) {
            "completed", "done" -> "done"
            "expired" -> "expired"
            else -> "failed"
        }
        val finalResult = OrchestrationFinalResult(
            summary = CredentialRedactor.redact(summary).trim().take(800),
            attachments = task.attachments.toList(),
        )
        val lastIdx = (task.steps.size - 1).coerceAtLeast(0)
        task.conversationId to toCardLocked(task, status = cardStatus, currentStepIndex = lastIdx, finalResult = finalResult)
    }

    private fun toCardLocked(
        task: TrackedTask,
        status: String,
        currentStepIndex: Int,
        finalResult: OrchestrationFinalResult?,
    ): CrossDeviceOrchestrationCard = CrossDeviceOrchestrationCard(
        kind = CrossDeviceOrchestrationCard.KIND_ORCHESTRATION,
        cardId = task.cardId,
        sourceDeviceId = task.sourceDeviceId,
        sourceDeviceName = task.sourceDeviceName,
        title = task.title,
        status = status,
        createdAt = task.createdAtMs,
        payload = OrchestrationCardPayload(
            taskId = task.cardId,
            currentStepIndex = currentStepIndex,
            steps = task.steps.toList(),
            finalResult = finalResult,
        ),
    )

    private fun pruneOldLocked() {
        while (tasksByWorkItem.size >= MAX_TRACKED_TASKS) {
            val oldest = tasksByWorkItem.keys.firstOrNull() ?: break
            tasksByWorkItem.remove(oldest)
        }
    }

    companion object {
        private const val MAX_TRACKED_TASKS = 64

        internal fun extractRelayAndAttachments(result: JsonElement?): Pair<String?, List<OrchestrationCardAttachment>> {
            val obj = result as? JsonObject ?: return null to emptyList()
            val directRelay = (obj["relayId"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
            val attachments = mutableListOf<OrchestrationCardAttachment>()
            val attArray = obj["attachments"] as? JsonArray
            if (attArray != null) {
                for (el in attArray) {
                    val attObj = el as? JsonObject ?: continue
                    val rId = (attObj["relayId"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } ?: continue
                    val mime = (attObj["mimeType"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                        ?: "application/octet-stream"
                    val name = (attObj["name"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                    attachments.add(OrchestrationCardAttachment(relayId = rId, mimeType = mime, name = name))
                }
            }
            if (directRelay != null && attachments.none { it.relayId == directRelay }) {
                val mime = (obj["mimeType"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                    ?: "application/octet-stream"
                val name = (obj["filename"] as? JsonPrimitive)?.contentOrNull?.trim()
                    ?: (obj["name"] as? JsonPrimitive)?.contentOrNull?.trim()
                attachments.add(OrchestrationCardAttachment(relayId = directRelay, mimeType = mime, name = name))
            }
            val firstRelay = directRelay ?: attachments.firstOrNull()?.relayId
            return firstRelay to attachments
        }

        internal fun extractOutputSummary(result: JsonElement?): String? {
            val obj = result as? JsonObject ?: return null
            return (obj["summary"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                ?: (obj["message"] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
        }
    }
}

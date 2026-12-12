package app.amber.cloud.orchestration

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.coroutineContext
import kotlin.uuid.Uuid

/** Signals are only wakeups; the SQLite inbox is the source of truth. */
class WorkerEventInbox(private val kernel:DefaultCloudOrchestrationKernel) {
    // Each runner may prepare several rounds. A late arrival must never be attributed
    // to an earlier failed model request, even when that request throws.
    internal class Attempt(var inputIds: Set<String>) : AbstractCoroutineContextElement(Key) {
        companion object Key : CoroutineContext.Key<Attempt>
    }

    private val signals=ConcurrentHashMap<String,Channel<Unit>>()
    private val stopping=ConcurrentHashMap.newKeySet<String>()
    private val wakeListeners=ConcurrentHashMap<String,CopyOnWriteArrayList<() -> Unit>>()
    fun signal(id:String){
        signals.computeIfAbsent(id){Channel(Channel.CONFLATED)}.trySend(Unit)
        wakeListeners[id]?.forEach { runCatching { it() } }
    }
    fun requestStop(id: String) {
        kernel.store.dialogue.markStopping(id)
        stopping.add(id)
        signal(id)
    }
    fun watchEvents(id: String, onWake: () -> Unit): () -> Unit {
        val list = wakeListeners.computeIfAbsent(id) { CopyOnWriteArrayList() }
        list.add(onWake)
        return { list.remove(onWake) }
    }
    fun isStopping(id:String)=id in stopping || kernel.store.dialogue.isStopping(id)
    fun pending(id:String)=kernel.store.dialogue.pending(workItemId=id).filter {it.kind=="followup"||it.kind=="process"}
    suspend fun prepare(
        item: CloudWorkItemRecord,
        includeSource: Boolean = false,
        attachmentParts: suspend (String, DialogueInput) -> List<UIMessagePart> = { _, _ -> emptyList() },
    ): List<DialogueInput> {
        val inputs = pending(item.workItemId)
        coroutineContext[Attempt]?.inputIds = inputs.mapTo(mutableSetOf()) { it.id }
        val sources = if (includeSource) item.sourceProvenance
            .filter { it.channelId == "app" && it.messageId.startsWith("native:") }
            .mapNotNull { kernel.store.dialogue.findById(it.messageId.removePrefix("native:")) }
            .filter { !it.attachments.isNullOrEmpty() }
        else emptyList()
        if (sources.isEmpty() && inputs.isEmpty()) return inputs
        val sessionId = item.workerSessionId!!
        val recorded = kernel.conversationStorage.loadConversation(Uuid.parse(sessionId))
            ?.messageNodes.orEmpty().mapTo(mutableSetOf()) { it.currentMessage.id }
        for (input in sources + inputs) {
            val id = if (input.kind == "message")
                Uuid.parse(UUID.nameUUIDFromBytes("${item.workItemId}:${input.id}".encodeToByteArray()).toString())
            else Uuid.parse(input.id)
            if (!recorded.add(id)) continue
            val text = if (input.kind == "message") "【随任务转交的附件】"
                else "【任务事件 ${input.kind} · ${input.id}】\n${input.text}" + input.replyTo?.promptContext().orEmpty()
            val message = UIMessage.user(text).copy(id = id)
            kernel.appendMessageToSessionInternal(
                sessionId, message.copy(parts = message.parts + attachmentParts(item.workItemId, input)), System.currentTimeMillis()
            )
        }
        return inputs
    }
    suspend fun await(id:String) {
        val channel=signals.computeIfAbsent(id){Channel(Channel.CONFLATED)}
        while(pending(id).isEmpty()&&!isStopping(id)&&kernel.store.getWorkItem(id)?.state?.isTerminal==false)channel.receive()
    }

    suspend fun awaitUntil(id: String, timeoutMs: Long, predicate: () -> Boolean): Boolean {
        if (predicate()) return true
        if (timeoutMs <= 0L) return false
        val wakeSignal = Channel<Unit>(Channel.CONFLATED)
        val unwatch = watchEvents(id) { wakeSignal.trySend(Unit) }
        return try {
            if (predicate()) return true
            if (timeoutMs == Long.MAX_VALUE) {
                while (!predicate()) {
                    wakeSignal.receive()
                }
                true
            } else {
                val matched = withTimeoutOrNull(timeoutMs) {
                    while (!predicate()) {
                        wakeSignal.receive()
                    }
                    true
                }
                matched == true || predicate()
            }
        } finally {
            unwatch()
        }
    }
}

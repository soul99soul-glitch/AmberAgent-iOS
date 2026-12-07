package app.amber.core.storage.conversation.sqlite

import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.MessageNode
import kotlinx.serialization.json.JsonObject

internal data class ExistingNodeMeta(
    val nodeId: String,
    val seq: Long,
    val contentHash: String,
)

internal class CachedNodeWrite(
    private val nodeRef: MessageNode,
    private val contentHash: String,
) {
    private val partMetadata = buildList<Pair<UIMessagePart, JsonObject?>> {
        fun capture(part: UIMessagePart) {
            add(part to part.metadata)
            if (part is UIMessagePart.Tool) part.output.forEach(::capture)
        }
        nodeRef.messages.forEach { it.parts.forEach(::capture) }
    }

    fun matches(node: MessageNode, storedHash: String): Boolean =
        nodeRef === node && contentHash == storedHash && partMetadata.all { (part, saved) -> part.metadata == saved }
}

internal data class SeqPlan(
    val assignedSeqs: LongArray,
    val nextSeq: Long,
    val didRenumber: Boolean,
)

/**
 * Pure sequence planning for `saveWindow` (§2.4 step 4):
 * - Preserves existing nodes' seqs whenever their relative order stays strictly increasing.
 * - Tail inserts consume `nextSeq` in steps of [ConversationSqlSchema.SEQ_STRIDE] (1024).
 * - Mid-window inserts take evenly spaced midpoints between neighbors.
 * - If order is disrupted or a midpoint gap is exhausted, renumbers the entire window to
 *   `baseSeq + i * 1024` (where `baseSeq = max(0, windowStartSeq)` when bounded, else 0).
 */
internal object ConversationNodeDiff {

    fun planSequences(
        incomingNodeIds: List<String>,
        existingByNodeId: Map<String, ExistingNodeMeta>,
        windowStartSeq: Long,
        currentNextSeq: Long,
    ): SeqPlan {
        val count = incomingNodeIds.size
        if (count == 0) {
            return SeqPlan(LongArray(0), currentNextSeq, didRenumber = false)
        }

        // 1. Check whether existing nodes in incoming preserve strictly increasing seq.
        var lastExistingSeq: Long? = null
        var orderPreserved = true
        for (nodeId in incomingNodeIds) {
            val existing = existingByNodeId[nodeId] ?: continue
            if (lastExistingSeq != null && existing.seq <= lastExistingSeq) {
                orderPreserved = false
                break
            }
            lastExistingSeq = existing.seq
        }

        if (orderPreserved) {
            val assigned = LongArray(count)
            var nextSeq = currentNextSeq
            var gapExhausted = false

            var i = 0
            while (i < count) {
                val existing = existingByNodeId[incomingNodeIds[i]]
                if (existing != null) {
                    assigned[i] = existing.seq
                    if (existing.seq >= nextSeq) {
                        nextSeq = existing.seq + ConversationSqlSchema.SEQ_STRIDE
                    }
                    i += 1
                    continue
                }

                // Contiguous run of new nodes: [runStart .. runEnd)
                val runStart = i
                while (i < count && incomingNodeIds[i] !in existingByNodeId) {
                    i += 1
                }
                val runEnd = i
                val runLength = runEnd - runStart
                val prevSeq: Long? = if (runStart > 0) assigned[runStart - 1] else null
                val nextExistingSeq: Long? = if (runEnd < count) existingByNodeId[incomingNodeIds[runEnd]]!!.seq else null

                when {
                    nextExistingSeq == null -> {
                        // Tail append
                        val minStart = maxOf(
                            nextSeq,
                            if (prevSeq != null) prevSeq + ConversationSqlSchema.SEQ_STRIDE else 0L,
                            if (windowStartSeq > Long.MIN_VALUE) windowStartSeq else 0L,
                        )
                        var seq = minStart
                        for (idx in runStart until runEnd) {
                            assigned[idx] = seq
                            seq += ConversationSqlSchema.SEQ_STRIDE
                        }
                        nextSeq = seq
                    }
                    prevSeq == null -> {
                        // Inserted before the first existing node in the window.
                        if (windowStartSeq == Long.MIN_VALUE) {
                            // Unbounded save (full replace): try placing cleanly before nextExistingSeq if >= 0,
                            // otherwise renumber so seq stays non-negative and evenly spaced.
                            val span = nextExistingSeq
                            if (span >= runLength.toLong()) {
                                val step = maxOf(1L, span / (runLength + 1).toLong())
                                if (step * runLength.toLong() < nextExistingSeq) {
                                    for (j in 0 until runLength) {
                                        assigned[runStart + j] = step * (j + 1).toLong()
                                    }
                                } else {
                                    gapExhausted = true
                                    break
                                }
                            } else {
                                gapExhausted = true
                                break
                            }
                        } else {
                            // Bounded window: new nodes must sit in [windowStartSeq, nextExistingSeq).
                            val available = nextExistingSeq - windowStartSeq
                            if (available < runLength.toLong()) {
                                gapExhausted = true
                                break
                            }
                            val step = maxOf(1L, available / runLength.toLong())
                            for (j in 0 until runLength) {
                                val candidate = windowStartSeq + step * j.toLong()
                                if (candidate >= nextExistingSeq) {
                                    gapExhausted = true
                                    break
                                }
                                assigned[runStart + j] = candidate
                            }
                            if (gapExhausted) break
                        }
                    }
                    else -> {
                        // Inserted strictly between prevSeq and nextExistingSeq.
                        val gap = nextExistingSeq - prevSeq
                        if (gap <= runLength.toLong()) {
                            gapExhausted = true
                            break
                        }
                        val step = gap / (runLength + 1).toLong()
                        if (step <= 0L) {
                            gapExhausted = true
                            break
                        }
                        for (j in 0 until runLength) {
                            assigned[runStart + j] = prevSeq + step * (j + 1).toLong()
                        }
                    }
                }
            }

            if (!gapExhausted) {
                // Guarantee nextSeq strictly exceeds the maximum assigned seq.
                val maxAssigned = assigned[count - 1]
                if (nextSeq <= maxAssigned) {
                    nextSeq = maxAssigned + ConversationSqlSchema.SEQ_STRIDE
                }
                return SeqPlan(assigned, nextSeq, didRenumber = false)
            }
        }

        // Fallback: renumber entire window cleanly at 1024 intervals.
        val baseSeq = if (windowStartSeq > Long.MIN_VALUE) windowStartSeq else 0L
        val assigned = LongArray(count) { idx ->
            baseSeq + idx.toLong() * ConversationSqlSchema.SEQ_STRIDE
        }
        val nextSeq = maxOf(currentNextSeq, baseSeq + count.toLong() * ConversationSqlSchema.SEQ_STRIDE)
        return SeqPlan(assigned, nextSeq, didRenumber = true)
    }
}

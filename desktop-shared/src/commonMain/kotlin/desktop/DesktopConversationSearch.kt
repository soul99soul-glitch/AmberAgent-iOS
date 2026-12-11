@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class)

package desktop

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationStorageInterface
import app.amber.core.storage.conversation.ConversationSummary
import app.amber.core.storage.conversation.sqlite.SqliteConversationStorage
import kotlinx.serialization.Serializable
import kotlin.uuid.Uuid

@Serializable
internal data class DesktopConversationSummary(
    val id: String,
    val title: String,
    val updatedAt: Double,
    val isPinned: Boolean,
    val messageCount: Int,
)

@Serializable
internal data class DesktopConversationSearchResult(
    val id: String,
    val title: String,
    val updatedAt: Double,
    val isPinned: Boolean,
    val messageCount: Int,
    val kind: String,
    val messageID: String? = null,
    val matchedText: String,
)

internal fun ConversationSummary.desktopSummary() = DesktopConversationSummary(
    id.toString(), title, updateAt.toEpochMilliseconds().toDouble(), isPinned, messageCount,
)

private fun ConversationSummary.searchResult(kind: String, messageID: String? = null, matchedText: String) =
    DesktopConversationSearchResult(id.toString(), title, updateAt.toEpochMilliseconds().toDouble(),
        isPinned, messageCount, kind, messageID, matchedText)

private fun String.searchText(): String = trim().split(Regex("\\s+")).joinToString(" ")

private fun pickFtsRecallToken(needle: String): String {
    val tokens = needle.split(' ').filter { it.isNotEmpty() }
    if (tokens.size <= 1) return needle
    // Multi-word queries can span newlines/multiple spaces in raw stored text (e.g. "NEEDLE\n  result"),
    // so recall with the longest single token via FTS5/LIKE and verify the full normalized phrase on fetched nodes.
    return tokens.maxByOrNull { it.length } ?: needle
}

private fun matchCurrentMessageText(node: MessageNode, needle: String): Pair<String, String>? {
    val message = node.messages.getOrNull(node.selectIndex) ?: return null
    if (message.role == MessageRole.SYSTEM) return null
    val text = message.parts.filterIsInstance<UIMessagePart.Text>().joinToString("") { it.text }.searchText()
    return if (text.contains(needle, ignoreCase = true)) message.id.toString() to text else null
}

internal suspend fun desktopSearch(storage: ConversationStorageInterface, query: String): List<DesktopConversationSearchResult> {
    val needle = query.searchText()
    if (needle.isEmpty()) return emptyList()
    val summaries = storage.listSummaries()
    val titleMatches = summaries.filter { it.title.searchText().contains(needle, ignoreCase = true) }
    val results = titleMatches.take(200).map { it.searchResult("title", matchedText = it.title) }.toMutableList()
    if (results.size == 200) return results
    val titleIDs = titleMatches.map { it.id }.toSet()

    if (storage is SqliteConversationStorage && !storage.isReadOnlyLegacyFallback) {
        val summaryById = summaries.associateBy { it.id }
        val recallQuery = pickFtsRecallToken(needle)
        val rawHits = storage.searchMessages(query = recallQuery, conversationId = null, limit = 400)
        // Group candidate node IDs by conversation in seq-descending order (matching searchMessages output).
        val candidateNodeIdsByConv = LinkedHashMap<Uuid, MutableList<String>>()
        for (hit in rawHits) {
            if (hit.conversationId in titleIDs) continue
            if (hit.conversationId !in summaryById) continue
            candidateNodeIdsByConv.getOrPut(hit.conversationId) { mutableListOf() }
                .add(hit.nodeId.toString().lowercase())
        }
        val matchedByConv = HashMap<Uuid, Pair<String, String>>()
        for ((convId, nodeIds) in candidateNodeIdsByConv) {
            val fetched = storage.fetchNodesByNodeIds(convId, nodeIds)
            // `nodeIds` preserves seq DESC ordering from searchMessages, so the first verified hit is the latest message.
            for (nodeId in nodeIds) {
                val node = fetched[nodeId] ?: continue
                val verified = matchCurrentMessageText(node, needle)
                if (verified != null) {
                    matchedByConv[convId] = verified
                    break
                }
            }
        }
        // Emit results in summary order (isPinned DESC, updateAt DESC) to match legacy presentation ordering.
        for (summary in summaries) {
            if (summary.id in titleIDs) continue
            val match = matchedByConv[summary.id] ?: continue
            results += summary.searchResult("message", match.first, match.second)
            if (results.size == 200) break
        }
        return results
    }

    // Fallback when running on non-SQLite storage or read-only legacy fallback mode.
    for (summary in summaries) {
        if (summary.id in titleIDs) continue
        val conversation = storage.loadConversation(summary.id) ?: continue
        val match = conversation.currentMessages.asReversed().firstNotNullOfOrNull { message ->
            if (message.role == MessageRole.SYSTEM) return@firstNotNullOfOrNull null
            val text = message.parts.filterIsInstance<UIMessagePart.Text>().joinToString("") { it.text }.searchText()
            if (text.contains(needle, ignoreCase = true)) message.id.toString() to text else null
        } ?: continue
        results += summary.searchResult("message", match.first, match.second)
        if (results.size == 200) break
    }
    return results
}

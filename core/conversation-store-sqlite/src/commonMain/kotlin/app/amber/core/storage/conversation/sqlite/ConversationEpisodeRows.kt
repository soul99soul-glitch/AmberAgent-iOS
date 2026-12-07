package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import kotlin.uuid.Uuid

/**
 * Persisted row in the `episodes` table (§2.2 / §2.3).
 * Used by Phase 2 (`ChatEpisodeStore`); schema and CRUD are implemented in Wave A.
 */
data class ConversationEpisodeRow(
    val conversationId: Uuid,
    val episodeId: String,
    val ordinal: Int,
    val startNodeId: Uuid,
    val endNodeId: Uuid,
    val startSeq: Long,
    val endSeq: Long,
    val startMessageId: String,
    val endMessageId: String,
    val turnCount: Int,
    val startedAt: Long,
    val sealedAt: Long,
    val sealReason: String,
    val title: String,
    val summary: String,
    val distillationStatus: String,
)

internal object ConversationEpisodeRows {

    fun listEpisodes(connection: SQLiteConnection, conversationId: Uuid): List<ConversationEpisodeRow> {
        val idText = conversationId.toString().lowercase()
        val rows = mutableListOf<ConversationEpisodeRow>()
        connection.prepare(
            """
            SELECT episode_id, ordinal, start_node_id, end_node_id, start_seq, end_seq,
                   start_message_id, end_message_id, turn_count, started_at, sealed_at,
                   seal_reason, title, summary, distillation_status
            FROM episodes
            WHERE conversation_id = ?
            ORDER BY ordinal ASC, end_seq ASC
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, idText)
            while (stmt.step()) {
                rows += ConversationEpisodeRow(
                    conversationId = conversationId,
                    episodeId = stmt.getText(0),
                    ordinal = stmt.getInt(1),
                    startNodeId = Uuid.parse(stmt.getText(2)),
                    endNodeId = Uuid.parse(stmt.getText(3)),
                    startSeq = stmt.getLong(4),
                    endSeq = stmt.getLong(5),
                    startMessageId = stmt.getText(6),
                    endMessageId = stmt.getText(7),
                    turnCount = stmt.getInt(8),
                    startedAt = stmt.getLong(9),
                    sealedAt = stmt.getLong(10),
                    sealReason = stmt.getText(11),
                    title = stmt.getText(12),
                    summary = stmt.getText(13),
                    distillationStatus = stmt.getText(14),
                )
            }
        }
        return rows
    }

    fun lastEpisodeEndSeq(connection: SQLiteConnection, conversationId: Uuid): Long? {
        val idText = conversationId.toString().lowercase()
        return connection.prepare(
            "SELECT MAX(end_seq) FROM episodes WHERE conversation_id = ?",
        ).use { stmt ->
            stmt.bindText(1, idText)
            if (stmt.step() && !stmt.isNull(0)) stmt.getLong(0) else null
        }
    }

    fun upsertEpisode(connection: SQLiteConnection, row: ConversationEpisodeRow) {
        connection.prepare(
            """
            INSERT INTO episodes (
              conversation_id, episode_id, ordinal, start_node_id, end_node_id,
              start_seq, end_seq, start_message_id, end_message_id, turn_count,
              started_at, sealed_at, seal_reason, title, summary, distillation_status
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id, episode_id) DO UPDATE SET
              ordinal = excluded.ordinal,
              start_node_id = excluded.start_node_id,
              end_node_id = excluded.end_node_id,
              start_seq = excluded.start_seq,
              end_seq = excluded.end_seq,
              start_message_id = excluded.start_message_id,
              end_message_id = excluded.end_message_id,
              turn_count = excluded.turn_count,
              started_at = excluded.started_at,
              sealed_at = excluded.sealed_at,
              seal_reason = excluded.seal_reason,
              title = excluded.title,
              summary = excluded.summary,
              distillation_status = excluded.distillation_status
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, row.conversationId.toString().lowercase())
            stmt.bindText(2, row.episodeId)
            stmt.bindInt(3, row.ordinal)
            stmt.bindText(4, row.startNodeId.toString().lowercase())
            stmt.bindText(5, row.endNodeId.toString().lowercase())
            stmt.bindLong(6, row.startSeq)
            stmt.bindLong(7, row.endSeq)
            stmt.bindText(8, row.startMessageId)
            stmt.bindText(9, row.endMessageId)
            stmt.bindInt(10, row.turnCount)
            stmt.bindLong(11, row.startedAt)
            stmt.bindLong(12, row.sealedAt)
            stmt.bindText(13, row.sealReason)
            stmt.bindText(14, row.title)
            stmt.bindText(15, row.summary)
            stmt.bindText(16, row.distillationStatus)
            stmt.step()
        }
    }

    fun updateEpisodeDigest(
        connection: SQLiteConnection,
        conversationId: Uuid,
        episodeId: String,
        title: String,
        summary: String,
        distillationStatus: String,
    ) {
        connection.prepare(
            """
            UPDATE episodes
            SET title = ?, summary = ?, distillation_status = ?
            WHERE conversation_id = ? AND episode_id = ?
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, title)
            stmt.bindText(2, summary)
            stmt.bindText(3, distillationStatus)
            stmt.bindText(4, conversationId.toString().lowercase())
            stmt.bindText(5, episodeId)
            stmt.step()
        }
    }

    fun deleteEpisodes(connection: SQLiteConnection, conversationId: Uuid) {
        connection.prepare("DELETE FROM episodes WHERE conversation_id = ?").use { stmt ->
            stmt.bindText(1, conversationId.toString().lowercase())
            stmt.step()
        }
    }

    /** Updates cached `start_seq` / `end_seq` on episodes whose boundary nodes were renumbered. */
    fun syncEpisodeSeqsForRenumberedNodes(
        connection: SQLiteConnection,
        conversationIdText: String,
        newSeqByNodeId: Map<String, Long>,
    ) {
        if (newSeqByNodeId.isEmpty()) return
        connection.prepare(
            "UPDATE episodes SET start_seq = ? WHERE conversation_id = ? AND start_node_id = ?",
        ).use { startStmt ->
            connection.prepare(
                "UPDATE episodes SET end_seq = ? WHERE conversation_id = ? AND end_node_id = ?",
            ).use { endStmt ->
                for ((nodeId, seq) in newSeqByNodeId) {
                    startStmt.reset()
                    startStmt.clearBindings()
                    startStmt.bindLong(1, seq)
                    startStmt.bindText(2, conversationIdText)
                    startStmt.bindText(3, nodeId)
                    startStmt.step()

                    endStmt.reset()
                    endStmt.clearBindings()
                    endStmt.bindLong(1, seq)
                    endStmt.bindText(2, conversationIdText)
                    endStmt.bindText(3, nodeId)
                    endStmt.step()
                }
            }
        }
    }

    fun recordMessageTimestamp(
        connection: SQLiteConnection,
        conversationId: Uuid,
        messageId: String,
        timestampMillis: Long,
    ) {
        connection.prepare(
            """
            INSERT INTO message_timestamps (conversation_id, message_id, ts)
            VALUES (?, ?, ?)
            ON CONFLICT(conversation_id, message_id) DO UPDATE SET ts = excluded.ts
            """.trimIndent(),
        ).use { stmt ->
            stmt.bindText(1, conversationId.toString().lowercase())
            stmt.bindText(2, messageId)
            stmt.bindLong(3, timestampMillis)
            stmt.step()
        }
    }

    fun recordMessageTimestamps(
        connection: SQLiteConnection,
        conversationId: Uuid,
        entries: Map<String, Long>,
    ) {
        if (entries.isEmpty()) return
        val idText = conversationId.toString().lowercase()
        connection.prepare(
            """
            INSERT INTO message_timestamps (conversation_id, message_id, ts)
            VALUES (?, ?, ?)
            ON CONFLICT(conversation_id, message_id) DO UPDATE SET ts = excluded.ts
            """.trimIndent(),
        ).use { stmt ->
            for ((messageId, ts) in entries) {
                stmt.reset()
                stmt.clearBindings()
                stmt.bindText(1, idText)
                stmt.bindText(2, messageId)
                stmt.bindLong(3, ts)
                stmt.step()
            }
        }
    }

    fun readTimestamps(
        connection: SQLiteConnection,
        conversationId: Uuid,
        messageIds: List<String>,
    ): Map<String, Long> {
        if (messageIds.isEmpty()) return emptyMap()
        val idText = conversationId.toString().lowercase()
        val result = LinkedHashMap<String, Long>(messageIds.size)
        for (chunk in messageIds.chunked(400)) {
            val placeholders = chunk.joinToString(",") { "?" }
            connection.prepare(
                "SELECT message_id, ts FROM message_timestamps WHERE conversation_id = ? AND message_id IN ($placeholders)",
            ).use { stmt ->
                stmt.bindText(1, idText)
                chunk.forEachIndexed { idx, msgId -> stmt.bindText(idx + 2, msgId) }
                while (stmt.step()) {
                    result[stmt.getText(0)] = stmt.getLong(1)
                }
            }
        }
        return result
    }

    fun readAllTimestamps(
        connection: SQLiteConnection,
        conversationId: Uuid,
    ): Map<String, Long> {
        val idText = conversationId.toString().lowercase()
        val result = LinkedHashMap<String, Long>()
        connection.prepare(
            "SELECT message_id, ts FROM message_timestamps WHERE conversation_id = ?",
        ).use { stmt ->
            stmt.bindText(1, idText)
            while (stmt.step()) {
                result[stmt.getText(0)] = stmt.getLong(1)
            }
        }
        return result
    }
}

package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import androidx.sqlite.execSQL
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.MessageNode

internal object ConversationSqlSchema {
    const val DB_FILENAME = "amber-conversations.db"
    const val SCHEMA_VERSION_V1 = "1"
    const val SCHEMA_VERSION = "2"
    const val META_SCHEMA_VERSION = "schema_version"
    const val META_LEGACY_MIGRATION = "legacy_json_migration"
    const val META_MIGRATION_REPORT = "migration_report"
    const val MIGRATION_PENDING = "pending"
    const val MIGRATION_COMPLETE = "complete"
    const val KIND_MAIN = "main"
    const val KIND_EXECUTION_LINE = "execution_line"
    const val SEQ_STRIDE = 1024L

    fun configureConnection(connection: SQLiteConnection, setWalMode: Boolean) {
        if (setWalMode) {
            // PRAGMA journal_mode and wal_autocheckpoint return a row; step cleanly.
            connection.prepare("PRAGMA journal_mode = WAL").use { it.step() }
            connection.prepare("PRAGMA wal_autocheckpoint = 4000").use { it.step() }
        }
        connection.execSQL("PRAGMA synchronous = NORMAL")
        connection.execSQL("PRAGMA foreign_keys = ON")
        connection.execSQL("PRAGMA busy_timeout = 5000")
        connection.execSQL("PRAGMA temp_store = MEMORY")
        connection.execSQL("PRAGMA cache_size = -16384")
        connection.prepare("PRAGMA mmap_size = 67108864").use { it.step() }
    }

    /**
     * Ensures schema_version = 2 tables, indexes, and External Content FTS5 exist.
     * - Cold-start fast path: if both v2 and the collaboration extension are current, skips any write
     *   transaction or DDL statements.
     * - Lossless in-place v1 -> v2 upgrade: adds `messages.search_text`, backfills all existing
     *   rows, rebuilds External Content FTS5, creates the 3 v2 indexes, and bumps `schema_version`
     *   atomically inside a single `BEGIN IMMEDIATE` transaction without dropping any rows.
     *
     * Returns true if `message_fts` is a real External Content FTS5 trigram virtual table.
     */
    fun initializeSchema(connection: SQLiteConnection): Boolean {
        val fastVersion = runCatching { getMeta(connection, META_SCHEMA_VERSION) }.getOrNull()
        if (fastVersion == SCHEMA_VERSION && CollabSchema.ready(connection)) {
            return isExternalContentFts5Present(connection)
        }

        return inImmediateTransaction(connection) {
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS meta (
                  key TEXT PRIMARY KEY,
                  value TEXT NOT NULL
                )
                """.trimIndent(),
            )
            val existingVersion = getMeta(connection, META_SCHEMA_VERSION)
            CollabSchema.install(connection)
            if (existingVersion == SCHEMA_VERSION) {
                return@inImmediateTransaction isExternalContentFts5Present(connection)
            }

            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS conversations (
                  id TEXT PRIMARY KEY,
                  header_json TEXT NOT NULL,
                  title TEXT NOT NULL,
                  assistant_id TEXT NOT NULL,
                  create_at INTEGER NOT NULL,
                  update_at INTEGER NOT NULL,
                  is_pinned INTEGER NOT NULL,
                  memory_mode TEXT NOT NULL,
                  message_count INTEGER NOT NULL,
                  has_image_generation_tool INTEGER NOT NULL,
                  kind TEXT NOT NULL DEFAULT 'main',
                  parent_conversation_id TEXT,
                  next_seq INTEGER NOT NULL
                )
                """.trimIndent(),
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_conv_list ON conversations(kind, is_pinned DESC, update_at DESC)",
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS messages (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  node_id TEXT NOT NULL,
                  seq INTEGER NOT NULL,
                  node_json TEXT NOT NULL,
                  content_hash TEXT NOT NULL,
                  role TEXT NOT NULL,
                  selected_message_id TEXT NOT NULL,
                  variant_count INTEGER NOT NULL,
                  created_at INTEGER NOT NULL,
                  has_image_gen INTEGER NOT NULL,
                  search_text TEXT NOT NULL DEFAULT '',
                  PRIMARY KEY (conversation_id, node_id)
                )
                """.trimIndent(),
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_messages_seq ON messages(conversation_id, seq)",
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS message_ids (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  message_id TEXT NOT NULL,
                  node_id TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, message_id)
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS blob_refs (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  node_id TEXT NOT NULL,
                  blob_name TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, node_id, blob_name)
                )
                """.trimIndent(),
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_blob_refs_name ON blob_refs(conversation_id, blob_name)",
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS episodes (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  episode_id TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  start_node_id TEXT NOT NULL,
                  end_node_id TEXT NOT NULL,
                  start_seq INTEGER NOT NULL,
                  end_seq INTEGER NOT NULL,
                  start_message_id TEXT NOT NULL,
                  end_message_id TEXT NOT NULL,
                  turn_count INTEGER NOT NULL,
                  started_at INTEGER NOT NULL,
                  sealed_at INTEGER NOT NULL,
                  seal_reason TEXT NOT NULL,
                  title TEXT NOT NULL,
                  summary TEXT NOT NULL,
                  distillation_status TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, episode_id)
                )
                """.trimIndent(),
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_episodes_seq ON episodes(conversation_id, end_seq)",
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS message_timestamps (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  message_id TEXT NOT NULL,
                  ts INTEGER NOT NULL,
                  PRIMARY KEY (conversation_id, message_id)
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS legacy_import (
                  file_name TEXT PRIMARY KEY,
                  sha256 TEXT NOT NULL,
                  byte_size INTEGER NOT NULL,
                  node_count INTEGER,
                  status TEXT NOT NULL,
                  detail TEXT,
                  updated_at INTEGER NOT NULL
                )
                """.trimIndent(),
            )

            // Lossless v1 -> v2 upgrade: add `messages.search_text` and backfill existing rows.
            val addedSearchTextColumn = ensureSearchTextColumn(connection)
            if (addedSearchTextColumn) {
                backfillSearchTextFromV1(connection)
            }

            // Schema v2 targeted indexes.
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_message_ids_conv_node ON message_ids(conversation_id, node_id)",
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_messages_imagegen ON messages(conversation_id) WHERE has_image_gen = 1",
            )
            connection.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_messages_branched ON messages(conversation_id, seq, node_id, selected_message_id) WHERE variant_count > 1",
            )

            val fts5Enabled = ensureExternalContentFts5Table(connection, forceRebuild = addedSearchTextColumn || existingVersion != null)

            setMeta(connection, META_SCHEMA_VERSION, SCHEMA_VERSION)
            connection.prepare(
                "INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)",
            ).use { stmt ->
                stmt.bindText(1, META_LEGACY_MIGRATION)
                stmt.bindText(2, MIGRATION_PENDING)
                stmt.step()
            }
            fts5Enabled
        }
    }

    private fun ensureSearchTextColumn(connection: SQLiteConnection): Boolean {
        var hasSearchText = false
        connection.prepare("PRAGMA table_info(messages)").use { stmt ->
            while (stmt.step()) {
                if (stmt.getText(1).equals("search_text", ignoreCase = true)) {
                    hasSearchText = true
                    break
                }
            }
        }
        if (hasSearchText) return false
        connection.execSQL("ALTER TABLE messages ADD COLUMN search_text TEXT NOT NULL DEFAULT ''")
        return true
    }

    /**
     * Backfills `messages.search_text` during a v1 -> v2 in-place upgrade:
     * 1) Fast pass: copy existing text from v1 `message_fts` (single sequential read + PK updates).
     * 2) Completeness pass: for any rows still having empty `search_text` (e.g., rows missing from
     *    v1 `message_fts` or image-only nodes), decode `node_json` and extract searchable text.
     */
    private fun backfillSearchTextFromV1(connection: SQLiteConnection) {
        val v1FtsSql = readMessageFtsSql(connection)
        if (v1FtsSql != null && v1FtsSql.contains("conversation_id", ignoreCase = true)) {
            val copied = ArrayList<Triple<String, String, String>>()
            runCatching {
                connection.prepare("SELECT conversation_id, node_id, text FROM message_fts").use { stmt ->
                    while (stmt.step()) {
                        val text = stmt.getText(2)
                        if (text.isNotEmpty()) {
                            copied += Triple(stmt.getText(0), stmt.getText(1), text)
                        }
                    }
                }
            }
            if (copied.isNotEmpty()) {
                connection.prepare(
                    "UPDATE messages SET search_text = ? WHERE conversation_id = ? AND node_id = ?",
                ).use { updateStmt ->
                    for ((convId, nodeId, text) in copied) {
                        updateStmt.reset()
                        updateStmt.clearBindings()
                        updateStmt.bindText(1, text)
                        updateStmt.bindText(2, convId)
                        updateStmt.bindText(3, nodeId)
                        updateStmt.step()
                    }
                }
            }
        }

        // Fill any remaining rows whose search_text is still empty directly from authoritative node_json.
        val remaining = ArrayList<Pair<Long, String>>()
        connection.prepare("SELECT rowid, node_json FROM messages WHERE search_text = ''").use { stmt ->
            while (stmt.step()) {
                val rowid = stmt.getLong(0)
                val nodeJson = stmt.getText(1)
                val extracted = runCatching {
                    ConversationSearchText.extract(JsonInstant.decodeFromString<MessageNode>(nodeJson))
                }.getOrDefault("")
                if (extracted.isNotEmpty()) {
                    remaining += rowid to extracted
                }
            }
        }
        if (remaining.isNotEmpty()) {
            connection.prepare("UPDATE messages SET search_text = ? WHERE rowid = ?").use { updateStmt ->
                for ((rowid, text) in remaining) {
                    updateStmt.reset()
                    updateStmt.clearBindings()
                    updateStmt.bindText(1, text)
                    updateStmt.bindLong(2, rowid)
                    updateStmt.step()
                }
            }
        }
    }

    private fun readMessageFtsSql(connection: SQLiteConnection): String? =
        connection.prepare(
            "SELECT sql FROM sqlite_master WHERE name = 'message_fts' LIMIT 1",
        ).use { stmt ->
            if (stmt.step() && !stmt.isNull(0)) stmt.getText(0) else null
        }

    private fun isExternalContentFts5Present(connection: SQLiteConnection): Boolean {
        val sql = readMessageFtsSql(connection) ?: return false
        return sql.contains("fts5", ignoreCase = true) && sql.contains("content=", ignoreCase = true)
    }

    private fun ensureExternalContentFts5Table(connection: SQLiteConnection, forceRebuild: Boolean): Boolean {
        val existingSql = readMessageFtsSql(connection)
        val alreadyExternalFts5 = existingSql != null
            && existingSql.contains("fts5", ignoreCase = true)
            && existingSql.contains("content=", ignoreCase = true)

        if (!alreadyExternalFts5) {
            if (existingSql != null) {
                connection.execSQL("DROP TABLE IF EXISTS message_fts")
                connection.execSQL("DROP INDEX IF EXISTS idx_message_fts_conv_node")
            }
            val createdFts5 = runCatching {
                connection.execSQL(
                    """
                    CREATE VIRTUAL TABLE message_fts USING fts5(
                      search_text, content='messages', content_rowid='rowid', tokenize='trigram'
                    )
                    """.trimIndent(),
                )
            }.isSuccess
            if (!createdFts5) return false
        }

        if (forceRebuild || !alreadyExternalFts5) {
            val hasRows = connection.prepare("SELECT 1 FROM messages LIMIT 1").use { it.step() }
            if (hasRows) {
                connection.execSQL("INSERT INTO message_fts(message_fts) VALUES('rebuild')")
            }
        }
        return true
    }

    fun getMeta(connection: SQLiteConnection, key: String): String? =
        connection.prepare("SELECT value FROM meta WHERE key = ?").use { stmt ->
            stmt.bindText(1, key)
            if (stmt.step()) stmt.getText(0) else null
        }

    fun setMeta(connection: SQLiteConnection, key: String, value: String) {
        connection.prepare(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        ).use { stmt ->
            stmt.bindText(1, key)
            stmt.bindText(2, value)
            stmt.step()
        }
    }

    fun readCompileOptions(connection: SQLiteConnection): Set<String> {
        val options = mutableSetOf<String>()
        connection.prepare("PRAGMA compile_options").use { stmt ->
            while (stmt.step()) {
                options += stmt.getText(0)
            }
        }
        return options
    }
}

/**
 * Per-connection cache of compiled [SQLiteStatement] instances.
 * Must only be accessed while holding the corresponding connection's Mutex (`writerMutex` or `readerMutex`).
 */
internal class StatementCache(private val connection: SQLiteConnection) {
    private val statements = HashMap<String, SQLiteStatement>()

    val size: Int get() = statements.size

    fun getOrPrepare(sql: String): SQLiteStatement =
        statements.getOrPut(sql) { connection.prepare(sql) }

    inline fun <R> use(sql: String, block: (SQLiteStatement) -> R): R {
        val stmt = getOrPrepare(sql)
        return try {
            block(stmt)
        } finally {
            stmt.reset()
            stmt.clearBindings()
        }
    }

    fun closeAll() {
        val values = statements.values.toList()
        statements.clear()
        for (stmt in values) {
            runCatching { stmt.close() }
        }
    }
}

internal inline fun <R> SQLiteConnection.withCachedStatement(
    cache: StatementCache?,
    sql: String,
    block: (SQLiteStatement) -> R,
): R = if (cache != null) {
    cache.use(sql, block)
} else {
    prepare(sql).use(block)
}

internal inline fun <T> inImmediateTransaction(
    connection: SQLiteConnection,
    block: () -> T,
): T {
    return inTransaction(connection, "BEGIN IMMEDIATE", block)
}

internal inline fun <T> inReadTransaction(connection: SQLiteConnection, block: () -> T): T =
    inTransaction(connection, "BEGIN", block)

private inline fun <T> inTransaction(connection: SQLiteConnection, begin: String, block: () -> T): T {
    connection.execSQL(begin)
    return try {
        val result = block()
        connection.execSQL("COMMIT")
        result
    } catch (error: Throwable) {
        runCatching { connection.execSQL("ROLLBACK") }
        throw error
    }
}

internal fun SQLiteStatement.bindOptionalText(index: Int, value: String?) {
    if (value == null) bindNull(index) else bindText(index, value)
}

internal fun SQLiteStatement.bindOptionalLong(index: Int, value: Long?) {
    if (value == null) bindNull(index) else bindLong(index, value)
}

package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import androidx.sqlite.execSQL

internal object ConversationSqlSchema {
    const val DB_FILENAME = "amber-conversations.db"
    const val SCHEMA_VERSION = "1"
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
            // PRAGMA journal_mode returns a row; step through it cleanly.
            connection.prepare("PRAGMA journal_mode = WAL").use { it.step() }
        }
        connection.execSQL("PRAGMA synchronous = NORMAL")
        connection.execSQL("PRAGMA foreign_keys = ON")
        connection.execSQL("PRAGMA busy_timeout = 5000")
        connection.execSQL("PRAGMA temp_store = MEMORY")
    }

    /**
     * Creates all schema_version = 1 tables and indexes.
     * Returns true if `message_fts` is a real FTS5 trigram virtual table,
     * false if FTS5/trigram was unavailable and it fell back to a plain table.
     */
    fun initializeSchema(connection: SQLiteConnection): Boolean {
        return inImmediateTransaction(connection) {
            connection.execSQL(
                """
                CREATE TABLE IF NOT EXISTS meta (
                  key TEXT PRIMARY KEY,
                  value TEXT NOT NULL
                )
                """.trimIndent(),
            )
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

            val fts5Enabled = ensureMessageFtsTable(connection)

            connection.prepare(
                "INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)",
            ).use { stmt ->
                stmt.bindText(1, META_SCHEMA_VERSION)
                stmt.bindText(2, SCHEMA_VERSION)
                stmt.step()
            }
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

    private fun ensureMessageFtsTable(connection: SQLiteConnection): Boolean {
        val existingSql = connection.prepare(
            "SELECT sql FROM sqlite_master WHERE name = 'message_fts' LIMIT 1",
        ).use { stmt ->
            if (stmt.step() && !stmt.isNull(0)) stmt.getText(0) else null
        }
        if (existingSql != null) {
            return existingSql.contains("fts5", ignoreCase = true)
        }
        val createdFts5 = runCatching {
            connection.execSQL(
                """
                CREATE VIRTUAL TABLE message_fts USING fts5(
                  text, conversation_id UNINDEXED, node_id UNINDEXED, tokenize = 'trigram'
                )
                """.trimIndent(),
            )
        }.isSuccess
        if (createdFts5) return true

        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS message_fts (
              text TEXT NOT NULL,
              conversation_id TEXT NOT NULL,
              node_id TEXT NOT NULL
            )
            """.trimIndent(),
        )
        connection.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_message_fts_conv_node ON message_fts(conversation_id, node_id)",
        )
        return false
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

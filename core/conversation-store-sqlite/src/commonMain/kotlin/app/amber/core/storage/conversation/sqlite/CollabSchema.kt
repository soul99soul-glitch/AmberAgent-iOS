package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.execSQL

/** Separate extension marker keeps the v2 message index and legacy migration cursors intact. */
internal object CollabSchema {
    const val KEY = "collab_delivery_version"
    // Wave 2A rejects unknown versions. ready() checks every additive column/table before fast return.
    private const val VERSION = "1"

    private class Table(val name: String, val primary: String, definition: String) {
        val columns = definition.split(',').map { it.trim() }.associate { it.substringBefore(' ') to it.substringAfter(' ') }
        val create = "CREATE TABLE IF NOT EXISTS $name ($definition, PRIMARY KEY ($primary))"

        fun ensure(db: SQLiteConnection, repair: Boolean): Boolean {
            if (repair) db.execSQL(create)
            val keys = mutableListOf<Pair<Long,String>>()
            val actual = db.prepare("PRAGMA table_info($name)").use { row ->
                buildMap {
                    while (row.step()) {
                        put(row.getText(1), row.getText(2))
                        if (row.getLong(5) > 0) keys.add(row.getLong(5) to row.getText(1))
                    }
                }
            }
            if (actual.isEmpty() && !repair) return false
            check(keys.sortedBy { it.first }.map { it.second } == primary.split(',')) { "Invalid key for $name" }
            for ((column, type) in columns) {
                if (column !in actual) {
                    if (!repair) return false
                    db.execSQL("ALTER TABLE $name ADD COLUMN $column $type")
                } else {
                    check(actual[column].equals(type.substringBefore(' '), ignoreCase = true)) { "Invalid $name.$column" }
                }
            }
            return true
        }
    }

    private val tables = listOf(
        Table("collab_event_receipt", "realm,event_id", """
            realm TEXT NOT NULL,event_id TEXT NOT NULL,task_id TEXT,result_version INTEGER,revision INTEGER,
            message_kind TEXT,scope TEXT,source_device_id TEXT,target_conversation_id TEXT,anchor_message_id TEXT,
            delivery_id TEXT,payload_ref TEXT,status TEXT,error_code TEXT,created_at_ms INTEGER,updated_at_ms INTEGER,
            work_item_id TEXT,call_id TEXT,detail_json TEXT,attachment_refs TEXT
        """),
        Table("collab_delivery_projection", "realm,task_id,result_version", """
            realm TEXT NOT NULL,task_id TEXT NOT NULL,result_version INTEGER NOT NULL,delivery_id TEXT,
            owner_device_id TEXT,origin_device_id TEXT,origin_ledger_id TEXT,target_conversation_id TEXT,
            anchor_message_id TEXT,delivery_mode TEXT,claim_epoch INTEGER,lease_until_ms INTEGER,state TEXT,
            raw_result_ref TEXT,answer_ref TEXT,visible_message_id TEXT,card_message_id TEXT,
            committed_at_ms INTEGER,projected_at_ms INTEGER,acked_at_ms INTEGER,created_at_ms INTEGER,updated_at_ms INTEGER,
            phase TEXT,approval_status TEXT,missing_attachment INTEGER NOT NULL DEFAULT 0,
            claim_request_id TEXT,summary_failed INTEGER NOT NULL DEFAULT 0,pruned_at_ms INTEGER,history_only INTEGER NOT NULL DEFAULT 0
        """),
        Table("collab_task_alias", "realm,alias_type,alias_value", """
            realm TEXT NOT NULL,alias_type TEXT NOT NULL,alias_value TEXT NOT NULL,task_id TEXT,origin_device_id TEXT,
            target_conversation_id TEXT,anchor_message_id TEXT,conflict_flag INTEGER NOT NULL DEFAULT 0,
            created_at_ms INTEGER,updated_at_ms INTEGER
        """),
        Table("collab_participant_view_state", "realm,participant_id,task_id", """
            realm TEXT NOT NULL,participant_id TEXT NOT NULL,task_id TEXT NOT NULL,
            unread INTEGER NOT NULL DEFAULT 0,archived_at_ms INTEGER,last_viewed_at_ms INTEGER,
            updated_at_ms INTEGER NOT NULL DEFAULT 0
        """),
        Table("collab_sync_cursor", "realm,participant_id,stream_key", """
            realm TEXT NOT NULL,participant_id TEXT NOT NULL,stream_key TEXT NOT NULL,
            cursor_value INTEGER NOT NULL DEFAULT 0,updated_at_ms INTEGER NOT NULL DEFAULT 0
        """),
    )

    private fun uniqueDelivery(db: SQLiteConnection): Boolean {
        val unique = db.prepare("PRAGMA index_list(collab_delivery_projection)").use { row ->
            var found = false
            while (row.step()) if (row.getText(1) == "idx_collab_delivery_id") found = row.getLong(2) == 1L
            found
        }
        return unique && db.prepare("PRAGMA index_info(idx_collab_delivery_id)").use {
            it.step() && it.getText(2) == "delivery_id" && !it.step()
        }
    }

    fun ready(db: SQLiteConnection) = ConversationSqlSchema.getMeta(db, KEY) == VERSION &&
        tables.all { it.ensure(db, false) } && uniqueDelivery(db)

    // Called within the existing BEGIN IMMEDIATE, including on a previously current v2 database.
    fun install(db: SQLiteConnection) {
        val version = ConversationSqlSchema.getMeta(db, KEY)
        check(version == null || version == "0" || version == VERSION) { "Unsupported collaboration extension" }
        tables.forEach { it.ensure(db, true) }
        db.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS idx_collab_delivery_id ON collab_delivery_projection(delivery_id)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_collab_receipts_delivery ON collab_event_receipt(delivery_id)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_collab_alias_task ON collab_task_alias(realm,task_id)")
        check(uniqueDelivery(db))
        ConversationSqlSchema.setMeta(db, KEY, VERSION)
    }
}

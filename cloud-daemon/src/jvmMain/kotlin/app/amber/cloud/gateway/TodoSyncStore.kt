package app.amber.cloud.gateway

import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

@Serializable
data class SyncTodoItem(
    val id: String,
    val title: String,
    val notes: String? = null,
    val status: String = "open",
    val dueAtMs: Long? = null,
    val remindAtMs: Long? = null,
    val priority: Int? = null,
    val sourceDeviceId: String? = null,
    val updatedAtMs: Long,
    val deletedAtMs: Long? = null,
)

@Serializable
data class TodoListResponseDto(
    val items: List<SyncTodoItem>,
    val serverTimeMs: Long,
)

@Serializable
data class TodoBatchRequestDto(
    val items: List<SyncTodoItem> = emptyList(),
)

@Serializable
data class TodoBatchResponseDto(
    val items: List<SyncTodoItem>,
    val mergedCount: Int,
    val serverTimeMs: Long,
)

/**
 * Lightweight atomic-file LWW todo sync store for `GET /v2/todos` and `POST /v2/todos/batch`.
 */
class TodoSyncStore(
    val storageFile: File,
    internal val clockMs: () -> Long = System::currentTimeMillis,
    private val maxItems: Int = MAX_STORED_ITEMS,
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val lock = Any()

    @Serializable
    private data class StoredTodo(val item: SyncTodoItem, val committedAtMs: Long)

    @Serializable
    private data class StoredState(val lastCommitMs: Long, val items: List<StoredTodo>)

    private var itemsById = LinkedHashMap<String, StoredTodo>()
    private var lastCommitMs = 0L

    init {
        loadFromDisk()
    }

    fun listSince(sinceMs: Long = 0L): TodoListResponseDto = synchronized(lock) {
        val filtered = itemsById.values
            .filter { sinceMs <= 0L || it.committedAtMs > sinceMs }
            .map { it.item }
            .sortedByDescending { it.effectiveModifiedAtMs() }
        TodoListResponseDto(items = filtered, serverTimeMs = lastCommitMs)
    }

    sealed interface BatchOutcome {
        data class Merged(val response: TodoBatchResponseDto) : BatchOutcome
        data class Invalid(val status: Int, val error: String) : BatchOutcome
    }

    /** A tool write shares the batch lock so a concurrent sync cannot be overwritten by a stale edit. */
    internal fun change(device: PairedDevice, id: String, edit: (SyncTodoItem) -> SyncTodoItem): SyncTodoItem? = synchronized(lock) {
        val old = itemsById[id]?.item?.takeIf { it.deletedAtMs == null } ?: return null
        val updated = edit(old)
        if (updated == old) return old
        val time = maxOf(clockMs(), Math.addExact(old.updatedAtMs, 1))
        val item = updated.copy(updatedAtMs = time, deletedAtMs = updated.deletedAtMs?.let { time }, sourceDeviceId = device.id)
        require(mergeBatch(device, listOf(item)) is BatchOutcome.Merged)
        itemsById[id]?.item
    }

    /** Re-check completion under the sync lock. Reopened and archived items must survive a stale selection. */
    internal fun clearCompleted(device: PairedDevice, ids: Set<String>): List<String> = synchronized(lock) {
        require(ids.size in 1..50)
        val now = clockMs()
        val selected = ids.mapNotNull { id ->
            val old = itemsById[id]?.item?.takeIf { it.deletedAtMs == null && it.status == "done" }
                ?: return@mapNotNull null
            val time = maxOf(now, Math.addExact(old.updatedAtMs, 1))
            old.copy(updatedAtMs = time, deletedAtMs = time, sourceDeviceId = device.id)
        }
        if (selected.isNotEmpty()) require(mergeBatch(device, selected) is BatchOutcome.Merged)
        selected.map { it.id }
    }

    fun mergeBatch(device: PairedDevice, incoming: List<SyncTodoItem>): BatchOutcome {
        if (incoming.size > MAX_BATCH_ITEMS) {
            return BatchOutcome.Invalid(400, "too_many_todos")
        }
        val normalized = ArrayList<SyncTodoItem>(incoming.size)
        for (raw in incoming) {
            val id = raw.id.trim()
            if (id.isEmpty() || id.length > MAX_ID_CHARS || id.any(Char::isISOControl)) {
                return BatchOutcome.Invalid(400, "invalid_todo_id")
            }
            val status = raw.status.trim().lowercase()
            if (status !in ALLOWED_STATUSES) {
                return BatchOutcome.Invalid(400, "invalid_todo_status")
            }
            if (raw.updatedAtMs < 0L || (raw.deletedAtMs != null && raw.deletedAtMs < 0L)) {
                return BatchOutcome.Invalid(400, "invalid_todo_timestamp")
            }
            val cleanTitle = CredentialRedactor.redact(raw.title)
                .replace('\r', ' ')
                .replace('\n', ' ')
                .trim()
                .take(MAX_TITLE_CHARS)
            if (cleanTitle.isEmpty() && raw.deletedAtMs == null) {
                return BatchOutcome.Invalid(400, "empty_todo_title")
            }
            val cleanNotes = raw.notes?.let { CredentialRedactor.redact(it).trim().take(MAX_NOTES_CHARS) }
                ?.takeIf { it.isNotEmpty() }
            val cleanSource = raw.sourceDeviceId?.trim()?.takeIf { it.isNotEmpty() }?.take(128) ?: device.id
            normalized += SyncTodoItem(
                id = id,
                title = cleanTitle.ifEmpty { raw.title.trim().take(MAX_TITLE_CHARS) },
                notes = cleanNotes,
                status = status,
                dueAtMs = raw.dueAtMs,
                remindAtMs = raw.remindAtMs,
                priority = raw.priority?.coerceIn(0, 9),
                sourceDeviceId = cleanSource,
                updatedAtMs = raw.updatedAtMs,
                deletedAtMs = raw.deletedAtMs,
            )
        }

        return synchronized(lock) {
            val commitMs = maxOf(clockMs(), lastCommitMs + 1)
            val updated = LinkedHashMap(itemsById)
            var mergedCount = 0
            for (candidate in normalized) {
                val existing = updated[candidate.id]?.item
                if (existing == null || shouldReplace(existing, candidate)) {
                    updated[candidate.id] = StoredTodo(candidate, commitMs)
                    mergedCount++
                }
            }
            if (mergedCount > 0) {
                pruneOverflow(updated)
                persistLocked(StoredState(commitMs, updated.values.toList()))
                itemsById = updated
                lastCommitMs = commitMs
            }
            BatchOutcome.Merged(
                TodoBatchResponseDto(
                    items = itemsById.values.map { it.item }.sortedByDescending { it.effectiveModifiedAtMs() },
                    mergedCount = mergedCount,
                    serverTimeMs = lastCommitMs,
                ),
            )
        }
    }

    private fun shouldReplace(existing: SyncTodoItem, incoming: SyncTodoItem): Boolean {
        val existingTs = existing.effectiveModifiedAtMs()
        val incomingTs = incoming.effectiveModifiedAtMs()
        if (incomingTs > existingTs) return true
        if (incomingTs < existingTs) return false
        // Tie-breaker: deletion beats active edit at identical timestamp to prevent zombie resurrection.
        return existing.deletedAtMs == null && incoming.deletedAtMs != null
    }

    private fun SyncTodoItem.effectiveModifiedAtMs(): Long = maxOf(updatedAtMs, deletedAtMs ?: 0L)

    private fun pruneOverflow(items: MutableMap<String, StoredTodo>) {
        if (items.size <= maxItems) return
        // Drop oldest tombstones first, then oldest completed/archived items, then oldest items.
        val overflow = items.size - maxItems
        val victims = items.values.map { it.item }
            .sortedWith(
                compareBy<SyncTodoItem>(
                    { if (it.deletedAtMs != null) 0 else if (it.status != "open") 1 else 2 },
                    { it.effectiveModifiedAtMs() },
                )
            )
            .take(overflow)
        victims.forEach { items.remove(it.id) }
    }

    private fun loadFromDisk() {
        if (!storageFile.exists()) return
        runCatching {
            val text = storageFile.readText()
            val loaded = runCatching { json.decodeFromString<StoredState>(text) }.getOrElse {
                // Re-emit legacy rows once so clients can recover edits missed by the old cursor.
                val migrationMs = clockMs() + 1
                StoredState(migrationMs, json.decodeFromString<List<SyncTodoItem>>(text).map { StoredTodo(it, migrationMs) })
                    .also { migrated -> runCatching { persistLocked(migrated) } }
            }
            itemsById = loaded.items.associateByTo(LinkedHashMap()) { it.item.id }
            lastCommitMs = loaded.lastCommitMs
        }
    }

    private fun persistLocked(state: StoredState) {
        storageFile.parentFile?.mkdirs()
        val tmp = File(storageFile.parentFile, "${storageFile.name}.tmp")
        tmp.writeText(json.encodeToString(state))
        EnvelopeCredentialVault.setOwnerOnlyPermissions(tmp)
        Files.move(tmp.toPath(), storageFile.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        EnvelopeCredentialVault.setOwnerOnlyPermissions(storageFile)
    }

    companion object {
        const val MAX_BATCH_BYTES: Int = 256 * 1024
        const val MAX_BATCH_ITEMS: Int = 200
        const val MAX_STORED_ITEMS: Int = 500
        const val MAX_ID_CHARS: Int = 128
        const val MAX_TITLE_CHARS: Int = 200
        const val MAX_NOTES_CHARS: Int = 2000

        val ALLOWED_STATUSES: Set<String> = setOf("open", "done", "archived")
    }
}

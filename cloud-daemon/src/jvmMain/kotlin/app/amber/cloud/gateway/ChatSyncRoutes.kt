package app.amber.cloud.gateway

import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.security.CredentialRedactor
import io.ktor.server.application.Application
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions

@Serializable
internal data class ChatSyncMessageUploadDto(
    val clientMessageId: String,
    val conversationKey: String,
    val botId: String? = null,
    val role: String,
    val text: String,
    val attachmentPlaceholders: List<String> = emptyList(),
    val toolSummary: String? = null,
    val createdAtMs: Long,
    val originDeviceName: String? = null,
    val scope: String? = null,
    val messageKind: String? = null,
    val deliveryId: String? = null,
) {
    fun rejection(): String? = when {
        scope != null && scope != "chat" -> "invalid_scope"
        messageKind != null && messageKind !in setOf("user_direct", "final") -> "invalid_message_kind"
        deliveryId != null && (deliveryId.isBlank() || deliveryId.length > 128 || deliveryId.any(Char::isISOControl)) -> "invalid_delivery_id"
        clientMessageId.isBlank() || clientMessageId.length > 128 || clientMessageId.any { it.isISOControl() } ||
            CredentialRedactor.redact(clientMessageId) != clientMessageId -> "invalid_id"
        conversationKey == "primary" && botId != null -> "invalid_conversation"
        conversationKey != "primary" && (!CloudMemoryStore.isBotAgent(conversationKey) ||
            botId != null && conversationKey != "bot:$botId") -> "invalid_conversation"
        (originDeviceName?.length ?: 0) > 48 -> "invalid_device_name"
        createdAtMs !in 1..253_402_214_400_000L -> "invalid_created_at"
        role != "user" && role != "assistant" -> "invalid_role"
        attachmentPlaceholders.size > 8 || attachmentPlaceholders.any { it.length > 120 } -> "invalid_attachments"
        (toolSummary?.length ?: 0) > 240 -> "invalid_summary"
        text.isBlank() && attachmentPlaceholders.none { it.isNotBlank() } && toolSummary.isNullOrBlank() -> "empty_message"
        (attachmentPlaceholders + listOfNotNull(text, toolSummary, originDeviceName)).any {
            it.contains(";base64,", ignoreCase = true) || '\u0000' in it
        } -> "invalid_text"
        else -> null
    }
}

@Serializable private data class Upload(val messages: List<ChatSyncMessageUploadDto>)
@Serializable internal data class ChatResult(val clientMessageId: String, val seq: Long, val status: String, val reason: String? = null)
@Serializable internal data class ChatReceipt(val accepted: Int, val deduplicated: Int, val latestSeq: Long, val results: List<ChatResult>)
@Serializable internal data class ChatPage(val items: List<ChatSyncMessageDto>, val nextSeq: Long, val latestSeq: Long, val hasMore: Boolean)
@Serializable internal data class ChatSyncMessageDto(
    val seq: Long, val originDeviceId: String, val originDeviceName: String, val originPlatform: String,
    val clientMessageId: String, val conversationKey: String, val botId: String?, val role: String,
    val text: String, val attachmentPlaceholders: List<String>, val toolSummary: String?,
    val createdAtMs: Long, val serverReceivedAtMs: Long,
    val deliveryId: String? = null,
)

internal class ChatSyncStore(dir: File) : AutoCloseable {
    private val db: SQLiteConnection

    init {
        dir.mkdirs()
        val path = File(dir, "chat-sync.db").toPath()
        val mode = PosixFilePermissions.fromString("rw-------")
        if (Files.notExists(path)) Files.createFile(path, PosixFilePermissions.asFileAttribute(mode))
        Files.setPosixFilePermissions(path, mode)
        db = BundledSQLiteDriver().open(path.toString())
        db.execSQL("PRAGMA busy_timeout = 5000")
        db.execSQL("PRAGMA journal_mode = WAL")
        db.execSQL("""CREATE TABLE IF NOT EXISTS messages(
            seq INTEGER PRIMARY KEY AUTOINCREMENT, origin TEXT NOT NULL, client_id TEXT NOT NULL,
            payload TEXT NOT NULL, UNIQUE(origin, client_id))""")
    }

    private fun latest() = db.prepare("SELECT COALESCE(MAX(seq),0) FROM messages").use {
        it.step()
        it.getLong(0)
    }

    @Synchronized
    fun upload(device: PairedDevice, messages: List<ChatSyncMessageUploadDto>): ChatReceipt {
        db.execSQL("BEGIN IMMEDIATE")
        try {
            val results = messages.map { m ->
                val reason = m.rejection()
                if (reason != null) return@map ChatResult(m.clientMessageId, 0, "rejected", reason)
                db.prepare("SELECT seq FROM messages WHERE origin=? AND client_id=?").use {
                    it.bindText(1, device.id)
                    it.bindText(2, m.clientMessageId)
                    if (it.step()) return@map ChatResult(m.clientMessageId, it.getLong(0), "deduplicated")
                }
                fun scrub(value: String, limit: Int) =
                    CredentialRedactor.redact(value).take(limit).dropLastWhile { it.isHighSurrogate() }
                val item = ChatSyncMessageDto(
                    0, device.id, CloudMemoryStore.deviceName(m.originDeviceName, device.name), device.platform,
                    m.clientMessageId, m.conversationKey, m.conversationKey.substringAfter("bot:", "").ifBlank { null },
                    m.role, scrub(m.text, 32768),
                    m.attachmentPlaceholders.map { scrub(it, 120) }, m.toolSummary?.let { scrub(it, 240) },
                    m.createdAtMs, System.currentTimeMillis(), m.deliveryId,
                )
                db.prepare("INSERT INTO messages(origin, client_id, payload) VALUES(?,?,?)").use {
                    it.bindText(1, device.id)
                    it.bindText(2, m.clientMessageId)
                    it.bindText(3, gatewayJson.encodeToString(item))
                    it.step()
                }
                ChatResult(m.clientMessageId, latest(), "accepted")
            }
            val receipt = ChatReceipt(results.count { it.status == "accepted" }, results.count { it.status == "deduplicated" }, latest(), results)
            db.execSQL("COMMIT")
            DeliveryCounts.add("sync_export", receipt.accepted.toLong())
            return receipt
        } catch (e: Throwable) {
            db.execSQL("ROLLBACK")
            throw e
        }
    }

    @Synchronized
    fun page(after: Long, limit: Int): ChatPage {
        val latest = latest()
        // A restored or recreated database may have an earlier sequence space.
        val cursor = if (after > latest) 0L else after
        val items = db.prepare("SELECT seq,payload FROM messages WHERE seq>? ORDER BY seq LIMIT ?").use {
            it.bindLong(1, cursor)
            it.bindLong(2, limit.toLong())
            buildList {
                while (it.step()) add(gatewayJson.decodeFromString<ChatSyncMessageDto>(it.getText(1)).copy(seq = it.getLong(0)))
            }
        }
        val next = items.lastOrNull()?.seq ?: cursor
        return ChatPage(items, next, latest, next < latest)
    }

    override fun close() = db.close()
}

internal fun CloudGatewayState.publishSync(type: String, source: PairedDevice, payload: JsonObject) {
    eventBus.publish(type, payload)
    deviceEventBus.publish(type, source, payload = payload)
}

internal fun Application.configureChatSyncRoutes(state: CloudGatewayState) {
    routing {
        post("/v2/sync/messages") {
            val device = call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@post
            val raw = call.readBoundedGatewayUtf8(256 * 1024, "invalid_batch", "batch_too_large") ?: return@post
            val messages = try {
                gatewayJson.decodeFromString<Upload>(raw).messages
            } catch (_: IllegalArgumentException) {
                return@post call.respondGatewayError(400, "invalid_batch")
            }
            if (messages.size > 50) return@post call.respondGatewayError(400, "too_many_messages")
            val receipt = state.chatSyncStore.upload(device, messages)
            messages.indices.filter { receipt.results[it].status == "accepted" }
                .map { messages[it].conversationKey }.distinct().forEach { key ->
                    state.publishSync("chat.sync", device, buildJsonObject {
                        put("latestSeq", receipt.latestSeq)
                        put("originDeviceId", device.id)
                        put("conversationKey", key)
                    })
                }
            call.respondGatewayJson(ChatReceipt.serializer(), receipt)
        }
        get("/v2/sync/messages") {
            call.authenticateGatewayDevice(state, corruptedMessage = "device_registry_unavailable") ?: return@get
            val after = call.parseNonNegativeLongQuery("afterSeq", blankAsDefault = false) ?: return@get
            val limit = (call.request.queryParameters["limit"] ?: "200").toIntOrNull()?.takeIf { it in 1..200 }
                ?: return@get call.respondGatewayError(400, "invalid_limit")
            call.respondGatewayJson(ChatPage.serializer(), state.chatSyncStore.page(after, limit))
        }
    }
}

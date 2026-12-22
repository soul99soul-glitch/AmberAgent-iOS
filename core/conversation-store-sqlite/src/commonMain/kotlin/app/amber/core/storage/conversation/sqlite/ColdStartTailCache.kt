package app.amber.core.storage.conversation.sqlite

import app.amber.ai.core.MessageRole
import app.amber.ai.core.TokenUsage
import app.amber.ai.ui.ToolApprovalState
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessageAnnotation
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.ConversationSummary
import app.amber.core.storage.conversation.readBytesOrNull
import app.amber.core.storage.conversation.sha256Hex
import app.amber.core.storage.conversation.writeBytesDurably
import kotlinx.datetime.LocalDateTime
import kotlinx.datetime.number
import kotlinx.serialization.json.JsonObject
import kotlin.time.Instant
import kotlin.uuid.Uuid

/**
 * Snapshot persisted in `{baseDir}/cold-start-tail-v1.bin` for instant cold-start rendering
 * without opening SQLite connections, running PRAGMAs, or scanning all conversation summaries.
 */
data class ColdStartTailSnapshot(
    val window: ConversationWindow,
    val summary: ConversationSummary,
    val branchIdentifier: String,
    val dbNextSeq: Long,
    val lastNodeId: String?,
    val lastNodeContentHash: String?,
)

/**
 * Lightweight zero-JSON-decode SQLite stamp used during background reconciliation to verify
 * whether a [ColdStartTailSnapshot] is still authoritative.
 */
data class ColdStartValidationStamp(
    val conversationId: Uuid,
    val title: String,
    val updateAtMillis: Long,
    val isPinned: Boolean,
    val memoryMode: ConversationMemoryMode,
    val messageCount: Int,
    val nextSeq: Long,
    val hasImageGenerationTool: Boolean,
    val lastNodeId: String?,
    val lastNodeContentHash: String?,
) {
    fun matches(snapshot: ColdStartTailSnapshot): Boolean {
        val summary = snapshot.summary
        return conversationId == summary.id
            && title == summary.title
            && updateAtMillis == summary.updateAt.toEpochMilliseconds()
            && isPinned == summary.isPinned
            && memoryMode == summary.memoryMode
            && messageCount == summary.messageCount
            && nextSeq == snapshot.dbNextSeq
            && hasImageGenerationTool == summary.hasImageGenerationTool
            && lastNodeId == snapshot.lastNodeId
            && lastNodeContentHash == snapshot.lastNodeContentHash
    }
}

/**
 * Compact lossless binary codec + atomic file owner for `{baseDir}/cold-start-tail-v1.bin`.
 *
 * Wire layout:
 * - Magic: 4 bytes `"AMBT"`
 * - Version: int32 (`1`)
 * - SHA-256 hex digest of payload: 64 ASCII bytes
 * - Payload length: int32
 * - Payload bytes:
 *   - First 16 bytes are the conversation [Uuid] (MSB + LSB) so [peekConversationId] can
 *     check ownership in O(1) without decoding the full payload.
 *   - Followed by summary fields, conversation header, window metadata, and tail [MessageNode]s.
 *
 * Any truncation, checksum mismatch, unknown tag, or trailing bytes returns `null` and deletes
 * the corrupted file so callers fall back cleanly to SQLite.
 */
internal object ColdStartTailCache {
    const val FILENAME = "cold-start-tail-v1.bin"
    const val DEFAULT_TAIL_LIMIT = 24

    private const val MAGIC_0: Byte = 'A'.code.toByte()
    private const val MAGIC_1: Byte = 'M'.code.toByte()
    private const val MAGIC_2: Byte = 'B'.code.toByte()
    private const val MAGIC_3: Byte = 'T'.code.toByte()
    private const val FORMAT_VERSION: Int = 1
    private const val SHA256_HEX_LEN: Int = 64
    private const val HEADER_BYTES: Int = 4 + 4 + SHA256_HEX_LEN + 4
    private const val MAX_PAYLOAD_BYTES: Int = 32 * 1024 * 1024

    private const val PART_TEXT: Byte = 1
    private const val PART_IMAGE: Byte = 2
    private const val PART_VIDEO: Byte = 3
    private const val PART_AUDIO: Byte = 4
    private const val PART_DOCUMENT: Byte = 5
    private const val PART_MINI_APP: Byte = 6
    private const val PART_REASONING: Byte = 7
    private const val PART_TOOL: Byte = 8

    private const val APPROVAL_AUTO: Byte = 0
    private const val APPROVAL_PENDING: Byte = 1
    private const val APPROVAL_APPROVED: Byte = 2
    private const val APPROVAL_DENIED: Byte = 3
    private const val APPROVAL_ANSWERED: Byte = 4

    private const val ANNOTATION_URL_CITATION: Byte = 1

    fun read(file: ConversationFile): ColdStartTailSnapshot? {
        val bytes = file.readBytesOrNull() ?: return null
        val decoded = runCatching { decode(bytes) }.getOrNull()
        if (decoded == null) {
            runCatching { file.delete() }
        }
        return decoded
    }

    fun write(file: ConversationFile, snapshot: ColdStartTailSnapshot) {
        val encoded = encode(snapshot)
        file.writeBytesDurably(encoded)
    }

    fun delete(file: ConversationFile) {
        runCatching { file.delete() }
    }

    fun peekConversationId(file: ConversationFile): String? {
        val bytes = file.readBytesOrNull() ?: return null
        if (bytes.size < HEADER_BYTES + 16) return null
        if (bytes[0] != MAGIC_0 || bytes[1] != MAGIC_1 || bytes[2] != MAGIC_2 || bytes[3] != MAGIC_3) {
            return null
        }
        val reader = BinReader(bytes)
        reader.pos = 4
        if (reader.readInt() != FORMAT_VERSION) return null
        reader.pos = HEADER_BYTES
        return runCatching { reader.readUuid().toString().lowercase() }.getOrNull()
    }

    internal fun encode(snapshot: ColdStartTailSnapshot): ByteArray {
        val payloadWriter = BinWriter(initialCapacity = 8192)
        writePayload(payloadWriter, snapshot)
        val payload = payloadWriter.toByteArray()
        val digestAscii = sha256Hex(payload).encodeToByteArray()
        require(digestAscii.size == SHA256_HEX_LEN) { "Unexpected SHA-256 hex length: ${digestAscii.size}" }

        val out = BinWriter(initialCapacity = HEADER_BYTES + payload.size)
        out.writeByte(MAGIC_0)
        out.writeByte(MAGIC_1)
        out.writeByte(MAGIC_2)
        out.writeByte(MAGIC_3)
        out.writeInt(FORMAT_VERSION)
        out.writeRawBytes(digestAscii)
        out.writeInt(payload.size)
        out.writeRawBytes(payload)
        return out.toByteArray()
    }

    internal fun decode(bytes: ByteArray): ColdStartTailSnapshot? {
        if (bytes.size < HEADER_BYTES) return null
        if (bytes[0] != MAGIC_0 || bytes[1] != MAGIC_1 || bytes[2] != MAGIC_2 || bytes[3] != MAGIC_3) {
            return null
        }
        val headerReader = BinReader(bytes)
        headerReader.pos = 4
        if (headerReader.readInt() != FORMAT_VERSION) return null
        val expectedDigest = headerReader.readAsciiString(SHA256_HEX_LEN)
        val payloadLen = headerReader.readInt()
        if (payloadLen < 16 || payloadLen > MAX_PAYLOAD_BYTES) return null
        if (HEADER_BYTES + payloadLen != bytes.size) return null

        val payload = bytes.copyOfRange(HEADER_BYTES, bytes.size)
        if (sha256Hex(payload) != expectedDigest) return null

        val reader = BinReader(payload)
        val snapshot = readPayload(reader)
        if (reader.pos != payload.size) return null
        return snapshot
    }

    private fun writePayload(w: BinWriter, snapshot: ColdStartTailSnapshot) {
        val window = snapshot.window
        val conv = window.conversation
        val summary = snapshot.summary

        // First 16 bytes: conversation UUID (also used by peekConversationId).
        w.writeUuid(conv.id)
        w.writeUuid(conv.assistantId)
        w.writeString(conv.title)
        w.writeStringList(conv.chatSuggestions)
        w.writeBoolean(conv.isPinned)
        w.writeBoolean(conv.autoApproveToolCalls)
        w.writeByte(encodeMemoryMode(conv.memoryMode))
        w.writeInstant(conv.createAt)
        w.writeInstant(conv.updateAt)

        // Window + summary + validation stamp fields.
        w.writeLong(window.windowStartSeq)
        w.writeBoolean(window.hasOlder)
        w.writeInt(window.totalNodeCount)
        w.writeBoolean(window.isExecutionLine)
        w.writeInt(summary.messageCount)
        w.writeBoolean(summary.hasImageGenerationTool)
        w.writeString(snapshot.branchIdentifier)
        w.writeLong(snapshot.dbNextSeq)
        w.writeNullableString(snapshot.lastNodeId)
        w.writeNullableString(snapshot.lastNodeContentHash)

        // Tail message nodes.
        w.writeInt(conv.messageNodes.size)
        for (node in conv.messageNodes) {
            writeMessageNode(w, node)
        }
    }

    private fun readPayload(r: BinReader): ColdStartTailSnapshot {
        val convId = r.readUuid()
        val assistantId = r.readUuid()
        val title = r.readString()
        val chatSuggestions = r.readStringList()
        val isPinned = r.readBoolean()
        val autoApproveToolCalls = r.readBoolean()
        val memoryMode = decodeMemoryMode(r.readByte())
        val createAt = r.readInstant()
        val updateAt = r.readInstant()

        val windowStartSeq = r.readLong()
        val hasOlder = r.readBoolean()
        val totalNodeCount = r.readInt()
        val isExecutionLine = r.readBoolean()
        val summaryMessageCount = r.readInt()
        val hasImageGenerationTool = r.readBoolean()
        val branchIdentifier = r.readString()
        val dbNextSeq = r.readLong()
        val lastNodeId = r.readNullableString()
        val lastNodeContentHash = r.readNullableString()

        val nodeCount = r.readCount()
        val nodes = ArrayList<MessageNode>(nodeCount)
        repeat(nodeCount) {
            nodes += readMessageNode(r)
        }

        val conversation = Conversation(
            id = convId,
            assistantId = assistantId,
            title = title,
            messageNodes = nodes,
            chatSuggestions = chatSuggestions,
            isPinned = isPinned,
            autoApproveToolCalls = autoApproveToolCalls,
            memoryMode = memoryMode,
            createAt = createAt,
            updateAt = updateAt,
            newConversation = false,
        )
        val window = ConversationWindow(
            conversation = conversation,
            windowStartSeq = windowStartSeq,
            hasOlder = hasOlder,
            totalNodeCount = totalNodeCount,
            isExecutionLine = isExecutionLine,
        )
        val summary = ConversationSummary(
            id = convId,
            title = title,
            assistantId = assistantId,
            createAt = createAt,
            updateAt = updateAt,
            isPinned = isPinned,
            messageCount = summaryMessageCount,
            memoryMode = memoryMode,
            hasImageGenerationTool = hasImageGenerationTool,
        )
        return ColdStartTailSnapshot(
            window = window,
            summary = summary,
            branchIdentifier = branchIdentifier,
            dbNextSeq = dbNextSeq,
            lastNodeId = lastNodeId,
            lastNodeContentHash = lastNodeContentHash,
        )
    }

    private fun writeMessageNode(w: BinWriter, node: MessageNode) {
        w.writeUuid(node.id)
        w.writeInt(node.selectIndex)
        w.writeInt(node.messages.size)
        for (message in node.messages) {
            writeMessage(w, message)
        }
    }

    private fun readMessageNode(r: BinReader): MessageNode {
        val id = r.readUuid()
        val selectIndex = r.readInt()
        val msgCount = r.readCount()
        val messages = ArrayList<UIMessage>(msgCount)
        repeat(msgCount) {
            messages += readMessage(r)
        }
        return MessageNode(
            id = id,
            messages = messages,
            selectIndex = selectIndex,
        )
    }

    private fun writeMessage(w: BinWriter, msg: UIMessage) {
        w.writeUuid(msg.id)
        w.writeByte(encodeRole(msg.role))
        w.writeLocalDateTime(msg.createdAt)
        w.writeNullableLocalDateTime(msg.finishedAt)
        w.writeNullableUuid(msg.modelId)
        writeNullableTokenUsage(w, msg.usage)
        w.writeNullableString(msg.translation)

        w.writeInt(msg.annotations.size)
        for (annotation in msg.annotations) {
            writeAnnotation(w, annotation)
        }

        w.writeInt(msg.parts.size)
        for (part in msg.parts) {
            writePart(w, part)
        }
    }

    private fun readMessage(r: BinReader): UIMessage {
        val id = r.readUuid()
        val role = decodeRole(r.readByte())
        val createdAt = r.readLocalDateTime()
        val finishedAt = r.readNullableLocalDateTime()
        val modelId = r.readNullableUuid()
        val usage = readNullableTokenUsage(r)
        val translation = r.readNullableString()

        val annotationCount = r.readCount()
        val annotations = if (annotationCount == 0) {
            emptyList()
        } else {
            ArrayList<UIMessageAnnotation>(annotationCount).apply {
                repeat(annotationCount) { add(readAnnotation(r)) }
            }
        }

        val partCount = r.readCount()
        val parts = ArrayList<UIMessagePart>(partCount)
        repeat(partCount) {
            parts += readPart(r)
        }

        return UIMessage(
            id = id,
            role = role,
            parts = parts,
            annotations = annotations,
            createdAt = createdAt,
            finishedAt = finishedAt,
            modelId = modelId,
            usage = usage,
            translation = translation,
        )
    }

    private fun writePart(w: BinWriter, part: UIMessagePart) {
        when (part) {
            is UIMessagePart.Text -> {
                w.writeByte(PART_TEXT)
                w.writeString(part.text)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Image -> {
                w.writeByte(PART_IMAGE)
                w.writeString(part.url)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Video -> {
                w.writeByte(PART_VIDEO)
                w.writeString(part.url)
                w.writeString(part.mime)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Audio -> {
                w.writeByte(PART_AUDIO)
                w.writeString(part.url)
                w.writeString(part.fileName)
                w.writeString(part.mime)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Document -> {
                w.writeByte(PART_DOCUMENT)
                w.writeString(part.url)
                w.writeString(part.fileName)
                w.writeString(part.mime)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.MiniApp -> {
                w.writeByte(PART_MINI_APP)
                w.writeString(part.appId)
                w.writeString(part.title)
                w.writeString(part.description)
                w.writeNullableString(part.iconEmoji)
                w.writeNullableString(part.category)
                w.writeStringList(part.permissions)
                w.writeNullableString(part.htmlHash)
                w.writeInt(part.version)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Reasoning -> {
                w.writeByte(PART_REASONING)
                w.writeString(part.reasoning)
                w.writeInstant(part.createdAt)
                w.writeNullableInstant(part.finishedAt)
                writeNullableJsonObject(w, part.metadata)
            }
            is UIMessagePart.Tool -> {
                w.writeByte(PART_TOOL)
                w.writeString(part.toolCallId)
                w.writeString(part.toolName)
                w.writeString(part.input)
                writeApprovalState(w, part.approvalState)
                w.writeNullableInt(part.streamIndex)
                writeNullableJsonObject(w, part.metadata)
                w.writeInt(part.output.size)
                for (child in part.output) {
                    writePart(w, child)
                }
            }
        }
    }

    private fun readPart(r: BinReader): UIMessagePart {
        return when (val tag = r.readByte()) {
            PART_TEXT -> {
                val text = r.readString()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Text(text = text, metadata = metadata)
            }
            PART_IMAGE -> {
                val url = r.readString()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Image(url = url, metadata = metadata)
            }
            PART_VIDEO -> {
                val url = r.readString()
                val mime = r.readString()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Video(url = url, mime = mime, metadata = metadata)
            }
            PART_AUDIO -> {
                val url = r.readString()
                val fileName = r.readString()
                val mime = r.readString()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Audio(url = url, fileName = fileName, mime = mime, metadata = metadata)
            }
            PART_DOCUMENT -> {
                val url = r.readString()
                val fileName = r.readString()
                val mime = r.readString()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Document(url = url, fileName = fileName, mime = mime, metadata = metadata)
            }
            PART_MINI_APP -> {
                val appId = r.readString()
                val title = r.readString()
                val description = r.readString()
                val iconEmoji = r.readNullableString()
                val category = r.readNullableString()
                val permissions = r.readStringList()
                val htmlHash = r.readNullableString()
                val version = r.readInt()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.MiniApp(
                    appId = appId,
                    title = title,
                    description = description,
                    iconEmoji = iconEmoji,
                    category = category,
                    permissions = permissions,
                    htmlHash = htmlHash,
                    version = version,
                    metadata = metadata,
                )
            }
            PART_REASONING -> {
                val reasoning = r.readString()
                val createdAt = r.readInstant()
                val finishedAt = r.readNullableInstant()
                val metadata = readNullableJsonObject(r)
                UIMessagePart.Reasoning(
                    reasoning = reasoning,
                    createdAt = createdAt,
                    finishedAt = finishedAt,
                    metadata = metadata,
                )
            }
            PART_TOOL -> {
                val toolCallId = r.readString()
                val toolName = r.readString()
                val input = r.readString()
                val approvalState = readApprovalState(r)
                val streamIndex = r.readNullableInt()
                val metadata = readNullableJsonObject(r)
                val outputCount = r.readCount()
                val output = if (outputCount == 0) {
                    emptyList()
                } else {
                    ArrayList<UIMessagePart>(outputCount).apply {
                        repeat(outputCount) { add(readPart(r)) }
                    }
                }
                UIMessagePart.Tool(
                    toolCallId = toolCallId,
                    toolName = toolName,
                    input = input,
                    output = output,
                    approvalState = approvalState,
                    streamIndex = streamIndex,
                    metadata = metadata,
                )
            }
            else -> throw IllegalArgumentException("Unknown UIMessagePart tag: $tag")
        }
    }

    private fun writeApprovalState(w: BinWriter, state: ToolApprovalState) {
        when (state) {
            ToolApprovalState.Auto -> w.writeByte(APPROVAL_AUTO)
            ToolApprovalState.Pending -> w.writeByte(APPROVAL_PENDING)
            ToolApprovalState.Approved -> w.writeByte(APPROVAL_APPROVED)
            is ToolApprovalState.Denied -> {
                w.writeByte(APPROVAL_DENIED)
                w.writeString(state.reason)
            }
            is ToolApprovalState.Answered -> {
                w.writeByte(APPROVAL_ANSWERED)
                w.writeString(state.answer)
            }
        }
    }

    private fun readApprovalState(r: BinReader): ToolApprovalState = when (val tag = r.readByte()) {
        APPROVAL_AUTO -> ToolApprovalState.Auto
        APPROVAL_PENDING -> ToolApprovalState.Pending
        APPROVAL_APPROVED -> ToolApprovalState.Approved
        APPROVAL_DENIED -> ToolApprovalState.Denied(reason = r.readString())
        APPROVAL_ANSWERED -> ToolApprovalState.Answered(answer = r.readString())
        else -> throw IllegalArgumentException("Unknown ToolApprovalState tag: $tag")
    }

    private fun writeAnnotation(w: BinWriter, annotation: UIMessageAnnotation) {
        when (annotation) {
            is UIMessageAnnotation.UrlCitation -> {
                w.writeByte(ANNOTATION_URL_CITATION)
                w.writeString(annotation.title)
                w.writeString(annotation.url)
            }
        }
    }

    private fun readAnnotation(r: BinReader): UIMessageAnnotation = when (val tag = r.readByte()) {
        ANNOTATION_URL_CITATION -> {
            val title = r.readString()
            val url = r.readString()
            UIMessageAnnotation.UrlCitation(title = title, url = url)
        }
        else -> throw IllegalArgumentException("Unknown UIMessageAnnotation tag: $tag")
    }

    private fun writeNullableTokenUsage(w: BinWriter, usage: TokenUsage?) {
        if (usage == null) {
            w.writeBoolean(false)
            return
        }
        w.writeBoolean(true)
        w.writeInt(usage.promptTokens)
        w.writeInt(usage.completionTokens)
        w.writeInt(usage.cachedTokens)
        w.writeInt(usage.totalTokens)
        w.writeInt(usage.generationDurationMs)
        w.writeInt(usage.cacheCreationTokens)
    }

    private fun readNullableTokenUsage(r: BinReader): TokenUsage? {
        if (!r.readBoolean()) return null
        return TokenUsage(
            promptTokens = r.readInt(),
            completionTokens = r.readInt(),
            cachedTokens = r.readInt(),
            totalTokens = r.readInt(),
            generationDurationMs = r.readInt(),
            cacheCreationTokens = r.readInt(),
        )
    }

    private fun writeNullableJsonObject(w: BinWriter, obj: JsonObject?) {
        if (obj == null) {
            w.writeBoolean(false)
            return
        }
        w.writeBoolean(true)
        w.writeString(JsonInstant.encodeToString(JsonObject.serializer(), obj))
    }

    private fun readNullableJsonObject(r: BinReader): JsonObject? {
        if (!r.readBoolean()) return null
        return JsonInstant.decodeFromString(JsonObject.serializer(), r.readString())
    }

    private fun encodeRole(role: MessageRole): Byte = when (role) {
        MessageRole.SYSTEM -> 0
        MessageRole.USER -> 1
        MessageRole.ASSISTANT -> 2
        MessageRole.TOOL -> 3
    }

    private fun decodeRole(tag: Byte): MessageRole = when (tag.toInt()) {
        0 -> MessageRole.SYSTEM
        1 -> MessageRole.USER
        2 -> MessageRole.ASSISTANT
        3 -> MessageRole.TOOL
        else -> throw IllegalArgumentException("Unknown MessageRole tag: $tag")
    }

    private fun encodeMemoryMode(mode: ConversationMemoryMode): Byte = when (mode) {
        ConversationMemoryMode.ENABLED -> 0
        ConversationMemoryMode.DISABLED -> 1
        ConversationMemoryMode.POLLUTED -> 2
    }

    private fun decodeMemoryMode(tag: Byte): ConversationMemoryMode = when (tag.toInt()) {
        0 -> ConversationMemoryMode.ENABLED
        1 -> ConversationMemoryMode.DISABLED
        2 -> ConversationMemoryMode.POLLUTED
        else -> throw IllegalArgumentException("Unknown ConversationMemoryMode tag: $tag")
    }

    // ---- Zero-allocation-overhead primitive binary writer/reader ----

    private class BinWriter(initialCapacity: Int) {
        private var buf = ByteArray(initialCapacity)
        private var size = 0

        private fun ensure(extra: Int) {
            val needed = size + extra
            if (needed <= buf.size) return
            var nextCap = buf.size.coerceAtLeast(256)
            while (nextCap < needed) {
                nextCap *= 2
            }
            buf = buf.copyOf(nextCap)
        }

        fun writeByte(value: Byte) {
            ensure(1)
            buf[size++] = value
        }

        fun writeBoolean(value: Boolean) {
            writeByte(if (value) 1 else 0)
        }

        fun writeInt(value: Int) {
            ensure(4)
            buf[size++] = (value ushr 24).toByte()
            buf[size++] = (value ushr 16).toByte()
            buf[size++] = (value ushr 8).toByte()
            buf[size++] = value.toByte()
        }

        fun writeNullableInt(value: Int?) {
            if (value == null) {
                writeBoolean(false)
            } else {
                writeBoolean(true)
                writeInt(value)
            }
        }

        fun writeLong(value: Long) {
            ensure(8)
            buf[size++] = (value ushr 56).toByte()
            buf[size++] = (value ushr 48).toByte()
            buf[size++] = (value ushr 40).toByte()
            buf[size++] = (value ushr 32).toByte()
            buf[size++] = (value ushr 24).toByte()
            buf[size++] = (value ushr 16).toByte()
            buf[size++] = (value ushr 8).toByte()
            buf[size++] = value.toByte()
        }

        fun writeRawBytes(bytes: ByteArray) {
            if (bytes.isEmpty()) return
            ensure(bytes.size)
            bytes.copyInto(buf, destinationOffset = size)
            size += bytes.size
        }

        fun writeString(value: String) {
            if (value.isEmpty()) {
                writeInt(0)
                return
            }
            val utf8 = value.encodeToByteArray()
            writeInt(utf8.size)
            writeRawBytes(utf8)
        }

        fun writeNullableString(value: String?) {
            if (value == null) {
                writeInt(-1)
                return
            }
            writeString(value)
        }

        fun writeStringList(list: List<String>) {
            writeInt(list.size)
            for (item in list) {
                writeString(item)
            }
        }

        fun writeUuid(uuid: Uuid) {
            uuid.toLongs { msb, lsb ->
                writeLong(msb)
                writeLong(lsb)
            }
        }

        fun writeNullableUuid(uuid: Uuid?) {
            if (uuid == null) {
                writeBoolean(false)
            } else {
                writeBoolean(true)
                writeUuid(uuid)
            }
        }

        fun writeInstant(instant: Instant) {
            writeLong(instant.epochSeconds)
            writeInt(instant.nanosecondsOfSecond)
        }

        fun writeNullableInstant(instant: Instant?) {
            if (instant == null) {
                writeBoolean(false)
            } else {
                writeBoolean(true)
                writeInstant(instant)
            }
        }

        fun writeLocalDateTime(dt: LocalDateTime) {
            writeInt(dt.year)
            writeByte(dt.month.number.toByte())
            writeByte(dt.day.toByte())
            writeByte(dt.hour.toByte())
            writeByte(dt.minute.toByte())
            writeByte(dt.second.toByte())
            writeInt(dt.nanosecond)
        }

        fun writeNullableLocalDateTime(dt: LocalDateTime?) {
            if (dt == null) {
                writeBoolean(false)
            } else {
                writeBoolean(true)
                writeLocalDateTime(dt)
            }
        }

        fun toByteArray(): ByteArray = buf.copyOf(size)
    }

    private class BinReader(private val buf: ByteArray) {
        var pos: Int = 0

        private fun requireRemaining(n: Int) {
            if (n < 0 || pos + n > buf.size) {
                throw IllegalArgumentException("Unexpected EOF in cold-start cache at $pos (need $n, len ${buf.size})")
            }
        }

        fun readByte(): Byte {
            requireRemaining(1)
            return buf[pos++]
        }

        fun readBoolean(): Boolean = when (val b = readByte().toInt()) {
            0 -> false
            1 -> true
            else -> throw IllegalArgumentException("Invalid boolean byte: $b")
        }

        fun readInt(): Int {
            requireRemaining(4)
            val v = ((buf[pos].toInt() and 0xFF) shl 24) or
                ((buf[pos + 1].toInt() and 0xFF) shl 16) or
                ((buf[pos + 2].toInt() and 0xFF) shl 8) or
                (buf[pos + 3].toInt() and 0xFF)
            pos += 4
            return v
        }

        fun readCount(): Int {
            val count = readInt()
            if (count < 0 || count > 100_000) {
                throw IllegalArgumentException("Invalid collection count: $count")
            }
            return count
        }

        fun readNullableInt(): Int? = if (readBoolean()) readInt() else null

        fun readLong(): Long {
            requireRemaining(8)
            val v = ((buf[pos].toLong() and 0xFFL) shl 56) or
                ((buf[pos + 1].toLong() and 0xFFL) shl 48) or
                ((buf[pos + 2].toLong() and 0xFFL) shl 40) or
                ((buf[pos + 3].toLong() and 0xFFL) shl 32) or
                ((buf[pos + 4].toLong() and 0xFFL) shl 24) or
                ((buf[pos + 5].toLong() and 0xFFL) shl 16) or
                ((buf[pos + 6].toLong() and 0xFFL) shl 8) or
                (buf[pos + 7].toLong() and 0xFFL)
            pos += 8
            return v
        }

        fun readAsciiString(len: Int): String {
            requireRemaining(len)
            val str = buf.decodeToString(startIndex = pos, endIndex = pos + len)
            pos += len
            return str
        }

        fun readString(): String {
            val len = readInt()
            if (len == 0) return ""
            if (len < 0) throw IllegalArgumentException("Negative string length: $len")
            requireRemaining(len)
            val str = buf.decodeToString(startIndex = pos, endIndex = pos + len)
            pos += len
            return str
        }

        fun readNullableString(): String? {
            val len = readInt()
            if (len == -1) return null
            if (len == 0) return ""
            if (len < -1) throw IllegalArgumentException("Invalid nullable string length: $len")
            requireRemaining(len)
            val str = buf.decodeToString(startIndex = pos, endIndex = pos + len)
            pos += len
            return str
        }

        fun readStringList(): List<String> {
            val count = readCount()
            if (count == 0) return emptyList()
            val out = ArrayList<String>(count)
            repeat(count) { out += readString() }
            return out
        }

        fun readUuid(): Uuid {
            val msb = readLong()
            val lsb = readLong()
            return Uuid.fromLongs(msb, lsb)
        }

        fun readNullableUuid(): Uuid? = if (readBoolean()) readUuid() else null

        fun readInstant(): Instant {
            val sec = readLong()
            val nano = readInt()
            return Instant.fromEpochSeconds(sec, nano)
        }

        fun readNullableInstant(): Instant? = if (readBoolean()) readInstant() else null

        fun readLocalDateTime(): LocalDateTime {
            val year = readInt()
            val month = readByte().toInt() and 0xFF
            val day = readByte().toInt() and 0xFF
            val hour = readByte().toInt() and 0xFF
            val minute = readByte().toInt() and 0xFF
            val second = readByte().toInt() and 0xFF
            val nano = readInt()
            return LocalDateTime(
                year = year,
                month = month,
                day = day,
                hour = hour,
                minute = minute,
                second = second,
                nanosecond = nano,
            )
        }

        fun readNullableLocalDateTime(): LocalDateTime? = if (readBoolean()) readLocalDateTime() else null
    }
}

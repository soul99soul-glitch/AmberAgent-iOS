@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class)

package desktop

import app.amber.ai.core.MessageRole
import app.amber.ai.core.Tool
import app.amber.ai.provider.Model
import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.ui.ToolApprovalState
import app.amber.ai.provider.openai.OpenAIKmpProvider
import app.amber.ai.provider.claude.ClaudeKmpProvider
import app.amber.ai.ui.MEDIA_METADATA_DURATION_SECONDS_KEY
import app.amber.ai.ui.MEDIA_METADATA_FILE_NAME_KEY
import app.amber.ai.ui.MEDIA_METADATA_FILE_SIZE_BYTES_KEY
import app.amber.ai.ui.MEDIA_METADATA_THUMBNAIL_PATH_KEY
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.ai.ui.mediaDurationSeconds
import app.amber.ai.ui.mediaFileSizeBytes
import app.amber.ai.ui.mediaThumbnailPath
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.ai.generative.GenUiNativeBridge
import app.amber.core.ai.generative.GenUiNativeContract
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.model.toMessageNode
import app.amber.core.storage.conversation.BLOB_URL_SCHEME
import app.amber.core.storage.conversation.ConversationBlobCodec
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.sqlite.SqliteConversationStorage
import kotlin.concurrent.Volatile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlin.time.Clock
import kotlin.time.Instant
import kotlin.uuid.Uuid

private val desktopJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

@Serializable
internal data class DesktopMessageImage(
    val url: String,
    val name: String? = null,
    val title: String? = null,
    val sourceURL: String? = null,
)

@Serializable
internal data class DesktopVideoMedia(
    val url: String,
    val title: String? = null,
    val posterURL: String? = null,
    val sourceURL: String? = null,
    val mimeType: String? = null,
    val fileSizeBytes: Long? = null,
    val durationSeconds: Double? = null,
)

@Serializable
internal data class DesktopAudioMedia(
    val url: String,
    val fileName: String = "",
    val title: String? = null,
    val mimeType: String? = null,
    val fileSizeBytes: Long? = null,
    val durationSeconds: Double? = null,
)

@Serializable
internal data class DesktopMessageContentPart(
    val kind: String,
    val text: String? = null,
    val image: DesktopMessageImage? = null,
    val video: DesktopVideoMedia? = null,
    val audio: DesktopAudioMedia? = null,
    val tool: DesktopToolCall? = null,
    val genUiSurfaceJSON: String? = null,
    val genUiEventJSON: String? = null,
)

private fun JsonObject?.metadataString(key: String): String? =
    this?.get(key)?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }

private fun JsonObject?.metadataRawJson(key: String): String? {
    val element = this?.get(key) ?: return null
    return if (element is JsonPrimitive && element.isString) {
        element.content.takeIf { it.isNotBlank() }
    } else {
        element.toString().takeIf { it.isNotBlank() }
    }
}

private fun JsonObject?.searchMetadataImages(): List<DesktopMessageImage> {
    val raw = metadataString("app.amber.media.images") ?: return emptyList()
    val array = runCatching { desktopJson.parseToJsonElement(raw) as? JsonArray }.getOrNull() ?: return emptyList()
    return array.mapNotNull { item ->
        val obj = item as? JsonObject ?: return@mapNotNull null
        val url = obj.metadataString("url") ?: return@mapNotNull null
        DesktopMessageImage(
            url = url,
            name = obj.metadataString("name") ?: obj.metadataString("alt"),
            title = obj.metadataString("title") ?: obj.metadataString("alt"),
            sourceURL = obj.metadataString("sourceURL"),
        )
    }
}

private fun UIMessagePart.Image.toDesktopImage(): DesktopMessageImage = DesktopMessageImage(
    url = url,
    name = metadata.metadataString("fileName"),
    title = metadata.metadataString("app.amber.media.title"),
    sourceURL = metadata.metadataString("app.amber.media.sourceURL"),
)

private fun UIMessagePart.Video.toDesktopVideo(): DesktopVideoMedia = DesktopVideoMedia(
    url = url,
    title = metadata.metadataString("app.amber.media.title") ?: metadata.metadataString(MEDIA_METADATA_FILE_NAME_KEY),
    posterURL = metadata.mediaThumbnailPath(),
    sourceURL = metadata.metadataString("app.amber.media.sourceURL"),
    mimeType = mime.takeIf { it.isNotBlank() },
    fileSizeBytes = metadata.mediaFileSizeBytes(),
    durationSeconds = metadata.mediaDurationSeconds(),
)

private fun UIMessagePart.Audio.toDesktopAudio(): DesktopAudioMedia = DesktopAudioMedia(
    url = url,
    fileName = fileName,
    title = metadata.metadataString("app.amber.media.title") ?: fileName.takeIf { it.isNotBlank() },
    mimeType = mime.takeIf { it.isNotBlank() },
    fileSizeBytes = metadata.mediaFileSizeBytes(),
    durationSeconds = metadata.mediaDurationSeconds(),
)

/** Display-only view of a tool call; the canonical part stays in `canonicalJSON`. */
@Serializable
internal data class DesktopToolCall(
    val id: String,
    val name: String,
    val input: String = "",
    val output: String = "",
    val status: String = "complete",
    val images: List<DesktopMessageImage> = emptyList(),
    val videos: List<DesktopVideoMedia> = emptyList(),
    val audios: List<DesktopAudioMedia> = emptyList(),
    val genUiSurfaceJSON: String? = null,
) {
    companion object {
        private const val INPUT_LIMIT = 4_000
        private const val OUTPUT_LIMIT = 8_000

        fun from(part: UIMessagePart.Tool): DesktopToolCall {
            val output = part.output.joinToString("\n") { result ->
                when (result) {
                    is UIMessagePart.Text -> result.text
                    is UIMessagePart.Image -> "[图片]"
                    else -> "[附件]"
                }
            }
            val images = buildList {
                for (result in part.output) {
                    when (result) {
                        is UIMessagePart.Image -> add(result.toDesktopImage())
                        is UIMessagePart.Text -> addAll(result.metadata.searchMetadataImages())
                        else -> Unit
                    }
                }
            }
            val genUiSurfaceJSON = part.output.filterIsInstance<UIMessagePart.Text>()
                .firstNotNullOfOrNull { it.metadata.metadataRawJson(GenUiNativeContract.SURFACE_METADATA_KEY) }
            val videos = part.output.filterIsInstance<UIMessagePart.Video>().map(UIMessagePart.Video::toDesktopVideo)
            val audios = part.output.filterIsInstance<UIMessagePart.Audio>().map(UIMessagePart.Audio::toDesktopAudio)
            val status = when {
                part.approvalState is ToolApprovalState.Denied -> "denied"
                part.isPending -> "pending"
                part.isExecuted -> "complete"
                else -> "running"
            }
            return DesktopToolCall(
                id = part.toolCallId,
                name = part.toolName,
                input = part.input.clipped(INPUT_LIMIT),
                output = output.clipped(OUTPUT_LIMIT),
                status = status,
                images = images,
                videos = videos,
                audios = audios,
                genUiSurfaceJSON = genUiSurfaceJSON,
            )
        }

        private fun String.clipped(limit: Int): String = if (length <= limit) this else take(limit) + "\n…"
    }
}

@Serializable
internal data class DesktopMessage(
    val id: String,
    val role: String,
    val text: String = "",
    val reasoning: String = "",
    val state: String = "complete",
    val canonicalJSON: String? = null,
    val unsupportedPartCount: Int = 0,
    val nodeID: String? = null,
    val variantIDs: List<String> = emptyList(),
    val discardedCandidateID: String? = null,
    val editableTextPartIndex: Int? = null,
    val editableText: String? = null,
    val estimatedTokens: Int? = null,
    val images: List<DesktopMessageImage> = emptyList(),
    val videos: List<DesktopVideoMedia> = emptyList(),
    val audios: List<DesktopAudioMedia> = emptyList(),
    val tools: List<DesktopToolCall> = emptyList(),
    val parts: List<DesktopMessageContentPart> = emptyList(),
) {
    fun toMessage(existing: UIMessage? = null): UIMessage {
        require(state in setOf("complete", "streaming", "cancelled", "failed")) { "Unknown message state: $state" }
        val messageRole = when (role) {
            "user" -> MessageRole.USER
            "assistant" -> MessageRole.ASSISTANT
            "system" -> MessageRole.SYSTEM
            "tool" -> MessageRole.TOOL
            else -> error("Unknown message role: $role")
        }
        val source = canonicalJSON?.let { JsonInstant.decodeFromString<UIMessage>(it) } ?: existing
        val message = if (source == null) {
            UIMessage(
                id = Uuid.parse(id), role = messageRole,
                parts = if (parts.isNotEmpty()) {
                    parts.mapNotNull { part ->
                        when (part.kind) {
                            "reasoning" -> part.text?.takeIf { it.isNotEmpty() }?.let { UIMessagePart.Reasoning(it) }
                            "text" -> part.text?.let { content ->
                                val metaEntries = linkedMapOf<String, kotlinx.serialization.json.JsonElement>()
                                part.genUiSurfaceJSON?.let { raw ->
                                    runCatching { JsonInstant.parseToJsonElement(raw) }.getOrNull()?.let {
                                        metaEntries[GenUiNativeContract.SURFACE_METADATA_KEY] = JsonPrimitive(it.toString())
                                    }
                                }
                                part.genUiEventJSON?.let { raw ->
                                    runCatching { JsonInstant.parseToJsonElement(raw) }.getOrNull()?.let {
                                        metaEntries[GenUiNativeContract.EVENT_METADATA_KEY] = JsonPrimitive(it.toString())
                                    }
                                }
                                UIMessagePart.Text(content, metaEntries.takeIf { it.isNotEmpty() }?.let(::JsonObject))
                            }
                            "image" -> part.image?.let { img ->
                                UIMessagePart.Image(img.url, buildJsonObject {
                                    img.name?.let { put("fileName", it) }
                                    img.title?.let { put("app.amber.media.title", it) }
                                    img.sourceURL?.let { put("app.amber.media.sourceURL", it) }
                                }.takeIf { it.isNotEmpty() })
                            }
                            "video" -> part.video?.let { vid ->
                                UIMessagePart.Video(
                                    url = vid.url,
                                    mime = vid.mimeType?.takeIf { it.isNotBlank() } ?: "video/mp4",
                                    metadata = buildJsonObject {
                                        vid.title?.let { put("app.amber.media.title", it) }
                                        vid.posterURL?.let {
                                            put("app.amber.media.posterURL", it)
                                            put(MEDIA_METADATA_THUMBNAIL_PATH_KEY, it)
                                        }
                                        vid.sourceURL?.let { put("app.amber.media.sourceURL", it) }
                                        vid.fileSizeBytes?.takeIf { it > 0L }?.let { put(MEDIA_METADATA_FILE_SIZE_BYTES_KEY, it) }
                                        vid.durationSeconds?.takeIf { it.isFinite() && it > 0.0 }?.let { put(MEDIA_METADATA_DURATION_SECONDS_KEY, it) }
                                    }.takeIf { it.isNotEmpty() },
                                )
                            }
                            "audio" -> part.audio?.let { aud ->
                                UIMessagePart.Audio(
                                    url = aud.url,
                                    fileName = aud.fileName,
                                    mime = aud.mimeType?.takeIf { it.isNotBlank() } ?: "audio/mpeg",
                                    metadata = buildJsonObject {
                                        aud.title?.let { put("app.amber.media.title", it) }
                                        aud.fileSizeBytes?.takeIf { it > 0L }?.let { put(MEDIA_METADATA_FILE_SIZE_BYTES_KEY, it) }
                                        aud.durationSeconds?.takeIf { it.isFinite() && it > 0.0 }?.let { put(MEDIA_METADATA_DURATION_SECONDS_KEY, it) }
                                    }.takeIf { it.isNotEmpty() },
                                )
                            }
                            else -> null
                        }
                    }.ifEmpty { listOf(UIMessagePart.Text(text)) }
                } else {
                    buildList {
                        if (reasoning.isNotEmpty()) add(UIMessagePart.Reasoning(reasoning))
                        if (text.isNotEmpty() || (images.isEmpty() && videos.isEmpty() && audios.isEmpty())) {
                            add(UIMessagePart.Text(text))
                        }
                        for (img in images) {
                            add(UIMessagePart.Image(img.url, img.name?.let { buildJsonObject { put("fileName", it) } }))
                        }
                        for (vid in videos) {
                            add(UIMessagePart.Video(
                                url = vid.url,
                                mime = vid.mimeType?.takeIf { it.isNotBlank() } ?: "video/mp4",
                                metadata = vid.title?.let { buildJsonObject { put("app.amber.media.title", it) } },
                            ))
                        }
                        for (aud in audios) {
                            add(UIMessagePart.Audio(
                                url = aud.url,
                                fileName = aud.fileName,
                                mime = aud.mimeType?.takeIf { it.isNotBlank() } ?: "audio/mpeg",
                            ))
                        }
                    }
                },
            )
        } else {
            require(source.role == messageRole) { "Message role disagrees with canonical payload" }
            val content = if (canonicalJSON == null) source.withLegacyContent(text, reasoning) else source
            content.copy(id = Uuid.parse(id))
        }
        return message.withDesktopState(state)
    }

    companion object {
        fun from(message: UIMessage, node: MessageNode? = null): DesktopMessage = DesktopMessage(
            id = message.id.toString(),
            role = message.role.name.lowercase(),
            text = message.parts.filterIsInstance<UIMessagePart.Text>().joinToString("") { it.text },
            reasoning = message.parts.filterIsInstance<UIMessagePart.Reasoning>().joinToString("") { it.reasoning },
            state = message.desktopState(),
            canonicalJSON = JsonInstant.encodeToString(message),
            unsupportedPartCount = message.parts.count {
                it !is UIMessagePart.Text && it !is UIMessagePart.Reasoning &&
                    it !is UIMessagePart.Image && it !is UIMessagePart.Video &&
                    it !is UIMessagePart.Audio && it !is UIMessagePart.Tool
            },
            nodeID = node?.id?.toString(),
            variantIDs = node?.messages?.map { it.id.toString() }.orEmpty(),
            editableTextPartIndex = message.parts.indexOfFirst { it is UIMessagePart.Text }.takeIf { it >= 0 },
            editableText = message.parts.filterIsInstance<UIMessagePart.Text>().firstOrNull()?.text,
            estimatedTokens = estimateDesktopMessageTokens(message),
            images = buildList {
                for (part in message.parts) {
                    when (part) {
                        is UIMessagePart.Image -> add(part.toDesktopImage())
                        is UIMessagePart.Text -> addAll(part.metadata.searchMetadataImages())
                        else -> Unit
                    }
                }
            },
            videos = message.parts.filterIsInstance<UIMessagePart.Video>().map(UIMessagePart.Video::toDesktopVideo),
            audios = message.parts.filterIsInstance<UIMessagePart.Audio>().map(UIMessagePart.Audio::toDesktopAudio),
            tools = message.parts.filterIsInstance<UIMessagePart.Tool>().map(DesktopToolCall::from),
            parts = buildList {
                for (part in message.parts) {
                    when (part) {
                        is UIMessagePart.Text -> {
                            val surfaceJSON = part.metadata.metadataRawJson(GenUiNativeContract.SURFACE_METADATA_KEY)
                            val eventJSON = part.metadata.metadataRawJson(GenUiNativeContract.EVENT_METADATA_KEY)
                            if (part.text.isNotEmpty() || surfaceJSON != null || eventJSON != null) {
                                add(
                                    DesktopMessageContentPart(
                                        kind = "text",
                                        text = part.text,
                                        genUiSurfaceJSON = surfaceJSON,
                                        genUiEventJSON = eventJSON,
                                    ),
                                )
                            }
                            for (img in part.metadata.searchMetadataImages()) {
                                add(DesktopMessageContentPart(kind = "image", image = img))
                            }
                        }
                        is UIMessagePart.Reasoning -> {
                            if (part.reasoning.isNotEmpty()) add(DesktopMessageContentPart(kind = "reasoning", text = part.reasoning))
                        }
                        is UIMessagePart.Image -> add(DesktopMessageContentPart(kind = "image", image = part.toDesktopImage()))
                        is UIMessagePart.Video -> add(DesktopMessageContentPart(kind = "video", video = part.toDesktopVideo()))
                        is UIMessagePart.Audio -> add(DesktopMessageContentPart(kind = "audio", audio = part.toDesktopAudio()))
                        is UIMessagePart.Tool -> add(DesktopMessageContentPart(kind = "tool", tool = DesktopToolCall.from(part)))
                        else -> Unit
                    }
                }
            },
        )
    }
}

private fun UIMessage.desktopState(): String = parts.filterIsInstance<UIMessagePart.Text>()
    .firstNotNullOfOrNull { it.metadata?.get("desktopState")?.jsonPrimitive?.contentOrNull } ?: "complete"

private fun UIMessage.withDesktopState(state: String): UIMessage {
    if (desktopState() == state) return this
    var assigned = false
    val updated = parts.map { part ->
        if (part is UIMessagePart.Text && (!assigned || part.metadata?.containsKey("desktopState") == true)) {
            assigned = true
            part.copy(metadata = JsonObject(part.metadata.orEmpty() + ("desktopState" to JsonPrimitive(state))))
        } else part
    }
    return copy(parts = if (assigned) updated else updated + UIMessagePart.Text(
        "", buildJsonObject { put("desktopState", state) }
    ))
}

private fun UIMessage.withLegacyContent(text: String, reasoning: String): UIMessage {
    val textParts = parts.filterIsInstance<UIMessagePart.Text>()
    val reasoningParts = parts.filterIsInstance<UIMessagePart.Reasoning>()
    if (textParts.joinToString("") { it.text } == text && reasoningParts.joinToString("") { it.reasoning } == reasoning) return this
    require(textParts.size <= 1 && reasoningParts.size <= 1) { "Full message JSON is required to edit mixed text content" }
    val updated = parts.map { part -> when (part) {
        is UIMessagePart.Text -> part.copy(text = text)
        is UIMessagePart.Reasoning -> part.copy(reasoning = reasoning)
        else -> part
    } }.toMutableList()
    if (textParts.isEmpty() && text.isNotEmpty()) updated += UIMessagePart.Text(text)
    if (reasoningParts.isEmpty() && reasoning.isNotEmpty()) updated += UIMessagePart.Reasoning(reasoning)
    return copy(parts = updated)
}

@Serializable
internal data class DesktopConversation(
    val id: String,
    val title: String,
    val updatedAt: Double,
    val isPinned: Boolean = false,
    val messages: List<DesktopMessage> = emptyList(),
    val canonicalJSON: String? = null,
) {
    fun toConversation(existing: Conversation? = null): Conversation {
        require(updatedAt.isFinite()) { "Invalid conversation timestamp" }
        val incomingID = Uuid.parse(id)
        val base = existing ?: canonicalJSON?.let { JsonInstant.decodeFromString<Conversation>(it) }
            ?: Conversation(id = incomingID, assistantId = DEFAULT_ASSISTANT_ID, title = title,
                isPinned = isPinned, messageNodes = emptyList())
        base.validateDesktopSelection()
        val originals = buildMap {
            for (node in base.messageNodes) for (message in node.messages) put(message.id, message)
        }
        val incoming = messages.map { it.toMessage(originals[Uuid.parse(it.id)]) }
        val updated = base.reconcileDesktopMessages(messages, incoming)
        val timestamp = if (updatedAt == base.updateAt.toEpochMilliseconds().toDouble()) base.updateAt
            else Instant.fromEpochMilliseconds(updatedAt.toLong())
        return updated.copy(id = incomingID, updateAt = timestamp)
    }

    companion object {
        fun from(conversation: Conversation, includeCanonical: Boolean = true): DesktopConversation {
            conversation.validateDesktopSelection()
            return DesktopConversation(
                id = conversation.id.toString(), title = conversation.title,
                updatedAt = conversation.updateAt.toEpochMilliseconds().toDouble(), isPinned = conversation.isPinned,
                messages = conversation.messageNodes.map { DesktopMessage.from(it.currentMessage, it) },
                canonicalJSON = if (includeCanonical) JsonInstant.encodeToString(conversation) else null,
            )
        }
    }
}

@Serializable
internal data class DesktopConversationWindow(
    val conversation: DesktopConversation,
    val windowStartSeq: Long,
    val hasOlder: Boolean,
    val totalNodeCount: Int,
)

@Serializable
internal data class DesktopOlderMessagesPage(
    val messages: List<DesktopMessage>,
    val firstSeq: Long,
    val hasOlder: Boolean,
)

private fun Conversation.validateDesktopSelection() {
    require(messageNodes.all { it.selectIndex in it.messages.indices }) { "Conversation has an invalid selected message variant" }
}

private fun Conversation.reconcileDesktopMessages(
    desktopMessages: List<DesktopMessage>,
    incoming: List<UIMessage>,
): Conversation {
    if (messageNodes.isEmpty()) {
        return updateCurrentMessages(incoming)
    }
    val claimedNodeByMsg = IntArray(incoming.size) { -1 }
    val claimedNodes = BooleanArray(messageNodes.size)
    val nodesByID = mutableMapOf<String, MutableList<Int>>()
    val nodesByMessageID = mutableMapOf<String, MutableList<Int>>()
    val nextNodeOffset = mutableMapOf<String, Int>()
    val nextMessageOffset = mutableMapOf<String, Int>()
    for ((index, node) in messageNodes.withIndex()) {
        nodesByID.getOrPut(node.id.toString()) { mutableListOf() }.add(index)
        for (message in node.messages) nodesByMessageID.getOrPut(message.id.toString()) { mutableListOf() }.add(index)
    }

    fun firstUnclaimed(id: String, indexes: Map<String, List<Int>>, offsets: MutableMap<String, Int>): Int {
        val positions = indexes[id] ?: return Int.MAX_VALUE
        var offset = offsets[id] ?: 0
        while (offset < positions.size && claimedNodes[positions[offset]]) offset++
        offsets[id] = offset
        return positions.getOrElse(offset) { Int.MAX_VALUE }
    }

    // Pass 1: Match existing nodes by message ID, explicit nodeID, or variant IDs so in-place multi-turn
    // insertion for an earlier task never shifts a later concurrent task's message into the wrong node.
    for (msgIndex in incoming.indices) {
        val message = incoming[msgIndex]
        val dto = desktopMessages[msgIndex]
        var matchedNodeIndex = firstUnclaimed(message.id.toString(), nodesByMessageID, nextMessageOffset)
        dto.nodeID?.let {
            matchedNodeIndex = minOf(matchedNodeIndex, firstUnclaimed(it, nodesByID, nextNodeOffset))
        }
        for (variantID in dto.variantIDs) {
            matchedNodeIndex = minOf(matchedNodeIndex, firstUnclaimed(variantID, nodesByMessageID, nextMessageOffset))
        }
        if (matchedNodeIndex != Int.MAX_VALUE) {
            claimedNodeByMsg[msgIndex] = matchedNodeIndex
            claimedNodes[matchedNodeIndex] = true
        }
    }

    // Pass 2: Positional fallback for unclaimed nodes at the same index when roles match.
    for (msgIndex in incoming.indices) {
        if (claimedNodeByMsg[msgIndex] >= 0) continue
        if (msgIndex < messageNodes.size && !claimedNodes[msgIndex] && messageNodes[msgIndex].role == incoming[msgIndex].role) {
            claimedNodeByMsg[msgIndex] = msgIndex
            claimedNodes[msgIndex] = true
        }
    }

    val newNodes = ArrayList<MessageNode>(incoming.size)
    for (msgIndex in incoming.indices) {
        val message = incoming[msgIndex]
        val nodeIndex = claimedNodeByMsg[msgIndex]
        if (nodeIndex < 0) {
            newNodes.add(message.toMessageNode())
            continue
        }
        val existingNode = messageNodes[nodeIndex]
        val existingIdx = existingNode.messages.indexOfFirst { it.id == message.id }
        if (existingIdx >= 0 && existingNode.messages[existingIdx] == message && existingNode.selectIndex == existingIdx) {
            newNodes.add(existingNode)
            continue
        }
        val updatedMessages = existingNode.messages.toMutableList()
        // Only undo the selected regeneration appended to this exact set of older replies.
        val dto = desktopMessages[msgIndex]
        if (dto.discardedCandidateID != null && message.role == MessageRole.ASSISTANT &&
            existingIdx in 0 until updatedMessages.lastIndex && existingNode.selectIndex == updatedMessages.lastIndex &&
            updatedMessages.last().id.toString().equals(dto.discardedCandidateID, ignoreCase = true) &&
            updatedMessages.dropLast(1).map { it.id.toString() } == dto.variantIDs.map { it.lowercase() }
        ) {
            updatedMessages.removeAt(updatedMessages.lastIndex)
        }
        val updatedSelectIndex = if (existingIdx >= 0) {
            updatedMessages[existingIdx] = message
            existingIdx
        } else {
            updatedMessages.add(message)
            updatedMessages.lastIndex
        }
        newNodes.add(existingNode.copy(messages = updatedMessages, selectIndex = updatedSelectIndex))
    }
    return copy(messageNodes = newNodes)
}

/** Typed Swift entry points over the same providers and message types used by iOS. */
object DesktopProviderBridge {
    @Throws(Throwable::class)
    fun declarations(json: String): List<Tool> = desktopDeclarations(json)

    @Throws(Throwable::class)
    fun projectMessages(messages: List<UIMessage>): String = snapshot(messages)

    @Throws(Throwable::class)
    fun toolInvocation(callId: String, name: String, arguments: String): UIMessage {
        require(callId.isNotBlank() && name.isNotBlank()) { "A tool invocation requires stable call and tool names" }
        require(desktopJson.parseToJsonElement(arguments) is JsonObject) { "Tool arguments must be a JSON object" }
        return UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Tool(
            toolCallId = callId, toolName = name, input = arguments, output = emptyList(),
        )))
    }

    @Throws(Throwable::class)
    fun agentRequestHistory(messages: List<UIMessage>): List<UIMessage> = messages.map { message ->
        val parts = message.parts.map { part ->
            if (part is UIMessagePart.Tool && part.output.isEmpty()) part.copy(output = listOf(UIMessagePart.Text(
                buildJsonObject {
                    put("ok", false)
                    put("status", "not_resumed")
                    put("tool_call_id", part.toolCallId)
                    put("reason", "前次调用结果未确认，禁止自动重放，请先核对")
                }.toString()
            ))) else part
        }
        if (parts == message.parts) message else message.copy(parts = parts)
    }

    @Throws(Throwable::class)
    fun configuration(kind: String, id: String, name: String, baseUrl: String, apiKey: String): ProviderSetting {
        val providerId = Uuid.parse(id)
        val endpoint = baseUrl.trim().trimEnd('/')
        return when (kind) {
            "openai", "responses" -> ProviderSetting.OpenAI(
                id = providerId, name = name, baseUrl = endpoint, apiKey = apiKey, useResponseApi = kind == "responses",
            )
            "claude" -> ProviderSetting.Claude(id = providerId, name = name, baseUrl = endpoint, apiKey = apiKey)
            "gemini" -> ProviderSetting.Google(id = providerId, name = name, baseUrl = endpoint, apiKey = apiKey)
            else -> error("Unsupported provider protocol: $kind")
        }
    }

    fun params(modelID: String): TextGenerationParams = TextGenerationParams(model = Model(modelId = modelID))

    @Throws(Throwable::class)
    fun paramsFromJSON(json: String): TextGenerationParams = desktopModelParams(json)

    @Throws(Throwable::class)
    fun searchSettings(json: String): app.amber.core.settings.Settings =
        desktopJson.decodeFromString<app.amber.core.settings.Settings>(json)

    @Throws(Throwable::class)
    fun configurationWithAuth(kind: String, id: String, name: String, baseUrl: String, apiKey: String,
        authMode: String): ProviderSetting = desktopAuthenticatedConfiguration(kind, id, name, baseUrl, apiKey, authMode)

    fun withCodexHeaders(params: TextGenerationParams, accountID: String?, originator: String): TextGenerationParams = desktopCodexHeaders(params, accountID, originator)

    fun catalogJSON(models: List<Model>): String = desktopCatalogJSON(models)

    @Throws(Throwable::class)
    suspend fun listModelsOrThrow(kind: String, id: String, name: String, baseUrl: String, apiKey: String,
        authMode: String = "apiKey"): String = withContext(Dispatchers.Default) {
        val provider = desktopAuthenticatedConfiguration(kind, id, name, baseUrl, apiKey, authMode)
        val models = when (provider) {
            is ProviderSetting.OpenAI -> catalogOpenAI.listModelsOrThrow(provider)
            is ProviderSetting.Claude -> catalogClaude.listModelsOrThrow(provider)
            else -> error("Gemini model listing uses the native Gemini client")
        }
        desktopCatalogJSON(models, authMode = (provider as? ProviderSetting.OpenAI)?.authMode)
    }

    private val catalogOpenAI by lazy { OpenAIKmpProvider() }
    private val catalogClaude by lazy { ClaudeKmpProvider() }

    @Volatile
    private var blobBaseDirectory: String? = null

    fun registerBlobDirectory(directory: String) {
        if (directory.isNotBlank()) {
            blobBaseDirectory = directory
        }
    }

    @Throws(Throwable::class)
    fun messages(json: String): List<UIMessage> {
        val decoded = desktopJson.decodeFromString<List<DesktopMessage>>(json).map { it.toMessage() }
        val dir = blobBaseDirectory ?: return decoded
        // Foundation may escape the slashes in amber-blob://, including inside canonicalJSON.
        val codec by lazy(LazyThreadSafetyMode.NONE) { ConversationBlobCodec(ConversationFile(dir)) }
        return decoded.map { message ->
            if (message.parts.none { it.hasBlobReference() }) message
            else codec.resolveNode(Uuid.NIL, message.toMessageNode(), failOnUnreadable = false).node.currentMessage
        }
    }

    private fun UIMessagePart.hasBlobReference(): Boolean = when (this) {
        is UIMessagePart.Image -> url.startsWith(BLOB_URL_SCHEME)
        is UIMessagePart.Video -> url.startsWith(BLOB_URL_SCHEME)
        is UIMessagePart.Audio -> url.startsWith(BLOB_URL_SCHEME)
        is UIMessagePart.Tool -> output.any { it.hasBlobReference() }
        else -> false
    }

    @Throws(Throwable::class)
    fun userMessage(id: String, text: String, attachmentsJSON: String): String =
        desktopJson.encodeToString(desktopUserMessage(id, text, attachmentsJSON))

    /** Build a canonical user message carrying `metadata["amber.genui.event"]` and updated `canonicalJSON` (§2.4). */
    @Throws(Throwable::class)
    fun userMessageWithGenUiEvent(id: String, text: String, eventJSON: String): String {
        val parsedEvent = JsonInstant.parseToJsonElement(eventJSON)
        require(parsedEvent is JsonObject) { "GenUI event metadata must be a JSON object" }
        val message = UIMessage(
            id = Uuid.parse(id),
            role = MessageRole.USER,
            parts = listOf(
                UIMessagePart.Text(
                    text = text,
                    metadata = buildJsonObject {
                        // Older Swift timelines bridge metadata as a dictionary of JsonElement values.
                        put(GenUiNativeContract.EVENT_METADATA_KEY, parsedEvent.toString())
                    },
                ),
            ),
        )
        return desktopJson.encodeToString(DesktopMessage.from(message))
    }

    /**
     * Merge `metadata["amber.genui.surface"]` into the matching `Tool.output` Text part,
     * preserving existing text, thumbnails, search images, and `toolCallId`, and updating `canonicalJSON`.
     */
    @Throws(Throwable::class)
    fun attachGenUiSurfaceToToolOutput(messageJSON: String, toolCallId: String, surfaceJSON: String): String {
        val dto = desktopJson.decodeFromString<DesktopMessage>(messageJSON)
        val parsedSurface = JsonInstant.parseToJsonElement(surfaceJSON)
        require(parsedSurface is JsonObject) { "GenUI surface metadata must be a JSON object" }
        val storedSurface = JsonPrimitive(parsedSurface.toString())
        val canonical = dto.toMessage()
        var updatedAny = false
        val nextParts = canonical.parts.map { part ->
            if (part is UIMessagePart.Tool && part.toolCallId == toolCallId) {
                val existingOutputs = part.output
                val firstTextIdx = existingOutputs.indexOfFirst { it is UIMessagePart.Text }
                val nextOutputs = if (firstTextIdx >= 0) {
                    existingOutputs.mapIndexed { idx, outPart ->
                        if (idx == firstTextIdx && outPart is UIMessagePart.Text) {
                            updatedAny = true
                            val mergedMeta = JsonObject(
                                outPart.metadata.orEmpty() + (GenUiNativeContract.SURFACE_METADATA_KEY to storedSurface),
                            )
                            outPart.copy(metadata = mergedMeta)
                        } else outPart
                    }
                } else {
                    updatedAny = true
                    val fallbackText = (parsedSurface["fallback"] as? JsonPrimitive)?.contentOrNull.orEmpty()
                    existingOutputs + UIMessagePart.Text(
                        text = fallbackText,
                        metadata = buildJsonObject {
                            put(GenUiNativeContract.SURFACE_METADATA_KEY, storedSurface)
                        },
                    )
                }
                part.copy(output = nextOutputs)
            } else part
        }
        val finalMessage = if (updatedAny) canonical.copy(parts = nextParts) else canonical
        return desktopJson.encodeToString(DesktopMessage.from(finalMessage))
    }

    /**
     * Finalize top-level `genui` fences in assistant `Text` parts into ordered
     * `[beforeText, Text(fallback, metadata["amber.genui.surface"]), afterText]` and update `canonicalJSON` (§2.4).
     */
    @Throws(Throwable::class)
    fun finalizeGenUiFenceInMessage(
        messageJSON: String,
        surfaceIdPrefix: String,
        succeeded: Boolean = true,
        allowFence: Boolean = true,
        allowLiveFence: Boolean = true,
        maxLiveChars: Int = GenUiNativeContract.DEFAULT_MAX_LIVE_CHARS,
    ): String {
        val dto = desktopJson.decodeFromString<DesktopMessage>(messageJSON)
        val canonical = dto.toMessage()
        val surfaceKey = GenUiNativeContract.SURFACE_METADATA_KEY
        var changed = false
        var canPublishFence = succeeded && allowFence && canonical.parts.none { part ->
            part.metadata?.containsKey(surfaceKey) == true ||
                (part is UIMessagePart.Tool && part.output.any { it.metadata?.containsKey(surfaceKey) == true })
        }
        fun removeSurface(part: UIMessagePart): UIMessagePart {
            val metadata = part.metadata ?: return part
            if (part !is UIMessagePart.Text || surfaceKey !in metadata) return part
            changed = true
            val remaining = metadata - surfaceKey
            return part.copy(metadata = remaining.takeIf { it.isNotEmpty() }?.let(::JsonObject))
        }
        var partCounter = 0
        val nextParts = buildList {
            for (original in canonical.parts) {
                val part = if (succeeded) original else if (original is UIMessagePart.Tool) {
                    original.copy(output = original.output.map(::removeSurface))
                } else {
                    removeSurface(original)
                }
                if (part is UIMessagePart.Text && part.text.contains("genui") &&
                    part.metadata?.containsKey(GenUiNativeContract.SURFACE_METADATA_KEY) != true
                ) {
                    val segments = GenUiNativeBridge.splitTopLevelGenUiFences(
                        markdown = part.text,
                        surfaceIdPrefix = "${surfaceIdPrefix}_p${partCounter++}",
                        sourceMessageId = canonical.id.toString(),
                        succeeded = canPublishFence,
                        maxLiveChars = maxLiveChars,
                        allowLiveMode = allowLiveFence,
                    )
                    val replaced = segments.size > 1 || segments.any { it.surfaceJson != null } ||
                        (segments.size == 1 && segments[0].text != part.text)
                    if (replaced) {
                        changed = true
                        for ((idx, seg) in segments.withIndex()) {
                            val baseMeta = if (idx == 0) part.metadata.orEmpty() else emptyMap()
                            val rawSurface = seg.surfaceJson.takeIf { canPublishFence }
                            if (rawSurface != null) canPublishFence = false
                            val meta = if (rawSurface != null) {
                                JsonObject(baseMeta + (GenUiNativeContract.SURFACE_METADATA_KEY to JsonPrimitive(rawSurface)))
                            } else {
                                baseMeta.takeIf { it.isNotEmpty() }?.let(::JsonObject)
                            }
                            add(UIMessagePart.Text(text = seg.text, metadata = meta))
                        }
                    } else {
                        add(part)
                    }
                } else {
                    add(part)
                }
            }
        }
        val finalMessage = if (changed) canonical.copy(parts = nextParts) else canonical
        return desktopJson.encodeToString(DesktopMessage.from(finalMessage))
    }

    @Throws(Throwable::class)
    fun snapshot(messages: List<UIMessage>, assistantId: String? = null): String {
        val stableID = assistantId?.let(Uuid::parse)
        val lastAssistant = if (stableID == null) -1 else messages.indexOfLast { it.role == MessageRole.ASSISTANT }
        return desktopJson.encodeToString(messages.mapIndexed { index, message ->
            DesktopMessage.from(if (index == lastAssistant) message.copy(id = stableID!!) else message)
        })
    }
}

/** macOS stores canonical KMP documents in shared SQLite WAL storage; the envelope is only a Swift display projection. */
class DesktopConversationRepository(private val directory: String) {
    private val baseDir = ConversationFile(directory)
    private val blobCodec by lazy { ConversationBlobCodec(baseDir) }
    private val storage by lazy {
        SqliteConversationStorage(baseDir = baseDir, lazyBlobHydration = true)
    }

    init {
        DesktopProviderBridge.registerBlobDirectory(directory)
    }

    fun isReadOnlyLegacyFallback(): Boolean = storage.isReadOnlyLegacyFallback

    @Throws(Throwable::class)
    suspend fun close() = withContext(Dispatchers.Default) {
        storage.close()
    }

    @Throws(Throwable::class)
    suspend fun listSummaries(): String = withContext(Dispatchers.Default) {
        desktopJson.encodeToString(storage.listSummaries().map { it.desktopSummary() })
    }

    @Throws(Throwable::class)
    suspend fun search(query: String): String = withContext(Dispatchers.Default) {
        desktopJson.encodeToString(desktopSearch(storage, query))
    }

    @Throws(Throwable::class)
    suspend fun remapMemoryCitations(json: String, mappingJSON: String): String = withContext(Dispatchers.Default) {
        val mapping = desktopMemoryMapping(mappingJSON)
        val current = desktopJson.decodeFromString<DesktopConversation>(json).toConversation()
        val updated = current.copy(messageNodes = current.messageNodes.map { node ->
            node.copy(messages = node.messages.map { message ->
                message.copy(parts = message.parts.map { it.remapDesktopMemoryCitations(mapping) })
            })
        })
        desktopJson.encodeToString(DesktopConversation.from(updated))
    }

    @Throws(Throwable::class)
    suspend fun loadAll(): String = withContext(Dispatchers.Default) {
        desktopJson.encodeToString(storage.listSummaries().mapNotNull { summary ->
            storage.loadConversation(summary.id)?.let(DesktopConversation::from)
        })
    }

    @Throws(Throwable::class)
    suspend fun load(id: String): String? = withContext(Dispatchers.Default) {
        storage.loadConversation(Uuid.parse(id))?.let { desktopJson.encodeToString(DesktopConversation.from(it)) }
    }

    @Throws(Throwable::class)
    suspend fun loadHotWindow(id: String, minTail: Int = 80, hardCap: Int = 400): String? = withContext(Dispatchers.Default) {
        val window = storage.loadHotWindow(Uuid.parse(id), minTail = minTail, hardCap = hardCap)
            ?: return@withContext null
        desktopJson.encodeToString(
            DesktopConversationWindow(
                conversation = DesktopConversation.from(window.conversation, includeCanonical = false),
                windowStartSeq = window.windowStartSeq,
                hasOlder = window.hasOlder,
                totalNodeCount = window.totalNodeCount,
            ),
        )
    }

    // The message_ids index includes unselected variants. Checkpoints require the selected path in order.
    @Throws(Throwable::class)
    suspend fun olderMessageIDs(id: String, beforeSeq: Long): String = withContext(Dispatchers.Default) {
        val convId = Uuid.parse(id)
        val bySeq = storage.messageSeqsInRange(convId, Long.MIN_VALUE, limit = Int.MAX_VALUE)
            .entries.filter { it.value < beforeSeq }.groupBy({ it.value }, { it.key })
        // Read bodies only for nodes where the index alone cannot tell which variant is active.
        val branched = bySeq.values.filter { it.size > 1 }.map { it.first() }
        val selected = storage.fetchNodesByMessageId(convId, branched)
            .associate { (seq, node) -> seq to node.currentMessage.id.toString() }
        desktopJson.encodeToString(bySeq.keys.sorted().map { seq -> selected[seq] ?: bySeq.getValue(seq).single() })
    }

    @Throws(Throwable::class)
    suspend fun loadOlderMessages(id: String, beforeSeq: Long, limit: Int = 60): String = withContext(Dispatchers.Default) {
        val page = storage.loadOlderNodes(Uuid.parse(id), beforeSeq = beforeSeq, limit = limit)
        desktopJson.encodeToString(
            DesktopOlderMessagesPage(
                messages = page.nodes.map { DesktopMessage.from(it.currentMessage, it) },
                firstSeq = page.firstSeq,
                hasOlder = page.hasOlder,
            ),
        )
    }

    @Throws(Throwable::class)
    suspend fun loadOlderMessagesUntil(id: String, messageId: String, beforeSeq: Long): String = withContext(Dispatchers.Default) {
        if (beforeSeq == Long.MIN_VALUE) {
            return@withContext desktopJson.encodeToString(
                DesktopOlderMessagesPage(messages = emptyList(), firstSeq = Long.MIN_VALUE, hasOlder = false),
            )
        }
        val convId = Uuid.parse(id)
        val matched = storage.fetchNodesByMessageId(convId, listOf(messageId))
        val targetSeq = matched.firstOrNull()?.first
        if (targetSeq == null || targetSeq >= beforeSeq) {
            return@withContext desktopJson.encodeToString(
                DesktopOlderMessagesPage(messages = emptyList(), firstSeq = beforeSeq, hasOlder = false),
            )
        }
        val pairs = storage.nodesInSeqRange(convId, fromSeq = targetSeq, toSeq = beforeSeq - 1L, limit = 5_000)
        val firstSeq = pairs.firstOrNull()?.first ?: beforeSeq
        val hasOlder = if (pairs.isEmpty() || firstSeq == Long.MIN_VALUE) {
            false
        } else {
            storage.countAndFirstSeqInRange(convId, Long.MIN_VALUE, firstSeq - 1L).first > 0L
        }
        desktopJson.encodeToString(
            DesktopOlderMessagesPage(
                messages = pairs.map { (_, node) -> DesktopMessage.from(node.currentMessage, node) },
                firstSeq = firstSeq,
                hasOlder = hasOlder,
            ),
        )
    }

    @Throws(Throwable::class)
    suspend fun save(json: String): String = saveEnvelope(json, compactProjection = false)

    @Throws(Throwable::class)
    suspend fun saveProjection(json: String, recoveryDocument: String?): String =
        saveEnvelope(json, compactProjection = true, recoveryDocument = recoveryDocument)

    fun collabDiagnostics(): String = storage.collabDiagnostics()

    fun recordCollabActivity(name: String) = storage.recordCollabActivity(name)

    @Throws(Throwable::class)
    suspend fun receiveCollabEvent(json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String) =
        storage.receiveCollabEvent(json, verifiedRealm, verifiedSource, localDevice, verifiedConversation)

    @Throws(Throwable::class)
    suspend fun projectCollabDelivery(
        json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String,
        finalMessageJson: String?, cardMessageJson: String?,
    ): String {
        fun node(value: String?) = value?.let {
            val message = desktopJson.decodeFromString<DesktopMessage>(it)
            require(message.state != "streaming")
            message.toMessage().toMessageNode()
        }
        return storage.projectCollabDelivery(json, verifiedRealm, verifiedSource, localDevice, verifiedConversation,
            node(finalMessageJson), node(cardMessageJson))
    }

    @Throws(Throwable::class)
    suspend fun reconcileCollabDelivery(json: String, verifiedRealm: String, verifiedSource: String, localDevice: String, verifiedConversation: String) =
        storage.reconcileCollabDelivery(json, verifiedRealm, verifiedSource, localDevice, verifiedConversation)

    @Throws(Throwable::class)
    suspend fun collabProjection(realm: String, taskId: String, resultVersion: Int) =
        storage.collabProjection(realm, taskId, resultVersion)

    @Throws(Throwable::class)
    suspend fun pendingCollabDeliveries(realm: String, limit: Int) = storage.pendingCollabDeliveries(realm, limit)

    @Throws(Throwable::class)
    suspend fun acknowledgeCollabDelivery(realm: String, deliveryId: String) =
        storage.acknowledgeCollabDelivery(realm, deliveryId)

    // Use the authenticated participant. Offset is local pagination only, never a sync cursor.
    // Task detail version 0 selects the latest version. View patches support unread, archived,
    // archivedAtMs and lastViewedAtMs. Null timestamps clear those fields.
    @Throws(Throwable::class)
    suspend fun collabCenter(realm: String, participantId: String, limit: Int = 50, offset: Int = 0): String =
        storage.collabCenter(realm, participantId, limit, offset)

    @Throws(Throwable::class)
    suspend fun collabTaskDetail(realm: String, participantId: String, taskId: String, resultVersion: Int = 0): String? =
        storage.collabTaskDetail(realm, participantId, taskId, resultVersion)

    @Throws(Throwable::class)
    suspend fun collabViewState(realm: String, participantId: String, taskId: String): String? =
        storage.collabViewState(realm, participantId, taskId)

    @Throws(Throwable::class)
    suspend fun updateCollabView(realm: String, participantId: String, taskId: String, json: String): String? =
        storage.updateCollabView(realm, participantId, taskId, json)

    @Throws(Throwable::class)
    suspend fun collabSyncCursor(realm: String, participantId: String, streamKey: String): Long =
        storage.collabSyncCursor(realm, participantId, streamKey)

    @Throws(Throwable::class)
    suspend fun advanceCollabSyncCursor(realm: String, participantId: String, streamKey: String, cursorValue: Long): Long =
        storage.advanceCollabSyncCursor(realm, participantId, streamKey, cursorValue)

    @Throws(Throwable::class)
    suspend fun receiveCollabInboxEvent(
        json: String, verifiedRealm: String, verifiedOrigin: String, localDevice: String,
        verifiedConversation: String,
    ): String =
        storage.receiveCollabInboxEvent(json, verifiedRealm, verifiedOrigin, localDevice, verifiedConversation)

    // Mirror successful authority claim/fail responses only. Only a true claim may start generation.
    @Throws(Throwable::class)
    suspend fun recordCollabSummaryClaim(
        realm: String, taskId: String, resultVersion: Int, deliveryId: String, owner: String,
        claimEpoch: Long, claimRequestId: String, leaseUntilMs: Long,
    ): Boolean =
        storage.recordCollabSummaryClaim(realm, taskId, resultVersion, deliveryId, owner, claimEpoch, claimRequestId, leaseUntilMs)

    @Throws(Throwable::class)
    suspend fun failCollabSummary(
        realm: String, taskId: String, resultVersion: Int, deliveryId: String, owner: String,
        claimEpoch: Long, claimRequestId: String,
    ): Boolean =
        storage.failCollabSummary(realm, taskId, resultVersion, deliveryId, owner, claimEpoch, claimRequestId)

    // Pass only expired references confirmed unused by the attachment owner. Never deletes files.
    @Throws(Throwable::class)
    suspend fun pruneCollabHistory(
        realm: String, bodyDays: Int = 30, historyDays: Int = 90, expiredAttachmentRefsJson: String = "[]",
    ): Int =
        storage.pruneCollabHistory(realm, bodyDays, historyDays, expiredAttachmentRefsJson)

    @Throws(Throwable::class)
    suspend fun bindCollabAlias(json: String) = storage.bindCollabAlias(json)

    @Throws(Throwable::class)
    suspend fun resolveCollabAlias(realm: String, type: String, value: String) =
        storage.resolveCollabAlias(realm, type, value)

    @Throws(Throwable::class)
    suspend fun saveWindowProjection(
        json: String,
        windowStartSeq: Long,
        recoveryDocument: String?,
    ): String = withContext(Dispatchers.Default) {
        val envelope = desktopJson.decodeFromString<DesktopConversation>(json)
        val convId = Uuid.parse(envelope.id)
        val existing = loadExistingForWindow(convId, windowStartSeq)
        val effectiveEnvelope = if (existing == null && recoveryDocument != null) {
            envelope.copy(canonicalJSON = recoveryDocument)
        } else envelope
        val incoming = effectiveEnvelope.toConversation(existing)
        val effectiveWindowStartSeq = if (existing == null) Long.MIN_VALUE else windowStartSeq
        val savedWindow = storage.saveWindow(incoming, windowStartSeq = effectiveWindowStartSeq)
        desktopJson.encodeToString(
            DesktopConversationWindow(
                conversation = DesktopConversation.from(savedWindow.conversation, includeCanonical = false),
                windowStartSeq = savedWindow.windowStartSeq,
                hasOlder = savedWindow.hasOlder,
                totalNodeCount = savedWindow.totalNodeCount,
            ),
        )
    }

    private suspend fun loadExistingForWindow(convId: Uuid, windowStartSeq: Long): Conversation? {
        if (windowStartSeq == Long.MIN_VALUE) {
            return storage.loadConversation(convId)
        }
        val headerWindow = storage.loadHotWindow(convId, minTail = 1, hardCap = 1) ?: return null
        val windowNodes = storage.nodesInSeqRange(
            id = convId,
            fromSeq = windowStartSeq,
            toSeq = Long.MAX_VALUE,
            limit = Int.MAX_VALUE,
        ).map { it.second }
        return headerWindow.conversation.copy(messageNodes = windowNodes)
    }

    private suspend fun saveEnvelope(
        json: String,
        compactProjection: Boolean,
        recoveryDocument: String? = null,
    ): String = withContext(Dispatchers.Default) {
        val envelope = desktopJson.decodeFromString<DesktopConversation>(json)
        val existing = storage.loadConversation(Uuid.parse(envelope.id))
        val effectiveEnvelope = if (existing == null && recoveryDocument != null) {
            envelope.copy(canonicalJSON = recoveryDocument)
        } else envelope
        val incoming = effectiveEnvelope.toConversation(existing)
        val saved = storage.saveConversation(incoming)
        desktopJson.encodeToString(DesktopConversation.from(saved,
            includeCanonical = !compactProjection || (existing == null && effectiveEnvelope.canonicalJSON != null)))
    }

    @Throws(Throwable::class)
    suspend fun regenerate(json: String, messageId: String, responseId: String): String = changeConversation(json) { current ->
        applyRegenerate(current, messageId, responseId, hasPrecedingUserOutsideWindow = false)
    }

    @Throws(Throwable::class)
    suspend fun regenerateInWindow(
        json: String,
        windowStartSeq: Long,
        messageId: String,
        responseId: String,
    ): String = changeConversationWindow(json, windowStartSeq) { current, convId ->
        val index = current.selectedNodeIndex(messageId)
        val hasUserInWindow = current.messageNodes.take(index).any { it.currentMessage.role == MessageRole.USER }
        val hasUserBeforeWindow = if (!hasUserInWindow && windowStartSeq > Long.MIN_VALUE) {
            storage.nodesInSeqRange(convId, Long.MIN_VALUE, windowStartSeq - 1L, limit = 5_000)
                .any { (_, node) -> node.currentMessage.role == MessageRole.USER }
        } else {
            false
        }
        applyRegenerate(current, messageId, responseId, hasPrecedingUserOutsideWindow = hasUserBeforeWindow)
    }

    private fun applyRegenerate(
        current: Conversation,
        messageId: String,
        responseId: String,
        hasPrecedingUserOutsideWindow: Boolean,
    ): Conversation {
        val index = current.selectedNodeIndex(messageId)
        val node = current.messageNodes[index]
        require(node.currentMessage.role == MessageRole.ASSISTANT) { "Only assistant replies can be regenerated" }
        require(
            hasPrecedingUserOutsideWindow ||
                current.messageNodes.take(index).any { it.currentMessage.role == MessageRole.USER },
        ) {
            "Regeneration requires a preceding user message"
        }
        val response = current.newAssistant(responseId)
        return current.copy(messageNodes = current.messageNodes.take(index) + node.copy(
            messages = node.messages + response, selectIndex = node.messages.size,
        ), updateAt = Clock.System.now())
    }

    @Throws(Throwable::class)
    suspend fun editMessage(json: String, messageId: String, textPartIndex: Int, text: String, responseId: String): String =
        changeConversation(json) { current -> applyEditMessage(current, messageId, textPartIndex, text, responseId) }

    @Throws(Throwable::class)
    suspend fun editMessageInWindow(
        json: String,
        windowStartSeq: Long,
        messageId: String,
        textPartIndex: Int,
        text: String,
        responseId: String,
    ): String = changeConversationWindow(json, windowStartSeq) { current, _ ->
        applyEditMessage(current, messageId, textPartIndex, text, responseId)
    }

    private fun applyEditMessage(
        current: Conversation,
        messageId: String,
        textPartIndex: Int,
        text: String,
        responseId: String,
    ): Conversation {
        val index = current.selectedNodeIndex(messageId)
        val node = current.messageNodes[index]
        val selected = node.currentMessage
        require(selected.role == MessageRole.USER) { "Only user messages can be edited and resent" }
        val originalPart = selected.parts.getOrNull(textPartIndex)
        require(originalPart is UIMessagePart.Text) { "Selected message part is not editable text" }
        val editedParts = selected.parts.toMutableList().also { it[textPartIndex] = originalPart.copy(text = text) }
        val edited = selected.copy(id = Uuid.random(), parts = editedParts)
        val editedNode = node.copy(messages = node.messages + edited, selectIndex = node.messages.size)
        val response = current.newAssistant(responseId)
        return current.copy(messageNodes = current.messageNodes.take(index) + editedNode + response.toMessageNode(),
            updateAt = Clock.System.now())
    }

    @Throws(Throwable::class)
    suspend fun deleteMessage(json: String, messageId: String): String = changeConversation(json) { current ->
        applyDeleteMessage(current, messageId)
    }

    @Throws(Throwable::class)
    suspend fun deleteMessageInWindow(json: String, windowStartSeq: Long, messageId: String): String =
        changeConversationWindow(json, windowStartSeq) { current, _ ->
            applyDeleteMessage(current, messageId)
        }

    private fun applyDeleteMessage(current: Conversation, messageId: String): Conversation {
        val index = current.selectedNodeIndex(messageId)
        return current.copy(messageNodes = current.messageNodes.filterIndexed { position, _ -> position != index },
            updateAt = Clock.System.now())
    }

    @Throws(Throwable::class)
    suspend fun selectVariant(json: String, messageId: String, variantId: String): String = changeConversation(json) { current ->
        applySelectVariant(current, messageId, variantId)
    }

    @Throws(Throwable::class)
    suspend fun selectVariantInWindow(
        json: String,
        windowStartSeq: Long,
        messageId: String,
        variantId: String,
    ): String = changeConversationWindow(json, windowStartSeq) { current, _ ->
        applySelectVariant(current, messageId, variantId)
    }

    private fun applySelectVariant(current: Conversation, messageId: String, variantId: String): Conversation {
        val index = current.selectedNodeIndex(messageId)
        val node = current.messageNodes[index]
        val target = Uuid.parse(variantId)
        val selected = node.messages.indexOfFirst { it.id == target }
        require(selected >= 0) { "Message variant does not belong to this node" }
        return if (selected == node.selectIndex) current else current.copy(
            messageNodes = current.messageNodes.toMutableList().also { it[index] = node.copy(selectIndex = selected) },
            updateAt = Clock.System.now(),
        )
    }

    private suspend fun changeConversation(json: String, change: (Conversation) -> Conversation): String = withContext(Dispatchers.Default) {
        val envelope = desktopJson.decodeFromString<DesktopConversation>(json)
        val current = envelope.toConversation(storage.loadConversation(Uuid.parse(envelope.id)))
        val changed = change(current)
        val actual = if (changed == current) current else storage.saveConversation(changed)
        desktopJson.encodeToString(DesktopConversation.from(actual))
    }

    private suspend fun changeConversationWindow(
        json: String,
        windowStartSeq: Long,
        change: suspend (Conversation, Uuid) -> Conversation,
    ): String = withContext(Dispatchers.Default) {
        val envelope = desktopJson.decodeFromString<DesktopConversation>(json)
        val convId = Uuid.parse(envelope.id)
        val existing = loadExistingForWindow(convId, windowStartSeq)
        val current = envelope.toConversation(existing)
        val changed = change(current, convId)
        val effectiveWindowStartSeq = if (existing == null) Long.MIN_VALUE else windowStartSeq
        val savedWindow = storage.saveWindow(changed, windowStartSeq = effectiveWindowStartSeq)
        desktopJson.encodeToString(
            DesktopConversationWindow(
                conversation = DesktopConversation.from(savedWindow.conversation, includeCanonical = false),
                windowStartSeq = savedWindow.windowStartSeq,
                hasOlder = savedWindow.hasOlder,
                totalNodeCount = savedWindow.totalNodeCount,
            ),
        )
    }

    @Throws(Throwable::class)
    suspend fun exportDocument(json: String): String = exportDocumentInWindow(json, Long.MIN_VALUE)

    @Throws(Throwable::class)
    suspend fun exportDocumentInWindow(json: String, windowStartSeq: Long): String = withContext(Dispatchers.Default) {
        val envelope = desktopJson.decodeFromString<DesktopConversation>(json)
        val convId = Uuid.parse(envelope.id)
        // Only a complete in-memory envelope (or an explicit rescue) may stand on its own.
        val existing = if (windowStartSeq == Long.MIN_VALUE) {
            runCatching { storage.loadConversation(convId) }.getOrElse {
                if (it is CancellationException) throw it
                null
            }
        } else {
            checkNotNull(loadExistingForWindow(convId, windowStartSeq)) { "无法读取完整会话，原始记录已不可用。" }
        }
        val windowMerged = envelope.toConversation(existing).copy(title = envelope.title, isPinned = envelope.isPinned)
        val fullNodes = if (windowStartSeq > Long.MIN_VALUE) {
            val earlier = storage.nodesInSeqRange(convId, Long.MIN_VALUE, windowStartSeq - 1L, limit = Int.MAX_VALUE)
            check(earlier.isNotEmpty()) { "无法读取更早的消息，不能完整导出。" }
            earlier.map { it.second } + windowMerged.messageNodes
        } else {
            windowMerged.messageNodes
        }
        val exported = blobCodec.resolve(windowMerged.copy(messageNodes = fullNodes), failOnUnreadable = false).conversation
        JsonInstant.encodeToString(exported)
    }

    @Throws(Throwable::class)
    suspend fun normalizeImport(document: String): String = withContext(Dispatchers.Default) {
        val root = desktopJson.parseToJsonElement(document).jsonObject
        val format = root["format"]?.jsonPrimitive?.contentOrNull
        val conversation = if (format != null) {
            require(format == "amber.mac.conversation.v1") { "Unsupported conversation export format" }
            val envelope = desktopJson.decodeFromJsonElement<DesktopConversation>(root.getValue("conversation"))
            envelope.toConversation().copy(title = envelope.title, isPinned = envelope.isPinned)
        } else {
            require(root.containsKey("messageNodes")) { "Not a canonical conversation document" }
            JsonInstant.decodeFromJsonElement<Conversation>(root)
        }
        desktopJson.encodeToString(DesktopConversation.from(conversation))
    }

    @Throws(Throwable::class)
    suspend fun delete(id: String) = withContext(Dispatchers.Default) { storage.deleteConversation(Uuid.parse(id)) }

    @Throws(Throwable::class)
    suspend fun updateMetadata(id: String, title: String?, pinned: Boolean?) = withContext(Dispatchers.Default) {
        storage.updateMetadata(Uuid.parse(id), title, pinned)
    }
}


private fun Conversation.selectedNodeIndex(messageId: String): Int {
    val target = Uuid.parse(messageId)
    val index = messageNodes.indexOfFirst { it.currentMessage.id == target }
    require(index >= 0) { "Message is no longer selected in this conversation" }
    return index
}

private fun Conversation.newAssistant(responseId: String): UIMessage {
    val target = Uuid.parse(responseId)
    require(messageNodes.none { node -> node.messages.any { it.id == target } }) { "A new reply requires a new message ID" }
    return UIMessage(id = target, role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text("")))
        .withDesktopState("streaming")
}

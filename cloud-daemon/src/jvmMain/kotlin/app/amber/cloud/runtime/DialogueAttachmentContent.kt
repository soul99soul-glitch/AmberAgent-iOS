package app.amber.cloud.runtime

import app.amber.ai.provider.Modality
import app.amber.ai.ui.MEDIA_METADATA_FILE_NAME_KEY
import app.amber.ai.ui.MEDIA_METADATA_FILE_SIZE_BYTES_KEY
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayStore
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.tasks.TaskWorkspace
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.util.Base64

internal class DialogueAttachmentContent(
    private val relay: RelayStore,
    private val workspace: TaskWorkspace,
    private val supportedModalities: () -> Set<Modality> = {
        setOf(Modality.IMAGE, Modality.AUDIO, Modality.VIDEO)
    },
) {
    fun forRouter(input: DialogueInput): List<UIMessagePart> = input.attachments.orEmpty().flatMap { attachment ->
        val item = attachment.relayId?.let(relay::getAcceptedAttachment)
        val name = label(attachment.filename, attachment.mimeType)
        val caption = attachment.caption?.let(CredentialRedactor::redact).orEmpty()
        val modalities = supportedModalities()
        val image = item?.let(::image)
        val video = item?.takeIf { Modality.VIDEO in modalities }?.let { video(it, name) }
        val audio = item?.takeIf { Modality.AUDIO in modalities }?.let { audio(it, name) }
        val isUnsupportedVideo = item != null && isVideoMime(item.mimeType) && video == null
        val isUnsupportedAudio = item != null && isAudioMime(item.mimeType) && audio == null
        val preview = item?.let(::textPreview)
        val description = when {
            item == null -> "[附件 $name 已过期或不可用，请用户重新发送]"
            preview != null -> "[附件 $name] $caption\n$preview"
            image != null -> "[附件 $name] $caption"
            video != null -> "[视频附件 $name] $caption"
            audio != null -> "[音频附件 $name] $caption"
            isUnsupportedVideo -> "[视频附件 $name] $caption\n当前云端模型暂不支持原生视频输入；如需用工具分析或转写，请将当前请求交给任务执行器。"
            isUnsupportedAudio -> "[音频附件 $name] $caption\n当前云端模型暂不支持原生音频输入；如需用工具转写或分析，请将当前请求交给任务执行器。"
            else -> "[文件 $name] $caption\n需要读取原件时，将当前请求交给任务执行器。"
        }
        listOfNotNull(UIMessagePart.Text(description), image, video, audio)
    }

    suspend fun forWorker(workItemId: String, input: DialogueInput): List<UIMessagePart> =
        input.attachments.orEmpty().flatMapIndexed { index, attachment ->
            val item = attachment.relayId?.let(relay::getAcceptedAttachment)
            val name = label(attachment.filename, attachment.mimeType)
            val caption = attachment.caption?.let(CredentialRedactor::redact).orEmpty()
            val modalities = supportedModalities()
            val image = item?.let(::image)
            val video = item?.takeIf { Modality.VIDEO in modalities }?.let { video(it, name) }
            val audio = item?.takeIf { Modality.AUDIO in modalities }?.let { audio(it, name) }
            when {
                item == null -> listOf(UIMessagePart.Text("[附件 $name 已过期或不可用，请用户重新发送]"))
                image != null -> listOf(UIMessagePart.Text("[附件 $name] $caption"), image)
                else -> {
                    val filename = name.substringAfterLast('/').substringAfterLast('\\')
                        .replace(UNSAFE_FILENAME, "_").trim('.').take(120).ifEmpty { "file" }
                    // Only the task sandbox writes this generated path. User filenames cannot select a directory.
                    val path = "attachments/${input.id}/${index + 1}-$filename"
                    val saved = try {
                        workspace.writeBytes(workItemId, path, bytes(item))
                        true
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        false
                    }
                    val modalityNote = when {
                        isVideoMime(item.mimeType) && video == null ->
                            "\n当前云端模型暂不支持原生视频输入，请通过任务目录内的文件路径使用工具处理。"
                        isAudioMime(item.mimeType) && audio == null ->
                            "\n当前云端模型暂不支持原生音频输入，请通过任务目录内的文件路径使用工具处理。"
                        else -> ""
                    }
                    val description = if (saved) "[附件 $name] $caption\n任务目录内的文件路径：$path$modalityNote"
                        else "[附件 $name] $caption\n原件未能写入任务目录。$modalityNote"
                    listOfNotNull(
                        UIMessagePart.Text(listOfNotNull(description, textPreview(item)).joinToString("\n")),
                        video,
                        audio,
                    )
                }
            }
        }

    private fun label(filename: String?, mime: String): String =
        CredentialRedactor.redact(filename ?: mime).replace('\n', ' ').replace('\r', ' ')

    private fun isVideoMime(mimeType: String): Boolean =
        mimeType.substringBefore(';').trim().startsWith("video/", ignoreCase = true)

    private fun isAudioMime(mimeType: String): Boolean =
        mimeType.substringBefore(';').trim().startsWith("audio/", ignoreCase = true)

    private fun image(item: RelayItemFull): UIMessagePart.Image? = item.dataBase64
        ?.takeIf { item.mimeType.startsWith("image/", ignoreCase = true) }
        ?.let { UIMessagePart.Image(url = "data:${item.mimeType.substringBefore(';').trim()};base64,$it") }

    private fun video(item: RelayItemFull, displayName: String): UIMessagePart.Video? {
        val b64 = item.dataBase64?.takeIf { isVideoMime(item.mimeType) } ?: return null
        val cleanMime = item.mimeType.substringBefore(';').trim().lowercase()
        return UIMessagePart.Video(
            url = "data:$cleanMime;base64,$b64",
            mime = cleanMime,
            metadata = buildJsonObject {
                put(MEDIA_METADATA_FILE_NAME_KEY, displayName)
                if (item.byteSize > 0L) put(MEDIA_METADATA_FILE_SIZE_BYTES_KEY, item.byteSize)
            },
        )
    }

    private fun audio(item: RelayItemFull, displayName: String): UIMessagePart.Audio? {
        val b64 = item.dataBase64?.takeIf { isAudioMime(item.mimeType) } ?: return null
        val cleanMime = item.mimeType.substringBefore(';').trim().lowercase()
        return UIMessagePart.Audio(
            url = "data:$cleanMime;base64,$b64",
            fileName = displayName,
            mime = cleanMime,
            metadata = buildJsonObject {
                put(MEDIA_METADATA_FILE_NAME_KEY, displayName)
                if (item.byteSize > 0L) put(MEDIA_METADATA_FILE_SIZE_BYTES_KEY, item.byteSize)
            },
        )
    }

    private fun bytes(item: RelayItemFull): ByteArray = item.dataBase64?.let { Base64.getDecoder().decode(it) }
        ?: item.text.orEmpty().encodeToByteArray()

    private fun textPreview(item: RelayItemFull): String? {
        val mime = item.mimeType.substringBefore(';').trim().lowercase()
        val extension = item.filename?.substringAfterLast('.', "")?.lowercase()
        if (!mime.startsWith("text/") && mime !in TEXT_TYPES && extension !in TEXT_EXTENSIONS &&
            (item.text == null || item.dataBase64 != null)) return null
        val encoded = item.dataBase64
        val data = if (encoded == null) item.text.orEmpty().take(MAX_TEXT_BYTES).encodeToByteArray()
            else Base64.getDecoder().decode(encoded.take(MAX_TEXT_BYTES / 3 * 4 + 4))
        val truncated = item.byteSize > MAX_TEXT_BYTES
        val out = CharBuffer.allocate(MAX_TEXT_BYTES)
        val decoder = Charsets.UTF_8.newDecoder()
        if (decoder.decode(ByteBuffer.wrap(data, 0, minOf(data.size, MAX_TEXT_BYTES)), out, !truncated).isError) return null
        val text = out.flip().toString().removePrefix("\uFEFF")
        if (text.isBlank() || text.any { it.isISOControl() && it !in "\t\n\r" }) return null
        return CredentialRedactor.redact(text) + if (truncated) "\n[仅显示前 8 KiB，原件可在任务执行器读取]" else ""
    }

    private companion object {
        const val MAX_TEXT_BYTES = 8 * 1024
        val UNSAFE_FILENAME = Regex("[^A-Za-z0-9._-]")
        val TEXT_TYPES = setOf("application/json", "application/xml", "application/yaml", "application/javascript")
        val TEXT_EXTENSIONS = setOf("txt", "md", "csv", "json", "jsonl", "yaml", "yml", "toml", "xml",
            "html", "css", "log", "swift", "kt", "py", "js", "ts", "sh", "sql")
    }
}

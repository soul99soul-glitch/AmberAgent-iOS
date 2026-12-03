package app.amber.cloud.runtime

import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayStore
import app.amber.cloud.orchestration.DialogueInput
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.tasks.TaskWorkspace
import kotlinx.coroutines.CancellationException
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.util.Base64

internal class DialogueAttachmentContent(private val relay: RelayStore, private val workspace: TaskWorkspace) {
    fun forRouter(input: DialogueInput): List<UIMessagePart> = input.attachments.orEmpty().flatMap { attachment ->
        val item = attachment.relayId?.let(relay::getAcceptedAttachment)
        val name = label(attachment.filename, attachment.mimeType)
        val caption = attachment.caption?.let(CredentialRedactor::redact).orEmpty()
        val image = item?.let(::image)
        val preview = item?.let(::textPreview)
        val description = when {
            item == null -> "[附件 $name 已过期或不可用，请用户重新发送]"
            preview != null -> "[附件 $name] $caption\n$preview"
            image != null -> "[附件 $name] $caption"
            else -> "[文件 $name] $caption\n需要读取原件时，将当前请求交给任务执行器。"
        }
        listOfNotNull(UIMessagePart.Text(description), image)
    }

    suspend fun forWorker(workItemId: String, input: DialogueInput): List<UIMessagePart> =
        input.attachments.orEmpty().flatMapIndexed { index, attachment ->
            val item = attachment.relayId?.let(relay::getAcceptedAttachment)
            val name = label(attachment.filename, attachment.mimeType)
            val caption = attachment.caption?.let(CredentialRedactor::redact).orEmpty()
            val image = item?.let(::image)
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
                    val description = if (saved) "[附件 $name] $caption\n任务目录内的文件路径：$path"
                        else "[附件 $name] $caption\n原件未能写入任务目录。"
                    listOf(UIMessagePart.Text(listOfNotNull(description, textPreview(item)).joinToString("\n")))
                }
            }
        }

    private fun label(filename: String?, mime: String): String =
        CredentialRedactor.redact(filename ?: mime).replace('\n', ' ').replace('\r', ' ')

    private fun image(item: RelayItemFull): UIMessagePart.Image? = item.dataBase64
        ?.takeIf { item.mimeType.startsWith("image/", ignoreCase = true) }
        ?.let { UIMessagePart.Image(url = "data:${item.mimeType.substringBefore(';').trim()};base64,$it") }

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

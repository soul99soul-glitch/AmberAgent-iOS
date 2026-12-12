package app.amber.cloud.config

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.CloudModelTimeoutException
import app.amber.cloud.security.CredentialRedactor
import kotlinx.coroutines.CancellationException

/** A provider may reflect its header in an error. Never carry configured literal keys into logs/history/model messages. */
internal fun credentialSafeModel(delegate: CloudModelClient, credentials: Collection<String?>): CloudModelClient {
    val literals = credentials.filterNotNull().filter(String::isNotBlank).sortedByDescending(String::length)
    fun safe(text: String): String = CredentialRedactor.redact(literals.fold(text) { value, key -> value.replace(key, CredentialRedactor.MASK) })
    fun safeFailure(error: Exception): Exception = when (error) {
        is CancellationException -> error
        is CloudModelTimeoutException -> CloudModelTimeoutException(error.attempts)
        else -> IllegalStateException(safe(error.message.orEmpty()))
    }
    fun part(value: UIMessagePart): UIMessagePart = when (value) {
        is UIMessagePart.Text -> value.copy(text = safe(value.text))
        is UIMessagePart.Reasoning -> value.copy(reasoning = safe(value.reasoning))
        is UIMessagePart.Tool -> value.copy(input = safe(value.input), output = value.output.map(::part))
        else -> value
    }
    fun message(value: UIMessage) = value.copy(parts = value.parts.map(::part))
    return object : CloudModelClient {
        override val mailDestination get() = delegate.mailDestination
        override val supportsBoundedOutput: Boolean
            get() = delegate.supportsBoundedOutput
        override val supportedMediaModalities
            get() = delegate.supportedMediaModalities

        override suspend fun generateReply(
            messages: List<UIMessage>,
            tools: List<app.amber.ai.core.Tool>,
        ): UIMessage {
            return try { message(delegate.generateReply(messages.map(::message), tools)) }
            catch (e: Exception) { throw safeFailure(e) }
        }

        override suspend fun generateReplyBounded(
            messages: List<UIMessage>,
            tools: List<app.amber.ai.core.Tool>,
            maxOutputTokens: Int,
        ): UIMessage {
            return try { message(delegate.generateReplyBounded(messages.map(::message), tools, maxOutputTokens)) }
            catch (e: Exception) { throw safeFailure(e) }
        }

        override suspend fun streamReply(
            messages: List<UIMessage>,
            tools: List<app.amber.ai.core.Tool>,
            onActivity: (app.amber.cloud.runtime.StreamActivity) -> Unit,
        ): UIMessage {
            return try { message(delegate.streamReply(messages.map(::message), tools, onActivity)) }
            catch (e: Exception) { throw safeFailure(e) }
        }
    }
}

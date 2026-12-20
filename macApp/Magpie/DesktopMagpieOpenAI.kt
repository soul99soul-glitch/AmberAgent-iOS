package app.amber.ai.provider.openai

import app.amber.ai.provider.ProviderSetting
import app.amber.ai.provider.TextGenerationParams
import app.amber.ai.ui.MessageChunk
import app.amber.ai.ui.UIMessage
import io.ktor.client.HttpClient
import io.ktor.client.engine.darwin.DarwinHttpRequestException
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.network.sockets.SocketTimeoutException
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.HttpSend
import io.ktor.client.plugins.plugin
import io.ktor.client.statement.HttpReceivePipeline
import io.ktor.http.Url
import io.ktor.http.encodedPath
import io.ktor.http.isSuccess
import io.ktor.http.takeFrom
import io.ktor.util.pipeline.PipelinePhase
import io.ktor.utils.io.InternalAPI
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import platform.Foundation.NSURLErrorCannotConnectToHost
import platform.Foundation.NSURLErrorCannotFindHost
import platform.Foundation.NSURLErrorDNSLookupFailed
import platform.Foundation.NSURLErrorNetworkConnectionLost
import platform.Foundation.NSURLErrorNotConnectedToInternet
import platform.Foundation.NSURLErrorTimedOut

/** Try each of the three routes at most once. Keep the original OpenAI codec and cancellable Job.
 * A Swift onChunk guard would miss a partial SSE frame or an incomplete non-streaming body. */
@OptIn(InternalAPI::class, kotlinx.cinterop.ExperimentalForeignApi::class)
class DesktopMagpieOpenAI(
    private val failed: (String, (String?) -> Unit) -> Unit,
) {
    private fun client(baseUrl: String): HttpClient {
        val client = HttpClient { followRedirects = false }
        // Ktor saves non-streaming bodies before execute() returns. Peek before SaveBody so a
        // disconnect during buffering cannot replay a response whose first byte already arrived.
        val firstByte = PipelinePhase("MagpieFirstByte")
        var committed = false
        client.receivePipeline.insertPhaseBefore(HttpReceivePipeline.Before, firstByte)
        client.receivePipeline.intercept(firstByte) { response ->
            committed = if (response.status.isSuccess()) response.rawContent.awaitContent(1)
                else response.status.value !in listOf(502, 503, 504)
        }
        client.plugin(HttpSend).intercept { request ->
            val path = request.url.encodedPath.removePrefix(Url(baseUrl).encodedPath)
            var endpoint = baseUrl
            val tried = mutableSetOf(baseUrl)
            repeat(3) { attempt ->
                currentCoroutineContext().ensureActive()
                val call = try {
                    execute(request).also { if (committed) return@intercept it }
                } catch (error: Exception) {
                    if (error is CancellationException) throw error
                    if (committed || !error.isConnectionFailure()) throw error
                    null
                }
                currentCoroutineContext().ensureActive()
                val next = suspendCancellableCoroutine<String?> { continuation ->
                    failed(endpoint) { continuation.resume(it) }
                }
                if (next == null || attempt == 2 || !tried.add(next)) {
                    return@intercept call ?: error("Magpie connection failed")
                }
                endpoint = next
                request.url.takeFrom(Url(next + path))
            }
            error("Magpie connection failed")
        }
        return client
    }

    private fun Exception.isConnectionFailure(): Boolean =
        generateSequence<Throwable>(this) { it.cause }.any { cause ->
            when (cause) {
                is HttpRequestTimeoutException, is SocketTimeoutException, is ConnectTimeoutException -> true
                is DarwinHttpRequestException -> cause.origin.code in listOf(
                    NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                    NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                )
                else -> false
            }
        }

    fun streamTextCancellable(
        providerSetting: ProviderSetting.OpenAI, messages: List<UIMessage>, params: TextGenerationParams,
        onChunk: (MessageChunk) -> Unit, onComplete: () -> Unit, onError: (Throwable) -> Unit,
    ): Job {
        val client = client(providerSetting.baseUrl)
        val job = OpenAIKmpProvider(client, client).streamTextCancellable(
            providerSetting, messages, params, onChunk, onComplete, onError,
        )
        job.invokeOnCompletion { client.close() }
        return job
    }

    @Throws(Throwable::class)
    suspend fun generateText(
        providerSetting: ProviderSetting.OpenAI, messages: List<UIMessage>, params: TextGenerationParams,
    ): MessageChunk = client(providerSetting.baseUrl).use {
        OpenAIKmpProvider(it, it).generateText(providerSetting, messages, params)
    }
}

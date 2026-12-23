package app.amber.cloud.tasks

import app.amber.cloud.orchestration.PrincipalPermissionException
import app.amber.cloud.runtime.blockError
import app.amber.cloud.runtime.toolFailure
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.PlaceholderCredentialException
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import java.io.Closeable
import java.net.StandardProtocolFamily
import java.net.UnixDomainSocketAddress
import java.nio.channels.Channels
import java.nio.channels.ServerSocketChannel
import java.nio.channels.SocketChannel
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicBoolean

/** One listener per foreground invocation. No daemon port, credentials or task-writable helper. */
internal class TaskToolBridge private constructor(
    val directory: Path,
    private val server: ServerSocketChannel,
    private val call: TaskToolCall,
) : Closeable {
    private val closed = AtomicBoolean()
    private val client = AtomicReference<SocketChannel>()
    private lateinit var listener: Job
    private val token = UUID.randomUUID().toString()
    @Volatile var failure: JsonObject? = null
        private set

    fun configure(env: MutableMap<String, String>) {
        env["PATH"] = "/amber-bridge:" + env["PATH"]
        env["AMBER_CALL_TOKEN"] = token
    }

    fun scrub(text: String) = text.replace(token, CredentialRedactor.MASK)

    private suspend fun serve(channel: SocketChannel) {
        val bytes = Channels.newInputStream(channel).readNBytes(131073)
        require(bytes.size <= 131072)
        val request = Json.parseToJsonElement(bytes.decodeToString()).jsonObject
        val answer = if (request.string("token") != token) blockError("invalid_token")
        else failure ?: try {
            currentCoroutineContext().ensureActive()
            val tool = request.string("tool")
            val args = request.getValue("args").jsonObject
            require(!tool.contains(token) && !args.toString().contains(token))
            val output = call(tool, args)
            if (output is JsonObject) toolFailure(output)?.let { if ("fatal" in it) failure = it }
            output
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) {
            if (e is PrincipalPermissionException || e is PlaceholderCredentialException)
                blockError("nested_call_failed").also { failure = it }
            else blockError(e.message ?: "tool_failed", fatal = false)
        }
        Channels.newOutputStream(channel).write(CredentialRedactor.redact(answer.toString()).toByteArray())
    }

    private suspend fun listen() {
        while (server.isOpen) {
            try {
                server.accept().use {
                    client.set(it)
                    currentCoroutineContext().ensureActive()
                    serve(it)
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { if (!server.isOpen) return }
            finally { client.set(null) }
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        listener.cancel()
        server.close()
        client.getAndSet(null)?.close()
        directory.toFile().deleteRecursively()
    }

    companion object {
        suspend fun open(call: TaskToolCall): TaskToolBridge {
            val directory = Files.createTempDirectory("amber-")
            try {
                val helper = directory.resolve("amber-tool")
                requireNotNull(TaskToolBridge::class.java.getResourceAsStream("/task-tools/amber-tool")).use {
                    Files.copy(it, helper)
                }
                Files.setPosixFilePermissions(helper, PosixFilePermissions.fromString("r-x------"))
                val socket = directory.resolve("call.sock")
                val server = ServerSocketChannel.open(StandardProtocolFamily.UNIX)
                try {
                    server.bind(UnixDomainSocketAddress.of(socket))
                    Files.setPosixFilePermissions(socket, PosixFilePermissions.fromString("rw-------"))
                    val bridge = TaskToolBridge(directory, server, call)
                    bridge.listener = CoroutineScope(currentCoroutineContext()).launch(Dispatchers.IO) { bridge.listen() }
                    return bridge
                } catch (t: Throwable) { server.close(); throw t }
            } catch (t: Throwable) { directory.toFile().deleteRecursively(); throw t }
        }
    }
}

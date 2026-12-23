package app.amber.cloud.tasks

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

typealias TaskToolCall = suspend (String, JsonObject) -> JsonElement

/** Created only from a live, authenticated Worker principal, never from model arguments. */
data class TaskCallContext(
    val workItemId: String,
    val agentId: String,
    val sessionId: String,
    val allowedTools: Set<String>,
    val nestedCall: TaskToolCall? = null,
)

class TaskCapabilityUnavailable(message: String) : IllegalStateException(message)

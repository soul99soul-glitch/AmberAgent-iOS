package app.amber.cloud.runtime

import app.amber.cloud.orchestration.OrchestrationHash
import app.amber.cloud.tasks.schema
import app.amber.cloud.tasks.string
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.*
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

internal class BlockPath(val names: List<String>) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<BlockPath>
}

internal fun blockError(error: String, fatal: Boolean = true) = buildJsonObject {
    put("ok", false)
    put("error", error)
    if (fatal) put("fatal", true)
}

internal val blockName = Regex("[a-zA-Z][a-zA-Z0-9_-]{0,54}")
internal val managementTools = setOf("recipes_list", "recipe_read", "recipe_write", "recipe_delete",
    "scripts_list", "script_read", "script_write", "script_delete")

/** Only daemon-owned storage, never mounted in a task. Returned JSON is an immutable execution snapshot. */
internal class CloudBlocks(private val root: File) {
    fun register(registry: CloudToolRegistry) {
        for (tool in managementTools) {
            val kind = tool.substringBefore('_').removeSuffix("s")
            val action = tool.substringAfter('_')
            val params = when (action) {
                "list" -> schema()
                "write" -> schema("""{"name":{"type":"string"},"$kind":{"type":"object"},"expected_hash":{"type":"string"}}""", "name", kind)
                "delete" -> schema("""{"name":{"type":"string"},"expected_hash":{"type":"string"}}""", "name", "expected_hash")
                else -> schema("""{"name":{"type":"string"}}""", "name")
            }
            val description = if (kind == "recipe") "amber.recipe.v2，inputs 类型或 {type,default}，1..24 步 {id,tool,arguments,when?,onError?,timeoutSeconds?}，单步超时 1..600 秒（默认 600），outputs 支持 \${step.id.output}。"
                else "amber.script.v1，runtime=shell，source 为脚本，stdin 读 JSON 入参，stdout 输出 JSON，stderr 日志。可用 amber-tool call 工具名 'JSON'。"
            registry.register(CloudToolDefinition(tool, "当前 Agent 的 $kind。$description 更新或删除需 expected_hash。",
                false, if (action in setOf("write","delete")) ToolEffect.SIDE_EFFECT else ToolEffect.PURE,
                parameters = params))
        }
    }

    private fun folder(agent: String, kind: String): File {
        require(Regex("[a-z][a-z0-9.-]{0,63}").matches(agent))
        return File(root, "$agent/${kind}s")
    }

    @Synchronized
    fun names(agent: String, kind: String): List<String> =
        folder(agent, kind).listFiles().orEmpty().filter { blockName.matches(it.name) && File(it, "$kind.json").isFile }
            .map { it.name }.sorted()

    @Synchronized
    fun read(agent: String, kind: String, name: String): JsonObject? {
        require(blockName.matches(name)) { "invalid_name" }
        val file = File(folder(agent, kind), "$name/$kind.json")
        if (!file.isFile) return null
        return Json.parseToJsonElement(file.readText()).jsonObject.takeUnless {
            kind == "recipe" && it["enabled"] == JsonPrimitive(false)
        }
    }

    @Synchronized
    fun manage(agent: String, tool: String, args: JsonObject, shell: Boolean): JsonObject {
        val kind = tool.substringBefore('_').removeSuffix("s")
        val action = tool.substringAfter('_')
        if (action == "list") return buildJsonObject {
            put("ok", true)
            val names = names(agent, kind)
            put("${kind}s", JsonArray(names.map(::JsonPrimitive)))
            if (kind == "script") put("runtimes", buildJsonArray { if (shell) add("shell") })
            put("tool_ids", buildJsonArray {
                if (kind == "recipe" || shell) names.forEach {
                    if (kind != "recipe" || read(agent, kind, it) != null) add("${kind}__$it")
                }
            })
        }
        val name = args.string("name")
        if (!blockName.matches(name)) return blockError("invalid_name", false)
        val file = File(folder(agent, kind), "$name/$kind.json")
        val backup = File(file.parentFile, "recipe.previous.json")
        val previous = if (file.exists()) file.readText() else null
        val hash = previous?.let(OrchestrationHash::sha256Hex)
        if (previous == null && action != "write") return blockError("not_found", false)
        if (action != "read" && args["expected_hash"]?.jsonPrimitive?.contentOrNull != hash)
            return blockError("hash_mismatch")
        if (action == "read") return buildJsonObject {
            put("ok", true); put(kind, Json.parseToJsonElement(previous!!)); put("hash", hash)
        }
        if (action == "delete") {
            if (kind == "recipe") Files.deleteIfExists(backup.toPath())
            Files.delete(file.toPath())
            return buildJsonObject { put("ok", true) }
        }
        val prior = previous?.let { Json.parseToJsonElement(it).jsonObject }
        val input = when (action) {
            "enable", "disable" -> requireNotNull(prior)
            "rollback" -> {
                if (!backup.isFile) return blockError("no_previous_version", false)
                Json.parseToJsonElement(backup.readText()).jsonObject
            }
            else -> args[kind] as? JsonObject ?: return blockError("invalid_$kind", false)
        }
        // A content update or rollback cannot implicitly re-enable a stopped recipe.
        val doc = when {
            kind != "recipe" -> input
            action == "enable" -> JsonObject(input - "enabled")
            action == "disable" || prior?.get("enabled") == JsonPrimitive(false) ->
                JsonObject(input + ("enabled" to JsonPrimitive(false)))
            action == "rollback" -> JsonObject(input - "enabled")
            else -> input
        }
        val text = doc.toString()
        if (text.toByteArray().size > 96_000 || ("name" in doc && doc.string("name") != name))
            return blockError("invalid_$kind", false)
        validateInputs(doc)
        if (kind == "recipe") validateRecipe(doc)
        else require(doc.string("schema") == "amber.script.v1" && doc.string("runtime") == "shell" &&
            (doc["source"] as? JsonPrimitive)?.isString == true && doc.string("source").isNotBlank()) { "invalid_script" }
        file.parentFile.mkdirs()
        if (text != previous) {
            if (kind == "recipe" && action in setOf("write", "rollback") && previous != null)
                atomicWrite(backup, previous)
            atomicWrite(file, text)
        }
        return buildJsonObject { put("ok", true); put("hash", OrchestrationHash.sha256Hex(text)) }
    }

    private fun atomicWrite(file: File, text: String) {
        val tmp = Files.createTempFile(file.parentFile.toPath(), file.name, ".tmp")
        try {
            Files.writeString(tmp, text)
            Files.move(tmp, file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally { Files.deleteIfExists(tmp) }
    }
}

private fun validateRecipe(doc: JsonObject) {
    require("enabled" !in doc || doc["enabled"] == JsonPrimitive(false) || doc["enabled"] == JsonPrimitive(true))
    require(doc.string("schema") == "amber.recipe.v2") { "invalid_schema" }
    val steps = doc.getValue("steps").jsonArray
    require(steps.size in 1..24) { "invalid_step_count" }
    val ids = mutableSetOf<String>()
    for (entry in steps) {
        val step = entry.jsonObject
        require(blockName.matches(step.string("id")) && ids.add(step.string("id"))) { "invalid_step_id" }
        require(Regex("[A-Za-z0-9_.-]{1,128}").matches(step.string("tool"))) { "invalid_tool" }
        require("onError" !in step || step.string("onError") in setOf("stop","continue")) { "invalid_onError" }
        step["when"]?.let { condition ->
            val valid = when (condition) {
                is JsonPrimitive -> condition.isString &&
                    binding.matchEntire(condition.content)?.let { path.matches(it.groupValues[1]) } == true
                is JsonObject -> condition.size == 1 && ((condition["eq"] as? JsonArray)?.size == 2 ||
                    (condition["nonEmpty"] as? JsonPrimitive)?.isString == true)
                else -> false
            }
            require(valid) { "invalid_when" }
        }
        step["timeoutSeconds"]?.let { seconds ->
            require(seconds is JsonPrimitive && !seconds.isString && seconds.intOrNull in 1..600) { "invalid_timeoutSeconds" }
        }
    }
}

private fun validateInputs(doc: JsonObject) {
    doc["inputs"]?.jsonObject?.forEach { (key, spec) ->
        require(blockName.matches(key)) { "invalid_input_name" }
        val type = if (spec is JsonObject) spec.string("type") else spec.jsonPrimitive.content
        require(type in setOf("object","array","string","integer","number","boolean")) { "invalid_input_type: $key" }
        if (spec is JsonObject) spec["default"]?.let { checkType(key, type, it) }
    }
}

private fun checkType(key: String, type: String, value: JsonElement) {
    require(when (type) {
        "object" -> value is JsonObject
        "array" -> value is JsonArray
        "string" -> value is JsonPrimitive && value.isString
        "integer" -> value is JsonPrimitive && !value.isString && value.longOrNull != null
        "number" -> value is JsonPrimitive && !value.isString && value.doubleOrNull?.isFinite() == true
        "boolean" -> value is JsonPrimitive && !value.isString && value.booleanOrNull != null
        else -> false
    }) { "invalid_input: $key" }
}

private val binding = Regex("""\$\{([^{}]+)}""")
private val path = Regex("""(?:input|step)(?:\.[\w-]+|\[\d+])+""")

private class Bindings(val root: JsonObject) {
    private fun lookup(match: MatchResult): JsonElement {
        val name = match.groupValues[1]
        require(path.matches(name)) { "invalid_binding: $name" }
        var value: JsonElement? = root
        for (part in name.replace("[", ".").replace("]", "").split('.')) {
            value = when (val current = value) {
                is JsonObject -> current[part]
                is JsonArray -> part.toIntOrNull()?.let(current::getOrNull)
                else -> null
            }
        }
        return value ?: throw Missing(name)
    }

    private class Missing(name: String) : IllegalArgumentException("missing_binding: $name")

    fun resolve(value: JsonElement): JsonElement = when (value) {
        is JsonObject -> JsonObject(value.mapValues { resolve(it.value) })
        is JsonArray -> JsonArray(value.map(::resolve))
        is JsonPrimitive -> if (!value.isString) value else binding.matchEntire(value.content)?.let(::lookup)
            ?: JsonPrimitive(binding.replace(value.content) {
                val found = lookup(it)
                (found as? JsonPrimitive)?.content ?: found.toString()
            })
    }

    private fun nonEmpty(value: JsonElement): Boolean = when (value) {
        JsonNull -> false
        is JsonArray -> value.isNotEmpty()
        is JsonObject -> value.isNotEmpty()
        is JsonPrimitive -> value.content.isNotEmpty()
    }

    fun matches(condition: JsonElement): Boolean = try {
        when {
            condition is JsonObject && "eq" in condition -> {
                val pair = resolve(condition.getValue("eq")).jsonArray
                pair[0] == pair[1]
            }
            condition is JsonObject -> nonEmpty(resolve(condition.getValue("nonEmpty")))
            else -> {
                val value = resolve(condition)
                if (value is JsonPrimitive && value != JsonNull && !value.isString)
                    value.booleanOrNull ?: (value.doubleOrNull != 0.0)
                else nonEmpty(value)
            }
        }
    } catch (_: Missing) { false }
}

internal suspend fun runRecipe(doc: JsonObject, args: JsonObject,
    call: suspend (String, JsonObject) -> JsonElement): JsonObject {
    validateRecipe(doc)
    val inputs = resolveInputs(doc, args)
    val results = linkedMapOf<String, JsonElement>()
    val bindings = Bindings(buildJsonObject { put("input", inputs); put("step", JsonObject(results)) })
    val skipped = mutableListOf<JsonElement>()
    val errors = linkedMapOf<String, JsonElement>()
    for (step in doc.getValue("steps").jsonArray.map { it.jsonObject }) {
        currentCoroutineContext().ensureActive()
        val id = step.string("id")
        var output: JsonElement = JsonNull
        if (step["when"]?.let(bindings::matches) == false) skipped += JsonPrimitive(id)
        else {
            val params = step["arguments"]?.let(bindings::resolve)?.jsonObject ?: JsonObject(emptyMap())
            val stepTimeoutMs = (step["timeoutSeconds"]?.jsonPrimitive?.long ?: 600L) * 1000
            output = withTimeoutOrNull(stepTimeoutMs) { call(step.string("tool"), params) }
                ?: return blockError("timeout")
            val result = output as? JsonObject
            val failure = result?.let(::toolFailure)
            if (failure != null) {
                val reason = failure.getValue("error")
                if ("fatal" in failure || step.string("onError") != "continue") return failure
                errors[id] = reason
                output = JsonNull
            }
        }
        results[id] = buildJsonObject { put("output", output) }
    }
    return buildJsonObject {
        put("ok", true); put("status", if (errors.isEmpty()) "ok" else "partial")
        put("outputs", doc["outputs"]?.let(bindings::resolve) ?: JsonObject(results))
        put("skipped", JsonArray(skipped)); put("errors", JsonObject(errors))
    }
}

internal fun resolveInputs(doc: JsonObject, args: JsonObject): JsonObject {
    val inputs = args.toMutableMap()
    doc["inputs"]?.jsonObject?.forEach { (key, spec) ->
        val type = if (spec is JsonObject) spec.string("type") else spec.jsonPrimitive.content
        val value = args[key] ?: (spec as? JsonObject)?.get("default") ?: throw IllegalArgumentException("missing_input: $key")
        checkType(key, type, value)
        inputs[key] = value
    }
    return JsonObject(inputs)
}

// The device relay can promote a remote status to error.code.
private val fatalStatuses = setOf(
    "denied", "cancelled", "expired", "stale", "outcome_unknown", "ledger_failed",
    "pending", "pending_confirmation", "unknown_after_action", "durability_failure", "timed_out", "timeout", "running",
)
private val fatalCodes = fatalStatuses + setOf(
    "cycle_detected", "depth_exceeded", "ledger_failure", "forbidden", "approval_required",
    "permission_denied", "device_timeout", "unauthorized", "call_cancelled", "call_failed", "egress_authorization_required",
)

// Explicit gate failures and indeterminate outcomes must also stop a script that ignores the CLI exit code.
internal fun toolFailure(result: JsonObject): JsonObject? {
    val status = (result["status"] as? JsonPrimitive)?.content
    val state = (result["state"] as? JsonPrimitive)?.content
    val error = result["error"]?.takeUnless { it == JsonNull }
    val code = (result["code"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        ?: ((error as? JsonObject)?.get("code") as? JsonPrimitive)?.contentOrNull
        ?: (error as? JsonPrimitive)?.contentOrNull
    val fatal = result["fatal"] == JsonPrimitive(true) || status in fatalStatuses ||
        state in setOf("timed_out","cancelled","outcome_unknown","running","input_pending") ||
        code in fatalCodes ||
        code?.endsWith("_denied") == true || code?.endsWith("_forbidden") == true
    if (!fatal && status == "completed") {
        val inner = result["result"] as? JsonObject
        if (inner != null) toolFailure(inner)?.let { return it }
    }
    val failed = status == "failed" || (status == "partial" && result["ok"] != JsonPrimitive(true))
    if (!fatal && !failed && error == null && result["ok"] != JsonPrimitive(false) &&
        (result["exitCode"] as? JsonPrimitive)?.intOrNull.let { it == null || it == 0 }) return null
    return blockError(code ?: error?.toString() ?: status ?: state ?: "step_failed", fatal)
}

package app.amber.cloud.orchestration

import app.amber.ai.core.InputSchema
import app.amber.ai.core.Tool
import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*

/** Host-only context captured at claim time. Never part of NativeTaskRequest or the model brief. */
@Serializable
data class ScheduledUiRun(
    val scheduleId: String,
    val slotEpochSec: Long,
    val revision: Int,
    val template: JsonObject?,
    val firstLayout: Boolean = template == null,
)

/** The read-only subset of Native v2. Tool input has flat nodes, sealed results have an id map. */
internal object ScheduledUi {
    const val ARGUMENT = "render_native_ui"
    private const val TEMPLATE_BYTES = 32 * 1024
    private const val SNAPSHOT_BYTES = 64 * 1024
    private val identifier = Regex("[A-Za-z][A-Za-z0-9_-]{0,47}")
    private val containers = setOf("Stack", "Grid", "Card")
    private val displays = setOf("Text", "Metric", "BadgeRow", "Timeline", "Callout")
    private val components = containers + displays
    private val styles = mapOf(
        "tone" to setOf("neutral", "accent", "positive", "warning", "danger"),
        "variant" to setOf("inline", "surface", "tinted", "outline"),
        "emphasis" to setOf("hero", "title", "body", "caption"),
        "style" to setOf("title", "subtitle", "body", "caption", "muted", "badge"),
        "axis" to setOf("vertical", "horizontal"),
        "icon" to setOf("spark","check","warning","info","trend_up","trend_down","calendar","clock","wallet",
            "heart","star","flame","bolt","map","book","list","sliders","chart","shield","tag"),
    )
    private val unsafeText = Regex("""(?i)</?[a-z][^>]*>|(?:file|smb|ftp)://|(?:vbscript|javascript):|data:\s*(?:image|audio|video|text|application)/|/(Users|home|private/var)/|PRIVATE KEY-----""")

    fun isSilent(text: String) = text.contains("[WATCH_SILENT]", ignoreCase = true)

    // Only short section labels survive automatic adoption. Render other headings for this run only.
    private val sectionLabel = Regex("""[\p{L} ]{1,12}""")
    fun reusable(layout: JsonObject) = layout.getValue("nodes").jsonArray.all {
        val node = it.jsonObject
        "subtitle" !in node && (node["title"]?.let { title -> sectionLabel.matches(title.string()) } ?: true)
    }

    private fun JsonElement.string(): String {
        require(this is JsonPrimitive && isString && content.isNotBlank() && !unsafeText.containsMatchIn(content))
        return content
    }

    private fun String.checkedId(): String {
        require(identifier.matches(this) && this !in setOf("constructor", "prototype") && !CredentialRedactor.isSensitiveKey(this))
        return this
    }

    private fun JsonObject.checkPayload(limit: Int) {
        require(toString().toByteArray().size <= limit && CredentialRedactor.redactJsonElement(this) == this)
    }

    private fun validateNodes(nodes: JsonArray): Map<String, String> {
        require(nodes.size in 1..64)
        val children = mutableMapOf<String, List<String>>()
        val bindings = linkedMapOf<String, String>()
        for (raw in nodes) {
            val node = raw.jsonObject
            val id = node.getValue("id").string().checkedId()
            val type = node.getValue("type").string()
            require(id !in children && type in components)
            val group = type in containers || (type == "Callout" && "children" in node)
            val keys = mutableSetOf("id", "type", "tone", "variant", "icon", "emphasis")
            if (group) {
                keys += "children"
                if (type == "Stack") keys += "axis"
                if (type == "Card") keys += listOf("title", "subtitle")
                if (type == "Callout") keys += "title"
                if (type == "Grid") {
                    keys += "columns"
                    node["columns"]?.let { require(it is JsonPrimitive && !it.isString && it.intOrNull in 1..3) }
                }
                children[id] = node.getValue("children").jsonArray.map { it.string() }.also { require(it.isNotEmpty()) }
            } else {
                children[id] = emptyList()
                if (type == "Callout") {
                    keys += "title"
                    require(id != "root" || "title" in node)
                }
                keys += listOf("label", "bind")
                if (type == "Text") keys += "style" // text overrides bind on some clients.
                if (type == "Metric") keys += listOf("format", "unit")
                val path = node.getValue("bind").string()
                require(path.startsWith("/data/"))
                val key = path.removePrefix("/data/").checkedId()
                val shape = when (type) {
                    "Timeline", "BadgeRow" -> type
                    else -> "scalar"
                }
                require(key !in bindings || bindings[key] == shape)
                bindings[key] = shape
            }
            require(node.keys.all { it in keys })
            for ((key, value) in node) {
                if (key == "children" || key == "columns") continue
                val text = value.string()
                styles[key]?.let { require(text in it) }
                if (key in setOf("title", "subtitle", "label", "unit", "format")) require(text.length <= 96)
            }
        }
        val seen = mutableSetOf<String>()
        fun visit(id: String, depth: Int) {
            require(depth <= 8 && seen.add(id))
            children.getValue(id).forEach { visit(it, depth + 1) }
        }
        visit("root", 1)
        require(seen.size == nodes.size && bindings.isNotEmpty())
        return bindings
    }

    private fun valueType(value: JsonElement, shape: String): String {
        if (shape == "scalar") {
            require(value is JsonPrimitive)
            return when {
                value.isString -> { value.string(); "string" }
                value.booleanOrNull != null -> "boolean"
                else -> { require(value.doubleOrNull?.isFinite() == true); "number" }
            }
        }
        for (entry in value.jsonArray) {
            if (shape != "Timeline" && entry is JsonPrimitive) {
                entry.string()
                continue
            }
            val item = entry.jsonObject
            val allowed = when (shape) {
                "Timeline" -> setOf("title", "start_at", "end_at", "all_day", "source")
                "BadgeRow" -> setOf("label", "tone", "icon")
                else -> error("Unsupported binding")
            }
            require(item.keys.all { it in allowed } && (if (shape == "BadgeRow") "label" else "title") in item)
            for ((key, field) in item) {
                if (key == "all_day") {
                    require(field is JsonPrimitive && !field.isString && field.booleanOrNull != null)
                } else {
                    val text = field.string()
                    styles[key]?.let { require(text in it) }
                }
            }
        }
        return "array"
    }

    fun template(input: JsonObject, data: JsonObject? = null): JsonObject {
        require(input.keys.all { it == "nodes" || it == "fields" })
        val nodes = input.getValue("nodes").jsonArray
        val bindings = validateNodes(nodes)
        if (data != null) require(data.keys == bindings.keys)
        val supplied = input["fields"]?.jsonArray
        val fields = supplied?.associate { raw ->
            val field = raw.jsonObject
            require(field.keys.all { it in setOf("key", "type", "description") })
            field["description"]?.let { require(it.string().length <= 120) }
            field.getValue("key").string() to field
        }
        if (fields != null) require(fields.size == supplied.size && fields.keys == bindings.keys)
        val normalized = bindings.map { (key, shape) ->
            val field = fields?.get(key)
            val declared = field?.get("type")?.string()
            val actual = data?.get(key)?.let { valueType(it, shape) }
            if (declared != null) {
                require(if (shape == "scalar") declared in setOf("string","boolean","number") else declared == "array")
                require(actual == null || declared == actual)
            }
            buildJsonObject {
                put("key", key)
                (declared ?: actual ?: "array".takeIf { shape != "scalar" })?.let { put("type", it) }
                field?.get("description")?.let { put("description", it) }
            }
        }
        val result = buildJsonObject { put("nodes", nodes); put("fields", JsonArray(normalized)) }
        input.checkPayload(TEMPLATE_BYTES)
        result.checkPayload(TEMPLATE_BYTES)
        return result
    }

    private fun surfaceId(workItemId: String) = "schedule-" + OrchestrationHash.sha256Hex(workItemId).take(32)

    fun seal(item: CloudWorkItemRecord, input: JsonObject): JsonObject {
        val run = requireNotNull(item.scheduledUi)
        require(input.keys == if (run.template == null) setOf("nodes", "data", "fallback") else setOf("data", "fallback"))
        val data = input.getValue("data").jsonObject
        val fallback = input.getValue("fallback").string()
        require(!isSilent(fallback))
        val layout = template(run.template ?: buildJsonObject { put("nodes", input.getValue("nodes")) }, data)
        val nodes = layout.getValue("nodes").jsonArray.associate {
            val node = it.jsonObject
            node.getValue("id").string() to JsonObject(node - "id")
        }
        return buildJsonObject {
            put("v", 2)
            put("mode", "native")
            put("root", "root")
            put("sourceMessageId", item.workItemId)
            put("surfaceId", surfaceId(item.workItemId))
            put("revision", 1)
            put("nodes", JsonObject(nodes))
            put("computed", buildJsonObject {})
            put("data", data)
            put("fallback", fallback)
        }.also { it.checkPayload(SNAPSHOT_BYTES) }
    }

    /** Validate stored data in isolation. Never look up the current schedule to display an old result. */
    fun layoutFrom(snapshot: JsonObject, workItemId: String): JsonObject {
        require(snapshot.keys == setOf("v","mode","root","sourceMessageId","surfaceId","revision","nodes","computed","data","fallback"))
        require(snapshot["v"] == JsonPrimitive(2) && snapshot["revision"] == JsonPrimitive(1))
        require(snapshot["mode"] == JsonPrimitive("native") && snapshot["root"] == JsonPrimitive("root"))
        require(snapshot["sourceMessageId"] == JsonPrimitive(workItemId))
        require(snapshot["surfaceId"] == JsonPrimitive(surfaceId(workItemId)))
        require(snapshot.getValue("computed").jsonObject.isEmpty())
        require(!isSilent(snapshot.getValue("fallback").string()))
        val nodes = snapshot.getValue("nodes").jsonObject.map { (id, node) ->
            require("id" !in node.jsonObject)
            JsonObject(node.jsonObject + ("id" to JsonPrimitive(id)))
        }
        val layout = template(buildJsonObject { put("nodes", JsonArray(nodes)) }, snapshot.getValue("data").jsonObject)
        snapshot.checkPayload(SNAPSHOT_BYTES)
        return layout
    }

    fun finishTool(tool: Tool, run: ScheduledUiRun): Tool {
        val schema = tool.parameters() as? InputSchema.Obj ?: return tool
        val fields = run.template?.get("fields")
        val help = if (fields == null) {
            "首次设计只读卡片，nodes 为扁平数组，id=root 为根，容器 children 引用 id，展示节点仅 bind=/data/字段名，禁用 text 和动作，所有当次实值仅放 data。动态标题用 Text 绑定，静态标题仅限简短栏目名。优先 Stack、Text、Timeline、Metric，最多64节点、8层。"
        } else "仅填本次字段，禁止重画或复用旧数据。字段清单 $fields"
        val card = buildJsonObject {
            put("type", "object")
            put("additionalProperties", false)
            putJsonObject("properties") {
                if (fields == null) putJsonObject("nodes") {
                    put("type", "array")
                    put("maxItems", 64)
                    putJsonObject("items") {
                        put("type", "object")
                        putJsonObject("properties") {
                            putJsonObject("id") { put("type", "string") }
                            putJsonObject("type") { put("type", "string"); put("enum", JsonArray(components.map(::JsonPrimitive))) }
                            putJsonObject("children") { put("type", "array"); putJsonObject("items") { put("type", "string") } }
                            for (key in listOf("bind", "label", "style", "title", "subtitle", "unit", "format")) {
                                putJsonObject(key) { put("type", "string"); put("maxLength", 96) }
                            }
                        }
                    }
                }
                putJsonObject("data") { put("type", "object") }
                putJsonObject("fallback") { put("type", "string") }
            }
            put("required", JsonArray((if (fields == null) listOf("nodes","data","fallback") else listOf("data","fallback")).map(::JsonPrimitive)))
        }
        return tool.copy(
            description = tool.description + "。定时任务成功且非静默时，可在本次结算中附带 render_native_ui 对象，仍须提供完整 Markdown summary 和可读 fallback。$help 时间轴数组项用 title、start_at、end_at。",
            parameters = { schema.copy(properties = JsonObject(schema.properties + (ARGUMENT to card))) },
        )
    }
}

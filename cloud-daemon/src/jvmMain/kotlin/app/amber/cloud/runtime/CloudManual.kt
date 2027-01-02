package app.amber.cloud.runtime

import app.amber.ai.core.InputSchema
import kotlinx.serialization.json.*

internal object CloudManual {
    const val REGULAR_OUTPUT_CHARS = 8_000
    const val MAX_OUTPUT_CHARS = 10_000
    const val hint = "遇到 Amber 用法、参数、多端差异或排障，先用 use_skill(name=amber-manual) 查目录，再按 path 读章。"
    private val chapter = Regex("references/[a-z0-9-]+[.]md")

    val tool = CloudToolDefinition(
        name = "use_skill",
        description = "只读 Amber 随包手册。name 固定为 amber-manual，省略 path 读 SKILL.md，或传目录中的 references/*.md。",
        highRisk = false,
        effect = ToolEffect.PURE,
        parameters = InputSchema.Obj(
            properties = Json.parseToJsonElement("""{"name":{"type":"string","enum":["amber-manual"]},"path":{"type":"string"}}""").jsonObject,
            required = listOf("name"),
            additionalProperties = false,
        ),
    ) { args ->
        if (args["name"] != JsonPrimitive("amber-manual")) return@CloudToolDefinition blockError("仅支持 amber-manual", false)
        val path = if ("path" in args) (args["path"] as? JsonPrimitive)?.takeIf { it.isString }?.content else "SKILL.md"
        if (path == null || (path != "SKILL.md" && !chapter.matches(path))) {
            return@CloudToolDefinition blockError("无效的手册路径", false)
        }
        val content = javaClass.getResourceAsStream("/amber-manual/$path")?.bufferedReader()?.use { it.readText() }
            ?: return@CloudToolDefinition blockError("手册章节不存在", false)
        buildJsonObject {
            put("ok", true)
            put("path", path)
            put("content", content)
        }
    }
}

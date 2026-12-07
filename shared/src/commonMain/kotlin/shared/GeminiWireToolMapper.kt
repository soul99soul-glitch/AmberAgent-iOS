package shared

import app.amber.ai.core.InputSchema
import app.amber.ai.core.Tool
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put

/**
 * Gemini wire-format helpers for the native Swift Gemini provider
 * (`IOSGeminiProvider`, shared by iOS and macOS via `desktop-shared`).
 *
 * Swift cannot easily serialize the KMP [InputSchema] (kotlinx JsonObject
 * doesn't bridge to a JSON text representation), so the functionDeclarations
 * JSON is produced here and handed over as a JSON string that Swift feeds
 * through JSONSerialization before merging into the request body.
 */
object GeminiWireToolMapper {

    /**
     * Serializes [tools] into the Gemini `functionDeclarations` array JSON:
     * `[{"name":..., "description":..., "parameters": {"type":"object",
     * "properties":..., "required":[...]}}]`.
     *
     * Normalize to the Schema fields shared by Gemini transports. The protobuf
     * `type` is scalar, while built-in and MCP tools can declare array types.
     * Use `parametersJsonSchema` for open objects, such as MCP's argument map.
     */
    fun functionDeclarationsJson(tools: List<Tool>): String {
        val array = buildJsonArray {
            tools.forEach { tool ->
                add(buildJsonObject {
                    put("name", tool.name)
                    put("description", tool.description)
                    val schema = tool.parameters()
                    if (schema is InputSchema.Obj && schema.properties.isNotEmpty()) {
                        val normalized = normalizeSchemaNode(buildJsonObject {
                            put("type", "object")
                            put("properties", schema.properties)
                            schema.required?.let { required ->
                                put("required", buildJsonArray { required.forEach { add(it) } })
                            }
                        })
                        if (containsOpenObject(normalized)) {
                            put("parametersJsonSchema", asJsonSchema(normalized))
                        } else {
                            put("parameters", normalized)
                        }
                    }
                })
            }
        }
        return array.toString()
    }

    private val GEMINI_VALID_SCALAR_TYPES = setOf(
        "string",
        "number",
        "integer",
        "boolean",
        "array",
        "object",
    )

    private data class ResolvedType(
        val type: String?,
        val nullable: Boolean,
    )

    private fun containsOpenObject(node: JsonObject): Boolean = when (node["type"]) {
        JsonPrimitive("object") -> {
            val properties = node["properties"] as? JsonObject
            properties.isNullOrEmpty() || properties.values.any { containsOpenObject(it as JsonObject) }
        }
        JsonPrimitive("array") -> containsOpenObject(node.getValue("items") as JsonObject)
        else -> false
    }

    private fun asJsonSchema(node: JsonObject): JsonObject = buildJsonObject {
        for ((key, value) in node) {
            when (key) {
                "nullable" -> Unit
                "type" -> put(key, if (node["nullable"] == JsonPrimitive(true)) {
                    JsonArray(listOf(value, JsonPrimitive("null")))
                } else value)
                "properties" -> put(key, JsonObject(
                    (value as JsonObject).mapValues { (_, property) -> asJsonSchema(property as JsonObject) },
                ))
                "items" -> put(key, asJsonSchema(value as JsonObject))
                else -> put(key, value)
            }
        }
        if (node["type"] == JsonPrimitive("object") && (node["properties"] as? JsonObject).isNullOrEmpty()) {
            put("additionalProperties", true)
        }
    }

    private fun normalizeSchemaNode(node: JsonObject): JsonObject {
        val union = (node["anyOf"] as? JsonArray) ?: (node["oneOf"] as? JsonArray)
        if (union != null) {
            return normalizeSchemaNode(flattenUnion(node, union))
        }

        val resolvedType = resolveType(node["type"])
        val rawProperties = node["properties"] as? JsonObject
        val rawItems = node["items"]
        val finalType = resolvedType.type ?: when {
            rawProperties != null -> "object"
            rawItems != null -> "array"
            else -> "string"
        }
        val isNullable = resolvedType.nullable || node["nullable"] == JsonPrimitive(true)

        return buildJsonObject {
            put("type", finalType)
            (node["description"] as? JsonPrimitive)
                ?.takeIf { it.isString }
                ?.let { put("description", it) }
            if (isNullable) {
                put("nullable", true)
            }

            if (finalType == "object") {
                val normalizedProperties = rawProperties?.let { props ->
                    // Property keys are user parameter names (e.g. "type", "format", "default"):
                    // never filter them; only normalize each property's schema value.
                    JsonObject(props.mapValues { (_, propSchema) ->
                        when (propSchema) {
                            is JsonObject -> normalizeSchemaNode(propSchema)
                            else -> fallbackStringSchema()
                        }
                    })
                }
                if (normalizedProperties != null) {
                    put("properties", normalizedProperties)
                }
                val propertyKeys = normalizedProperties?.keys.orEmpty()
                val filteredRequired = (node["required"] as? JsonArray)
                    ?.mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.contentOrNull }
                    ?.filter { it in propertyKeys }
                    ?.distinct()
                    .orEmpty()
                if (filteredRequired.isNotEmpty()) {
                    put("required", JsonArray(filteredRequired.map(::JsonPrimitive)))
                }
            } else if (finalType == "array") {
                put("items", normalizeArrayItems(rawItems))
            }
        }
    }

    private fun flattenUnion(node: JsonObject, union: JsonArray): JsonObject {
        var hasNullBranch = false
        var primaryBranch: JsonObject? = null
        for (entry in union) {
            if (isNullSchemaBranch(entry)) {
                hasNullBranch = true
            } else if (primaryBranch == null && entry is JsonObject) {
                primaryBranch = entry
            }
        }

        val outerDescription = (node["description"] as? JsonPrimitive)
            ?.takeIf { it.isString }
            ?.contentOrNull
            ?.takeIf { it.isNotEmpty() }

        return buildJsonObject {
            for ((key, value) in node) {
                if (key != "anyOf" && key != "oneOf") {
                    put(key, value)
                }
            }
            if (primaryBranch != null) {
                for ((key, value) in primaryBranch) {
                    if (key == "description" && outerDescription != null) continue
                    put(key, value)
                }
            }
            if (hasNullBranch ||
                node["nullable"] == JsonPrimitive(true) ||
                primaryBranch?.get("nullable") == JsonPrimitive(true)
            ) {
                put("nullable", true)
            }
        }
    }

    private fun isNullSchemaBranch(element: JsonElement): Boolean {
        val obj = element as? JsonObject ?: return false
        if (obj["type"] == null && obj["const"] is JsonNull) return true
        return when (val type = obj["type"]) {
            is JsonPrimitive -> type.isString && type.content.equals("null", ignoreCase = true)
            is JsonArray -> type.isNotEmpty() && type.all { item ->
                item is JsonPrimitive && item.isString && item.content.equals("null", ignoreCase = true)
            }
            else -> false
        }
    }

    private fun resolveType(rawType: JsonElement?): ResolvedType = when (rawType) {
        is JsonPrimitive -> {
            val value = rawType.takeIf { it.isString }?.content?.lowercase()
            when {
                value == "null" -> ResolvedType(type = "string", nullable = true)
                value in GEMINI_VALID_SCALAR_TYPES -> ResolvedType(type = value, nullable = false)
                else -> ResolvedType(type = null, nullable = false)
            }
        }
        is JsonArray -> {
            var sawNull = false
            var primary: String? = null
            for (item in rawType) {
                val value = (item as? JsonPrimitive)?.takeIf { it.isString }?.content?.lowercase() ?: continue
                if (value == "null") {
                    sawNull = true
                } else if (primary == null && value in GEMINI_VALID_SCALAR_TYPES) {
                    primary = value
                }
            }
            ResolvedType(type = primary ?: "string", nullable = sawNull)
        }
        else -> ResolvedType(type = null, nullable = false)
    }

    private fun normalizeArrayItems(rawItems: JsonElement?): JsonObject = when (rawItems) {
        is JsonObject -> normalizeSchemaNode(rawItems)
        is JsonArray -> {
            val firstObj = rawItems.firstOrNull { it is JsonObject } as? JsonObject
            if (firstObj != null) normalizeSchemaNode(firstObj) else fallbackStringSchema()
        }
        else -> fallbackStringSchema()
    }

    private fun fallbackStringSchema(): JsonObject = buildJsonObject {
        put("type", "string")
    }
}

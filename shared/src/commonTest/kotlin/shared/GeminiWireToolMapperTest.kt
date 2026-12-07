package shared

import app.amber.ai.core.InputSchema
import app.amber.ai.core.Tool
import app.amber.ai.core.createMcpCallToolDeclaration
import app.amber.ai.core.iosToolDeclarationNames
import app.amber.ai.core.iosToolDeclarations
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class GeminiWireToolMapperTest {
    private val json = Json

    @Test
    fun functionDeclarationsCarryNameDescriptionAndObjectSchema() {
        val tool = Tool(
            name = "search_web",
            description = "Search the web",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        put("query", buildJsonObject { put("type", "string") })
                    },
                    required = listOf("query"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val declarations = json.parseToJsonElement(raw).jsonArray
        assertEquals(1, declarations.size)
        val declaration = declarations.first().jsonObject
        assertEquals("search_web", declaration["name"]?.jsonPrimitive?.content)
        assertEquals("Search the web", declaration["description"]?.jsonPrimitive?.content)
        val parameters = declaration["parameters"]!!.jsonObject
        assertEquals("object", parameters["type"]?.jsonPrimitive?.content)
        assertTrue(parameters["properties"]!!.jsonObject.containsKey("query"))
        assertEquals(listOf("query"), parameters["required"]!!.jsonArray.map { it.jsonPrimitive.content })
    }

    @Test
    fun functionDeclarationsOmitParametersWhenSchemaIsNull() {
        val tool = Tool(
            name = "tools_list",
            description = "List tools",
            parameters = { null },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val declaration = json.parseToJsonElement(raw).jsonArray.first().jsonObject
        assertFalse(declaration.containsKey("parameters"))
    }

    @Test
    fun noArgumentToolsOmitParametersAndOpenObjectArgumentsUseJsonSchema() {
        val noArguments = Tool(
            name = "no_arguments",
            description = "No arguments",
            parameters = { InputSchema.Obj(properties = buildJsonObject {}) },
            execute = { emptyList() },
        )
        val declarations = json.parseToJsonElement(
            GeminiWireToolMapper.functionDeclarationsJson(listOf(noArguments, createMcpCallToolDeclaration())),
        ).jsonArray.map { it.jsonObject }

        assertNull(declarations[0]["parameters"])
        assertNull(declarations[0]["parametersJsonSchema"])
        assertNull(declarations[1]["parameters"])
        val schema = declarations[1]["parametersJsonSchema"]!!.jsonObject
        assertEquals("object", schema["type"]!!.jsonPrimitive.content)
        val arguments = schema["properties"]!!.jsonObject["arguments"]!!.jsonObject
        assertEquals("object", arguments["type"]!!.jsonPrimitive.content)
        assertEquals(JsonPrimitive(true), arguments["additionalProperties"])
        assertEquals(listOf("server", "tool"), schema["required"]!!.jsonArray.map { it.jsonPrimitive.content })
    }

    @Test
    fun emptyToolListYieldsEmptyArray() {
        assertEquals("[]", GeminiWireToolMapper.functionDeclarationsJson(emptyList()))
    }

    @Test
    fun functionDeclarationsPreserveKeywordNamesInPropertyMaps() {
        val tool = Tool(
            name = "mcp__demo__format",
            description = "Choose an output format",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        listOf("format", "enum", "const", "additionalProperties", "exclusiveMinimum", "exclusiveMaximum")
                            .forEach { name ->
                                put(name, buildJsonObject {
                                    put("type", "string")
                                    put("format", "uuid")
                                })
                            }
                        put("options", buildJsonObject {
                            put("type", "object")
                            put("properties", buildJsonObject {
                                put("format", buildJsonObject {
                                    put("type", "string")
                                    put("enum", buildJsonArray { add(JsonPrimitive("json")) })
                                })
                            })
                            put("required", buildJsonArray { add(JsonPrimitive("format")) })
                            put("additionalProperties", false)
                        })
                        put("records", buildJsonObject {
                            put("type", "array")
                            put("items", buildJsonObject {
                                put("type", "object")
                                put("properties", buildJsonObject {
                                    put("enum", buildJsonObject {
                                        put("type", "integer")
                                        put("exclusiveMinimum", 0)
                                    })
                                })
                                put("required", buildJsonArray { add(JsonPrimitive("enum")) })
                            })
                        })
                    },
                    required = listOf("format", "options", "records"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val parameters = json.parseToJsonElement(raw).jsonArray.single().jsonObject.getValue("parameters")

        assertEquals(
            json.parseToJsonElement("""{
                "type":"object",
                "properties":{
                    "format":{"type":"string"},
                    "enum":{"type":"string"},
                    "const":{"type":"string"},
                    "additionalProperties":{"type":"string"},
                    "exclusiveMinimum":{"type":"string"},
                    "exclusiveMaximum":{"type":"string"},
                    "options":{"type":"object","properties":{"format":{"type":"string"}},"required":["format"]},
                    "records":{"type":"array","items":{"type":"object","properties":{"enum":{"type":"integer"}},"required":["enum"]}}
                },
                "required":["format","options","records"]
            }"""),
            parameters,
        )
    }

    @Test
    fun functionDeclarationsStripGeminiUnsupportedSchemaKeywordsRecursively() {
        // Mirrors the Android wire path: MCP-sourced schemas pass keywords such as
        // const/format/enum through verbatim, and the Gemini REST schema rejects
        // them (400 INVALID_ARGUMENT), so the mapper must strip them recursively.
        val tool = Tool(
            name = "mcp__demo__tool",
            description = "Demo tool",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        put(
                            "name",
                            buildJsonObject {
                                put("type", "string")
                                put("format", "uuid")
                                put("const", "fixed")
                            },
                        )
                        put(
                            "choice",
                            buildJsonObject {
                                put("type", "string")
                                put("enum", buildJsonArray {
                                    add(JsonPrimitive("a"))
                                    add(JsonPrimitive("b"))
                                })
                            },
                        )
                        put(
                            "range",
                            buildJsonObject {
                                put("type", "number")
                                put("exclusiveMinimum", 0)
                                put("exclusiveMaximum", 10)
                                put("additionalProperties", false)
                            },
                        )
                        put("tags", buildJsonObject {
                            put("type", "array")
                            put("items", buildJsonObject {
                                put("type", "string")
                                put("format", "date-time")
                            })
                        })
                    },
                    required = listOf("name"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val parameters = json.parseToJsonElement(raw).jsonArray.first().jsonObject["parameters"]!!.jsonObject

        // Supported keys survive at the top level and nested levels.
        assertEquals("object", parameters["type"]?.jsonPrimitive?.content)
        assertEquals(listOf("name"), parameters["required"]!!.jsonArray.map { it.jsonPrimitive.content })
        val props = parameters["properties"]!!.jsonObject
        assertEquals("string", props["name"]!!.jsonObject["type"]?.jsonPrimitive?.content)
        assertEquals("array", props["tags"]!!.jsonObject["type"]?.jsonPrimitive?.content)
        assertEquals(
            "string",
            props["tags"]!!.jsonObject["items"]!!.jsonObject["type"]?.jsonPrimitive?.content,
        )

        // Unsupported keywords are gone everywhere, including nested levels.
        val unsupported = setOf(
            "const", "exclusiveMaximum", "exclusiveMinimum", "format", "additionalProperties", "enum",
        )
        fun assertNoUnsupportedKeys(element: JsonElement, path: String) {
            when (element) {
                is JsonObject -> element.forEach { (key, value) ->
                    assertFalse(
                        key in unsupported,
                        "unsupported key \"$key\" at $path",
                    )
                    assertNoUnsupportedKeys(value, "$path.$key")
                }
                is JsonArray -> element.forEachIndexed { index, value ->
                    assertNoUnsupportedKeys(value, "$path[$index]")
                }
                else -> Unit
            }
        }
        assertNoUnsupportedKeys(parameters, "parameters")
    }

    @Test
    fun arrayTypedSchemaTypeNormalizesToScalarAndNullable() {
        val tool = Tool(
            name = "nullable_types",
            description = "Array type variants",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        put("nullable_str", buildJsonObject {
                            put("type", buildJsonArray { add("string"); add("null") })
                            put("description", "Optional string")
                        })
                        put("null_first_obj", buildJsonObject {
                            put("type", buildJsonArray { add("null"); add("object") })
                            put("properties", buildJsonObject {
                                put("radius", buildJsonObject {
                                    put("type", buildJsonArray { add("number"); add("null") })
                                })
                            })
                        })
                        put("union_int_str", buildJsonObject {
                            put("type", buildJsonArray { add("integer"); add("string") })
                        })
                        put("only_null", buildJsonObject {
                            put("type", buildJsonArray { add("null") })
                        })
                        put("empty_type_array", buildJsonObject {
                            put("type", buildJsonArray {})
                        })
                        put("nested_items", buildJsonObject {
                            put("type", buildJsonArray { add("array"); add("null") })
                            put("items", buildJsonObject {
                                put("type", buildJsonArray { add("boolean"); add("null") })
                            })
                        })
                    },
                    required = listOf("nullable_str", "union_int_str"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val props = json.parseToJsonElement(raw).jsonArray.single().jsonObject["parameters"]!!.jsonObject["properties"]!!.jsonObject

        val nullableStr = props["nullable_str"]!!.jsonObject
        assertEquals("string", nullableStr["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, nullableStr["nullable"]?.jsonPrimitive?.booleanOrNull)
        assertEquals("Optional string", nullableStr["description"]?.jsonPrimitive?.contentOrNull)

        val nullFirstObj = props["null_first_obj"]!!.jsonObject
        assertEquals("object", nullFirstObj["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, nullFirstObj["nullable"]?.jsonPrimitive?.booleanOrNull)
        val radius = nullFirstObj["properties"]!!.jsonObject["radius"]!!.jsonObject
        assertEquals("number", radius["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, radius["nullable"]?.jsonPrimitive?.booleanOrNull)

        val unionIntStr = props["union_int_str"]!!.jsonObject
        assertEquals("integer", unionIntStr["type"]?.jsonPrimitive?.contentOrNull)
        assertNull(unionIntStr["nullable"])

        val onlyNull = props["only_null"]!!.jsonObject
        assertEquals("string", onlyNull["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, onlyNull["nullable"]?.jsonPrimitive?.booleanOrNull)

        val emptyArray = props["empty_type_array"]!!.jsonObject
        assertEquals("string", emptyArray["type"]?.jsonPrimitive?.contentOrNull)
        assertNull(emptyArray["nullable"])

        val nestedItems = props["nested_items"]!!.jsonObject
        assertEquals("array", nestedItems["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, nestedItems["nullable"]?.jsonPrimitive?.booleanOrNull)
        val itemSchema = nestedItems["items"]!!.jsonObject
        assertEquals("boolean", itemSchema["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, itemSchema["nullable"]?.jsonPrimitive?.booleanOrNull)
    }

    @Test
    fun anyOfAndOneOfUnionsFlattenRecursivelyAndPreserveDescription() {
        val tool = Tool(
            name = "mcp__pydantic__tool",
            description = "Pydantic/Zod style unions",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        put("callback_url", buildJsonObject {
                            put("anyOf", buildJsonArray {
                                add(buildJsonObject {
                                    put("type", "string")
                                    put("format", "uri")
                                    put("minLength", 1)
                                    put("description", "Branch description")
                                })
                                add(buildJsonObject { put("type", "null") })
                            })
                            put("description", "Outer callback URL description")
                            put("default", JsonNull)
                            put("title", "CallbackUrl")
                        })
                        put("filter", buildJsonObject {
                            put("oneOf", buildJsonArray {
                                add(buildJsonObject { put("type", "null") })
                                add(buildJsonObject {
                                    put("type", "object")
                                    put("description", "Branch filter description")
                                    put("properties", buildJsonObject {
                                        put("type", buildJsonObject {
                                            put("type", buildJsonArray { add("string"); add("null") })
                                            put("pattern", "^[a-z]+$")
                                        })
                                    })
                                    put("required", buildJsonArray { add("type"); add("ghost") })
                                    put("additionalProperties", false)
                                })
                            })
                        })
                        put("multi_union", buildJsonObject {
                            put("anyOf", buildJsonArray {
                                add(buildJsonObject { put("type", "integer"); put("minimum", 0) })
                                add(buildJsonObject { put("type", "string") })
                            })
                        })
                        put("items_with_anyof", buildJsonObject {
                            put("type", "array")
                            put("items", buildJsonObject {
                                put("anyOf", buildJsonArray {
                                    add(buildJsonObject { put("type", "number") })
                                    add(buildJsonObject { put("type", "null") })
                                })
                            })
                        })
                        put("null_only_anyof", buildJsonObject {
                            put("anyOf", buildJsonArray {
                                add(buildJsonObject { put("type", "null") })
                            })
                        })
                    },
                    required = listOf("callback_url"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val parameters = json.parseToJsonElement(raw).jsonArray.single().jsonObject["parameters"]!!.jsonObject
        val props = parameters["properties"]!!.jsonObject

        val callbackUrl = props["callback_url"]!!.jsonObject
        assertEquals("string", callbackUrl["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, callbackUrl["nullable"]?.jsonPrimitive?.booleanOrNull)
        assertEquals("Outer callback URL description", callbackUrl["description"]?.jsonPrimitive?.contentOrNull)
        assertFalse(callbackUrl.containsKey("anyOf"))
        assertFalse(callbackUrl.containsKey("format"))
        assertFalse(callbackUrl.containsKey("default"))
        assertFalse(callbackUrl.containsKey("title"))

        val filter = props["filter"]!!.jsonObject
        assertEquals("object", filter["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, filter["nullable"]?.jsonPrimitive?.booleanOrNull)
        assertEquals("Branch filter description", filter["description"]?.jsonPrimitive?.contentOrNull)
        assertFalse(filter.containsKey("oneOf"))
        val filterTypeProp = filter["properties"]!!.jsonObject["type"]!!.jsonObject
        assertEquals("string", filterTypeProp["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, filterTypeProp["nullable"]?.jsonPrimitive?.booleanOrNull)
        assertFalse(filterTypeProp.containsKey("pattern"))
        assertEquals(listOf("type"), filter["required"]!!.jsonArray.map { it.jsonPrimitive.content })

        val multiUnion = props["multi_union"]!!.jsonObject
        assertEquals("integer", multiUnion["type"]?.jsonPrimitive?.contentOrNull)
        assertNull(multiUnion["nullable"])
        assertFalse(multiUnion.containsKey("minimum"))

        val itemsWithAnyOf = props["items_with_anyof"]!!.jsonObject
        assertEquals("array", itemsWithAnyOf["type"]?.jsonPrimitive?.contentOrNull)
        val innerItem = itemsWithAnyOf["items"]!!.jsonObject
        assertEquals("number", innerItem["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, innerItem["nullable"]?.jsonPrimitive?.booleanOrNull)

        val nullOnly = props["null_only_anyof"]!!.jsonObject
        assertEquals("string", nullOnly["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, nullOnly["nullable"]?.jsonPrimitive?.booleanOrNull)
    }

    @Test
    fun stripsMcpKeywordsPreservesParameterNamesFixesMissingItemsAndDirtyRequired() {
        val tool = Tool(
            name = "mcp__complex__schema",
            description = "MCP extended keywords and edge cases",
            parameters = {
                InputSchema.Obj(
                    properties = buildJsonObject {
                        put("type", buildJsonObject {
                            put("\$schema", "https://json-schema.org/draft/2020-12/schema")
                            put("\$id", "https://example.com/type")
                            put("\$defs", buildJsonObject { put("A", buildJsonObject { put("type", "string") }) })
                            put("definitions", buildJsonObject { put("B", buildJsonObject { put("type", "string") }) })
                            put("\$ref", "#/\$defs/A")
                            put("type", buildJsonArray { add("string"); add("null") })
                            put("default", "auto")
                            put("examples", buildJsonArray { add("auto") })
                            put("title", "Type Field")
                            put("pattern", "^[a-z]+$")
                            put("minLength", 1)
                            put("maxLength", 32)
                            put("const", "auto")
                        })
                        put("format", buildJsonObject {
                            put("type", "string")
                            put("format", "uuid")
                        })
                        put("default", buildJsonObject {
                            put("type", "number")
                            put("default", 1)
                            put("minimum", 0)
                            put("maximum", 100)
                            put("exclusiveMinimum", 0)
                            put("exclusiveMaximum", 100)
                        })
                        put("bare_array", buildJsonObject {
                            put("type", "array")
                            put("minItems", 1)
                            put("maxItems", 5)
                            put("uniqueItems", true)
                            put("description", "Array missing items")
                        })
                        put("tuple_array", buildJsonObject {
                            put("type", "array")
                            put("items", buildJsonArray {
                                add(buildJsonObject {
                                    put("type", "integer")
                                    put("minimum", 1)
                                })
                            })
                        })
                    },
                    required = listOf("type", "format", "default", "missing_field", "type"),
                )
            },
            execute = { emptyList() },
        )

        val raw = GeminiWireToolMapper.functionDeclarationsJson(listOf(tool))
        val parameters = json.parseToJsonElement(raw).jsonArray.single().jsonObject["parameters"]!!.jsonObject
        assertGeminiSchemaValid(parameters, "parameters")

        val props = parameters["properties"]!!.jsonObject
        assertTrue(props.containsKey("type"))
        assertTrue(props.containsKey("format"))
        assertTrue(props.containsKey("default"))

        assertEquals("string", props["type"]!!.jsonObject["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, props["type"]!!.jsonObject["nullable"]?.jsonPrimitive?.booleanOrNull)
        assertEquals(setOf("type", "nullable"), props["type"]!!.jsonObject.keys)

        assertEquals(setOf("type"), props["format"]!!.jsonObject.keys)
        assertEquals(setOf("type"), props["default"]!!.jsonObject.keys)

        val bareArray = props["bare_array"]!!.jsonObject
        assertEquals("array", bareArray["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals("Array missing items", bareArray["description"]?.jsonPrimitive?.contentOrNull)
        assertEquals("string", bareArray["items"]!!.jsonObject["type"]?.jsonPrimitive?.contentOrNull)

        val tupleArray = props["tuple_array"]!!.jsonObject
        assertEquals("array", tupleArray["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals("integer", tupleArray["items"]!!.jsonObject["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(setOf("type"), tupleArray["items"]!!.jsonObject.keys)

        assertEquals(
            listOf("type", "format", "default"),
            parameters["required"]!!.jsonArray.map { it.jsonPrimitive.content },
        )
    }

    @Test
    fun allBuiltInIosToolDeclarationsNormalizeCleanlyForGeminiIncludingThemePackImport() {
        val allTools = iosToolDeclarations(iosToolDeclarationNames())
        assertTrue(allTools.any { it.name == "theme_pack_import" }, "theme_pack_import must be in built-in iOS catalog")

        val raw = GeminiWireToolMapper.functionDeclarationsJson(allTools)
        val declarations = json.parseToJsonElement(raw).jsonArray
        assertEquals(allTools.size, declarations.size)

        declarations.forEach { declElement ->
            val decl = declElement.jsonObject
            val name = decl["name"]!!.jsonPrimitive.content
            val parameters = decl["parameters"]?.jsonObject
            if (parameters != null) {
                assertGeminiSchemaValid(parameters, "$name.parameters")
            }
        }

        // Spot-check theme_pack_import (the real built-in tool with array-typed JSON Schema 2020-12 fields).
        val themeImport = declarations.first { it.jsonObject["name"]?.jsonPrimitive?.content == "theme_pack_import" }.jsonObject
        val themeProps = themeImport["parameters"]!!.jsonObject["properties"]!!.jsonObject
        for (field in listOf("dark_accent_hex", "dark_ink_hex")) {
            val schema = themeProps[field]!!.jsonObject
            assertEquals("string", schema["type"]?.jsonPrimitive?.contentOrNull, "$field must be scalar string")
            assertEquals(true, schema["nullable"]?.jsonPrimitive?.booleanOrNull, "$field must set nullable=true")
        }
        val design = themeProps["design"]!!.jsonObject
        assertEquals("object", design["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, design["nullable"]?.jsonPrimitive?.booleanOrNull)
        val components = design["properties"]!!.jsonObject["components"]!!.jsonObject
        assertEquals("object", components["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, components["nullable"]?.jsonPrimitive?.booleanOrNull)
        val cardRadius = components["properties"]!!.jsonObject["cardRadius"]!!.jsonObject
        assertEquals("number", cardRadius["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, cardRadius["nullable"]?.jsonPrimitive?.booleanOrNull)
        val brandText = components["properties"]!!.jsonObject["brandText"]!!.jsonObject
        assertEquals("string", brandText["type"]?.jsonPrimitive?.contentOrNull)
        assertEquals(true, brandText["nullable"]?.jsonPrimitive?.booleanOrNull)
    }

    private fun assertGeminiSchemaValid(node: JsonObject, path: String) {
        val allowedKeys = setOf("type", "description", "nullable", "properties", "required", "items")
        val validTypes = setOf("string", "number", "integer", "boolean", "array", "object")

        node.keys.forEach { key ->
            assertTrue(key in allowedKeys, "Unsupported Gemini schema key \"$key\" at $path")
        }

        val typeEl = node["type"]
        assertTrue(typeEl is JsonPrimitive && typeEl.isString, "Scalar string \"type\" required at $path, got $typeEl")
        val type = typeEl.content
        assertTrue(type in validTypes, "Invalid Gemini type \"$type\" at $path")

        if (type == "array") {
            val items = node["items"]
            assertNotNull(items, "Array schema missing items at $path")
            assertTrue(items is JsonObject, "Array items must be JsonObject at $path")
            assertGeminiSchemaValid(items, "$path.items")
        }

        if (type == "object") {
            val props = node["properties"]?.jsonObject
            props?.forEach { (propName, propSchema) ->
                assertTrue(propSchema is JsonObject, "Property schema must be JsonObject at $path.properties.$propName")
                assertGeminiSchemaValid(propSchema, "$path.properties.$propName")
            }
            val required = node["required"]?.jsonArray
            if (required != null) {
                assertTrue(required.isNotEmpty(), "Empty required array should be omitted at $path")
                val propKeys = props?.keys.orEmpty()
                required.forEach { req ->
                    val name = req.jsonPrimitive.content
                    assertTrue(name in propKeys, "Required key \"$name\" missing from properties at $path")
                }
            }
        }
    }
}

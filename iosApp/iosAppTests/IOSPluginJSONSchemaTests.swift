import XCTest
@testable import iosApp

final class IOSPluginJSONSchemaTests: XCTestCase {
    func testStructuredSchemaValidatesNestedOptionalArrayAndEnumValues() throws {
        let schema = try IOSPluginJSONSchema.decode(Data(#"""
        {
            "type": "object",
            "properties": {
                "query": {"type": "string", "enum": ["swift", "kotlin"]},
                "options": {
                    "type": "object",
                    "properties": {"limit": {"type": "integer"}},
                    "required": ["limit"],
                    "additionalProperties": false
                },
                "tags": {"type": "array", "items": {"type": "string"}}
            },
            "required": ["query"],
            "additionalProperties": false
        }
        """#.utf8))

        let valid: [String: IOSRecipeJSONValue] = [
            "query": .string("swift"),
            "options": .object(["limit": .number(2)]),
            "tags": .array([.string("ios"), .string("kmp")]),
        ]
        XCTAssertTrue(schema.validateValue(.object(valid)).isEmpty)

        let invalid = schema.validateValue(.object([
            "query": .string("rust"),
            "options": .object([:]),
            "tags": .array([.number(1)]),
            "extra": .bool(true),
        ]))
        XCTAssertTrue(invalid.contains { $0.path == "$.query" })
        XCTAssertTrue(invalid.contains { $0.path == "$.options.limit" })
        XCTAssertTrue(invalid.contains { $0.path == "$.tags[0]" })
        XCTAssertTrue(invalid.contains { $0.path == "$.extra" })
    }

    func testOpenSchemaKeepsStandardKeywordSemanticsWithoutExplicitTypes() throws {
        let schema = try IOSPluginJSONSchema.decode(Data(#"{"properties":{"values":{"items":{"type":"string"}}}}"#.utf8))
        XCTAssertTrue(schema.validateValue(.object(["extra": .bool(true)])).isEmpty)
        XCTAssertEqual(schema.validateValue(.object(["values": .array([.number(1)])])).first?.path, "$.values[0]")
    }

    func testPluginManifestUsesSnakeCaseSchemasAndOmitsAbsentFields() throws {
        let legacy = IOSPluginToolManifest(name: "legacy", script: "scripts/legacy.js")
        let legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(legacy)
        ) as? [String: Any])
        XCTAssertNil(legacyObject["input_schema"])
        XCTAssertNil(legacyObject["output_schema"])

        let inputSchema = try IOSPluginJSONSchema.decode(Data(#"{"type":"object","properties":{"name":{"type":"string"}},"required":[]}"#.utf8))
        let outputSchema = try IOSPluginJSONSchema.decode(Data(#"{"type":"array","items":{"type":"string"}}"#.utf8))
        let structured = IOSPluginToolManifest(
            name: "structured",
            script: "scripts/structured.js",
            inputSchema: inputSchema,
            outputSchema: outputSchema
        )
        let encoded = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(structured)
        ) as? [String: Any]
        XCTAssertNotNil(encoded?["input_schema"])
        XCTAssertNotNil(encoded?["output_schema"])
        XCTAssertEqual((encoded?["input_schema"] as? [String: Any])?["type"] as? String, "object")
        XCTAssertEqual((encoded?["output_schema"] as? [String: Any])?["type"] as? String, "array")
    }

    func testInputSchemaRequiresObjectRoot() throws {
        let schema = try IOSPluginJSONSchema.decode(Data(#"{"type":"array","items":{"type":"string"}}"#.utf8))
        XCTAssertFalse(schema.inputSchemaIssues.isEmpty)
        XCTAssertTrue(schema.inputSchemaIssues.contains { $0.path == "$" })
    }

    func testUnknownSchemaKeywordIsRejected() {
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"string","pattern":".*"}"#.utf8)))
    }

    func testLengthCountsUnicodeCodePointsIncludingCombiningMarks() throws {
        let schema = try IOSPluginJSONSchema.decode(Data(#"{"minLength":2,"maxLength":2}"#.utf8))
        XCTAssertTrue(schema.validateValue(.string("e\u{301}")).isEmpty)
        XCTAssertFalse(schema.validateValue(.string("e\u{301}x")).isEmpty)
        XCTAssertFalse(schema.validateValue(.string("😀")).isEmpty)
    }

    func testConstraintKeywordsAndDefaultValidateRuntimeValues() throws {
        let schema = try IOSPluginJSONSchema.decode(Data(#"""
        {
            "type": "object",
            "properties": {
                "tags": {
                    "type": "array",
                    "items": {"type": "string", "minLength": 2, "maxLength": 5},
                    "minItems": 1,
                    "maxItems": 2,
                    "default": ["ab"]
                },
                "score": {
                    "type": "number",
                    "minimum": 0,
                    "maximum": 100,
                    "default": 50
                }
            },
            "required": ["tags", "score"],
            "additionalProperties": false
        }
        """#.utf8))

        XCTAssertTrue(schema.validateValue(.object([
            "tags": .array([.string("ab"), .string("hello")]),
            "score": .number(100),
        ])).isEmpty)

        // Violate minItems, maxItems, minLength, maxLength, minimum, maximum
        let tooFewItems = schema.validateValue(.object([
            "tags": .array([]),
            "score": .number(10),
        ]))
        XCTAssertTrue(tooFewItems.contains { $0.path == "$.tags" })

        let tooManyItemsAndBounds = schema.validateValue(.object([
            "tags": .array([.string("a"), .string("abcdef"), .string("ok")]),
            "score": .number(101),
        ]))
        XCTAssertTrue(tooManyItemsAndBounds.contains { $0.path == "$.tags" })
        XCTAssertTrue(tooManyItemsAndBounds.contains { $0.path == "$.tags[0]" })
        XCTAssertTrue(tooManyItemsAndBounds.contains { $0.path == "$.tags[1]" })
        XCTAssertTrue(tooManyItemsAndBounds.contains { $0.path == "$.score" })

        let belowMinimum = schema.validateValue(.object([
            "tags": .array([.string("ok")]),
            "score": .number(-0.5),
        ]))
        XCTAssertTrue(belowMinimum.contains { $0.path == "$.score" })

        // Canonical JSON preserves all new keywords including default.
        let canonical = try XCTUnwrap(schema.canonicalJSONString)
        XCTAssertTrue(canonical.contains("\"minItems\":1"))
        XCTAssertTrue(canonical.contains("\"maxItems\":2"))
        XCTAssertTrue(canonical.contains("\"minLength\":2"))
        XCTAssertTrue(canonical.contains("\"maxLength\":5"))
        XCTAssertTrue(canonical.contains("\"minimum\":0"))
        XCTAssertTrue(canonical.contains("\"maximum\":100"))
        XCTAssertTrue(canonical.contains("\"default\":50"))
    }

    func testInvalidConstraintKeywordBoundsAreRejected() {
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"maxItems":9223372036854775808}"#.utf8)))
        // maxItems < minItems
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"array","minItems":3,"maxItems":2}"#.utf8)))
        // maxLength < minLength
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"string","minLength":5,"maxLength":2}"#.utf8)))
        // maximum < minimum
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"number","minimum":10,"maximum":5}"#.utf8)))
        // negative / fractional integer constraints
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"array","minItems":-1}"#.utf8)))
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"array","maxItems":1.5}"#.utf8)))
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"string","minLength":"2"}"#.utf8)))
        XCTAssertThrowsError(try IOSPluginJSONSchema.decode(Data(#"{"type":"number","minimum":"0"}"#.utf8)))
    }
}

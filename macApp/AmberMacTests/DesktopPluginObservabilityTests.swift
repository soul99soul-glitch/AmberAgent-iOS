import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopPluginObservabilityTests: XCTestCase {
    private var rootDirectory: URL!
    private var pluginsDirectory: URL!
    private var workspaceDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var credentials: DesktopMemoryCredentials!
    private var observability: DesktopObservabilityStore!

    override func setUp() async throws {
        try await super.setUp()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-plugin-obs-\(UUID().uuidString)", isDirectory: true)
        pluginsDirectory = rootDirectory.appendingPathComponent("plugins", isDirectory: true)
        workspaceDirectory = rootDirectory.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        suiteName = "amber.plugin.obs.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        credentials = DesktopMemoryCredentials()
        observability = DesktopObservabilityStore()
    }

    override func tearDown() async throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        if let rootDirectory { try? FileManager.default.removeItem(at: rootDirectory) }
        try await super.tearDown()
    }

    private func makeStore(httpTransport: any DesktopPluginHTTPTransport = StubPluginHTTPTransport()) -> DesktopPluginStore {
        let store = DesktopPluginStore(
            directory: pluginsDirectory,
            workspaceDirectory: workspaceDirectory,
            defaults: defaults,
            credentials: credentials,
            httpTransport: httpTransport
        )
        store.observability = observability
        return store
    }

    // MARK: - §2 JSON Schema Vocabulary Upgrade

    func testJSONSchemaValidatesConstraintKeywordsAndRejectsViolations() throws {
        let schemaJSON = #"""
        {
          "type": "object",
          "properties": {
            "tags": { "type": "array", "items": { "type": "string", "minLength": 2, "maxLength": 6 }, "minItems": 1, "maxItems": 3, "default": ["ab"] },
            "score": { "type": "number", "minimum": 0, "maximum": 100, "default": 50 },
            "title": { "type": "string", "minLength": 2, "maxLength": 10, "default": "hi" }
          },
          "required": ["tags"],
          "additionalProperties": false
        }
        """#
        let schema = try DesktopPluginJSONSchema.decode(jsonString: schemaJSON)
        XCTAssertTrue(schema.inputSchemaIssues.isEmpty)

        // Valid payload passes
        XCTAssertTrue(schema.validateJSONData(Data(#"{"tags":["go","rust"],"score":88,"title":"amber"}"#.utf8)).isEmpty)

        // maxItems violation
        let tooManyItems = schema.validateJSONData(Data(#"{"tags":["aa","bb","cc","dd"]}"#.utf8))
        XCTAssertTrue(tooManyItems.contains { $0.path == "$.tags" && $0.message.contains("maxItems") })

        // minItems violation
        let tooFewItems = schema.validateJSONData(Data(#"{"tags":[]}"#.utf8))
        XCTAssertTrue(tooFewItems.contains { $0.path == "$.tags" && $0.message.contains("minItems") })

        // minLength / maxLength violation
        let shortTitle = schema.validateJSONData(Data(#"{"tags":["ok"],"title":"a"}"#.utf8))
        XCTAssertTrue(shortTitle.contains { $0.path == "$.title" && $0.message.contains("minLength") })
        let longItem = schema.validateJSONData(Data(#"{"tags":["toolongtag"]}"#.utf8))
        XCTAssertTrue(longItem.contains { $0.path == "$.tags[0]" && $0.message.contains("maxLength") })

        // minimum / maximum violation
        let lowScore = schema.validateJSONData(Data(#"{"tags":["ok"],"score":-1}"#.utf8))
        XCTAssertTrue(lowScore.contains { $0.path == "$.score" && $0.message.contains("minimum") })
        let highScore = schema.validateJSONData(Data(#"{"tags":["ok"],"score":101}"#.utf8))
        XCTAssertTrue(highScore.contains { $0.path == "$.score" && $0.message.contains("maximum") })

        // Invalid schema bounds and unknown keywords rejected
        XCTAssertThrowsError(try DesktopPluginJSONSchema.decode(jsonString: #"{"type":"array","minItems":4,"maxItems":2}"#))
        XCTAssertThrowsError(try DesktopPluginJSONSchema.decode(jsonString: #"{"type":"string","minLength":5,"maxLength":2}"#))
        XCTAssertThrowsError(try DesktopPluginJSONSchema.decode(jsonString: #"{"type":"number","minimum":10,"maximum":5}"#))
        XCTAssertThrowsError(try DesktopPluginJSONSchema.decode(jsonString: #"{"type":"object","bogusKeyword":true}"#))
    }

    // MARK: - §1 plugin_import Empty Optional Params, Default Enable, SDK Docs & Runtime Validation

    func testPluginImportTreatsEmptyOptionalsAsNilAndEnablesByDefault() async throws {
        let store = makeStore()
        let draftDir = workspaceDirectory.appendingPathComponent("plugins/tagger", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        let manifest = #"""
        {
          "schema": "amber.plugin.v1",
          "id": "tagger",
          "name": "标签器",
          "tools": [
            {
              "name": "count_tags",
              "description": "统计标签数量",
              "effect": "pure",
              "entry": "countTags",
              "input_schema": {
                "type": "object",
                "properties": {
                  "tags": { "type": "array", "items": { "type": "string" }, "minItems": 1, "maxItems": 2 }
                },
                "required": ["tags"],
                "additionalProperties": false
              }
            }
          ]
        }
        """#
        let script = #"function countTags(input) { return { count: input.tags.length }; }"#
        try Data(manifest.utf8).write(to: draftDir.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: draftDir.appendingPathComponent("main.js"))

        // Empty optional parameters ("archive_path": "", "expected_candidate_hash": "") must NOT be rejected.
        let importRaw = try store.executePluginImport(
            argumentsJSON: #"{"workspace_directory":"/workspace/plugins/tagger","archive_path":"","expected_candidate_hash":""}"#,
            workspaceDirectory: workspaceDirectory
        )
        let importObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(importRaw.utf8)) as? [String: Any])
        XCTAssertEqual(importObj["ok"] as? Bool, true)
        XCTAssertEqual(importObj["id"] as? String, "tagger")
        XCTAssertEqual(importObj["enabled"] as? Bool, true)

        // Valid tool call succeeds
        let okOut = try await store.executeTool(
            qualifiedName: "plugin__tagger__count_tags",
            argumentsJSON: #"{"tags":["a","b"]}"#
        )
        XCTAssertTrue(okOut.contains(#""count":2"#))

        // Violating maxItems is rejected at runtime
        do {
            _ = try await store.executeTool(
                qualifiedName: "plugin__tagger__count_tags",
                argumentsJSON: #"{"tags":["a","b","c"]}"#
            )
            XCTFail("Expected maxItems violation to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("maxItems"))
        }

        // plugin_sdk documents all 5 host.* methods and JSON Schema keywords
        let sdkRaw = try DesktopPluginStore.executePluginSDK()
        for expected in ["host.catalog()", "host.plugins()", "host.executionHistory", "host.metrics", "host.events",
                         "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum", "default"] {
            XCTAssertTrue(sdkRaw.contains(expected), "plugin_sdk missing \(expected)")
        }
    }

    // MARK: - §1.3 & §3 JS Sandbox Globals: storage, http.fetch, host.* (V2 & V3)

    func testJSSandboxGlobalStorageHTTPAndHostObservabilityAPIs() async throws {
        let transport = StubPluginHTTPTransport()
        transport.handler = { req in
            if req.url?.path == "/huge" {
                return DesktopPluginHTTPResponse(
                    data: Data(repeating: 0x41, count: DesktopPluginStore.maxHTTPResponseBytes + 16),
                    status: 200,
                    headers: ["content-type": "text/plain"]
                )
            }
            return DesktopPluginHTTPResponse(
                data: Data(#"{"hello":"amber"}"#.utf8),
                status: 200,
                headers: ["content-type": "application/json"]
            )
        }
        let store = makeStore(httpTransport: transport)

        // Seed observability store with two separate runs to test current_task isolation & deterministic verification.
        observability.recordToolExecution(
            runID: "other-run",
            callId: "c-other",
            toolName: "workspace_file_write",
            effect: .sideEffect,
            status: .succeeded,
            durationMs: 12,
            argumentsJSON: #"{"path":"notes/secret.md","content":"TOP_SECRET_BODY"}"#,
            timestampMs: 1_000
        )
        observability.recordToolExecution(
            runID: "run-1",
            callId: "c-write",
            toolName: "workspace_file_write",
            effect: .sideEffect,
            status: .succeeded,
            durationMs: 20,
            argumentsJSON: #"{"path":"notes/a.md","content":"SHOULD_NOT_LEAK"}"#,
            timestampMs: 2_000
        )
        observability.recordToolExecution(
            runID: "run-1",
            callId: "c-read-other",
            toolName: "workspace_file_read",
            effect: .pure,
            status: .succeeded,
            durationMs: 5,
            argumentsJSON: #"{"path":"notes/unrelated.md"}"#,
            timestampMs: 2_050
        )
        observability.recordToolExecution(
            runID: "run-1",
            callId: "c-read-verify",
            toolName: "workspace_file_read",
            effect: .pure,
            status: .succeeded,
            durationMs: 10,
            argumentsJSON: #"{"path":"notes/a.md"}"#,
            timestampMs: 2_100
        )
        observability.recordToolExecution(
            runID: "run-1",
            callId: "c-fail",
            toolName: "terminal_exec",
            effect: .sideEffect,
            status: .failed,
            durationMs: 90,
            errorCode: "E_TIMEOUT",
            timestampMs: 2_200
        )
        observability.recordEvent(kind: .approval, target: "terminal_exec", outcome: "approved", timestampMs: 2_150)
        observability.recordEvent(kind: .mcp, target: "https://api.example.com/v1?token=secret123", outcome: "failed", code: "E_TIMEOUT", timestampMs: 2_250)

        let draftDir = workspaceDirectory.appendingPathComponent("plugins/obs_probe", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        let manifest = #"""
        {
          "manifest_version": 3,
          "schema": "amber.plugin.v3",
          "id": "obs_probe",
          "name": "自观测探针",
          "version": "1.0.0",
          "description": "验证跨端全局 storage/http/host 与 amber V3 兼容",
          "permissions": ["agent.tools", "http:api.example.com", "storage"],
          "capabilities": { "networkDomains": ["api.example.com"] },
          "tools": [
            {
              "name": "probe",
              "description": "检查全部全局能力",
              "effect": "networkRead",
              "entry": "probe",
              "input_schema": { "type": "object", "properties": {}, "additionalProperties": false }
            }
          ]
        }
        """#
        let script = #"""
        function probe() {
          // 1. Global storage KV
          const beforeMissing = storage.get("missing_key");
          storage.set("obj", { n: 42, ok: true });
          const afterSet = storage.get("obj");
          const keysBeforeDelete = storage.keys();
          const delHit = storage.delete("obj");
          const delMiss = storage.delete("obj");

          // 2. Global http.fetch (allowed domain + 512 KiB cap)
          const res = http.fetch("https://api.example.com/ping", { method: "GET" });
          let hugeBlocked = false;
          try {
            http.fetch("https://api.example.com/huge", { method: "GET" });
          } catch (e) {
            hugeBlocked = String(e).indexOf("512 KiB") >= 0;
          }

          // 3. Global host.* (catalog, plugins, executionHistory, metrics, events)
          const catalog = host.catalog();
          const plugins = host.plugins();
          const history = host.executionHistory({ scope: "current_task", limit: 100 });
          const metrics = host.metrics({ scope: "current_task" });
          const events = host.events({ limit: 50 });
          const mcpEvents = host.events({ kind: "mcp" });

          // Deep-freeze check
          let historyFrozen = Object.isFrozen(history) && (history.length === 0 || Object.isFrozen(history[0]));
          let hostFrozen = Object.isFrozen(host);

          // 4. Legacy amber.* compatibility still intact
          amber.storage.set("legacy", "v3_ok");
          const legacyVal = amber.storage.get("legacy");

          return {
            beforeMissing: beforeMissing,
            afterSet: afterSet,
            keysBeforeDelete: keysBeforeDelete,
            delHit: delHit,
            delMiss: delMiss,
            httpOk: res.ok,
            httpJsonHello: res.json && res.json.hello,
            httpHeaderType: res.headers && res.headers["content-type"],
            hugeBlocked: hugeBlocked,
            catalogCount: catalog.length,
            pluginsCount: plugins.length,
            history: history,
            metrics: metrics,
            eventsCount: events.length,
            mcpEvents: mcpEvents,
            historyFrozen: historyFrozen,
            hostFrozen: hostFrozen,
            legacyVal: legacyVal
          };
        }
        """#
        try Data(manifest.utf8).write(to: draftDir.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: draftDir.appendingPathComponent("main.js"))

        _ = try store.executePluginImport(
            argumentsJSON: #"{"workspace_directory":"plugins/obs_probe"}"#,
            workspaceDirectory: workspaceDirectory
        )

        let raw = try await store.executeTool(
            qualifiedName: "plugin__obs_probe__probe",
            argumentsJSON: "{}",
            runID: "run-1"
        )
        // Must NEVER leak raw arguments or secret query token
        XCTAssertFalse(raw.contains("SHOULD_NOT_LEAK"))
        XCTAssertFalse(raw.contains("TOP_SECRET_BODY"))
        XCTAssertFalse(raw.contains("secret123"))

        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertTrue(result["beforeMissing"] is NSNull)
        XCTAssertEqual((result["afterSet"] as? [String: Any])?["n"] as? Int, 42)
        XCTAssertEqual(result["keysBeforeDelete"] as? [String], ["obj"])
        XCTAssertEqual(result["delHit"] as? Bool, true)
        XCTAssertEqual(result["delMiss"] as? Bool, false)
        XCTAssertEqual(result["httpOk"] as? Bool, true)
        XCTAssertEqual(result["httpJsonHello"] as? String, "amber")
        XCTAssertEqual(result["httpHeaderType"] as? String, "application/json")
        XCTAssertEqual(result["hugeBlocked"] as? Bool, true)
        XCTAssertGreaterThan(result["catalogCount"] as? Int ?? 0, 0)
        XCTAssertGreaterThan(result["pluginsCount"] as? Int ?? 0, 0)
        XCTAssertEqual(result["historyFrozen"] as? Bool, true)
        XCTAssertEqual(result["hostFrozen"] as? Bool, true)
        XCTAssertEqual(result["legacyVal"] as? String, "v3_ok")

        // Verify host.executionHistory exact 8 fields, strict current_task scoping, and honest verificationOf
        let history = try XCTUnwrap(result["history"] as? [[String: Any]])
        XCTAssertEqual(history.count, 4)
        XCTAssertFalse(history.contains { ($0["callId"] as? String) == "c-other" })
        let expectedKeys: Set<String> = [
            "callId", "toolName", "sequence", "status", "durationMs", "errorCode", "verificationStatus", "verificationOf"
        ]
        for entry in history {
            XCTAssertEqual(Set(entry.keys), expectedKeys)
        }
        XCTAssertEqual(history[0]["callId"] as? String, "c-write")
        XCTAssertEqual(history[0]["verificationStatus"] as? String, "verified")
        XCTAssertTrue(history[0]["verificationOf"] is NSNull)
        XCTAssertEqual(history[1]["callId"] as? String, "c-read-other")
        XCTAssertEqual(history[1]["verificationStatus"] as? String, "not_applicable")
        XCTAssertTrue(history[1]["verificationOf"] is NSNull)
        XCTAssertEqual(history[2]["callId"] as? String, "c-read-verify")
        XCTAssertEqual(history[2]["verificationOf"] as? String, "c-write")
        XCTAssertEqual(history[3]["callId"] as? String, "c-fail")
        XCTAssertEqual(history[3]["verificationStatus"] as? String, "unverified")
        XCTAssertEqual(history[3]["errorCode"] as? String, "E_TIMEOUT")

        // Verify host.metrics
        let metrics = try XCTUnwrap(result["metrics"] as? [String: Any])
        XCTAssertEqual(metrics["scope"] as? String, "current_task")
        XCTAssertEqual(metrics["totalCalls"] as? Int, 4)
        XCTAssertEqual(metrics["succeeded"] as? Int, 3)
        XCTAssertEqual(metrics["failed"] as? Int, 1)
        XCTAssertEqual(metrics["successRate"] as? Double, 0.75)
        XCTAssertEqual(metrics["failureRate"] as? Double, 0.25)

        // Verify host.events sanitized target (query string stripped, host extracted)
        let mcpEvents = try XCTUnwrap(result["mcpEvents"] as? [[String: Any]])
        XCTAssertEqual(mcpEvents.count, 1)
        XCTAssertEqual(mcpEvents[0]["target"] as? String, "api.example.com")
        XCTAssertEqual(mcpEvents[0]["code"] as? String, "E_TIMEOUT")
    }

    func testObservabilityRingCapsAt300ExecutionsAnd150Events() {
        for i in 1...340 {
            observability.recordToolExecution(
                runID: "bulk-run",
                callId: "call-\(i)",
                toolName: "workspace_file_read",
                effect: .pure,
                status: .succeeded,
                durationMs: i
            )
        }
        let metrics = observability.metricsDictionary(currentRunID: "bulk-run", options: ["scope": "recent"])
        XCTAssertEqual(metrics["windowCount"] as? Int, 300)
        // host.executionHistory limit clamps to 200
        let history = observability.executionHistory(currentRunID: "bulk-run", limit: 999)
        XCTAssertEqual(history.count, 200)
        XCTAssertEqual(history.first?.sequence, 141)
        XCTAssertEqual(history.last?.sequence, 340)

        for i in 1...180 {
            observability.recordEvent(kind: .lifecycle, target: "step-\(i)", outcome: "resumed")
        }
        let events = observability.queryEvents(options: ["limit": 500])
        XCTAssertEqual(events.count, 150)
        XCTAssertEqual(events.first?.target, "step-31")
        XCTAssertEqual(events.last?.target, "step-180")
    }
}

private final class StubPluginHTTPTransport: DesktopPluginHTTPTransport, @unchecked Sendable {
    var handler: (@Sendable (URLRequest) throws -> DesktopPluginHTTPResponse)?

    func send(request: URLRequest) async throws -> (Data, Int) {
        let res = try await sendWithHeaders(request: request, allowedDomains: [])
        return (res.data, res.status)
    }

    func sendWithHeaders(request: URLRequest, allowedDomains: [String]) async throws -> DesktopPluginHTTPResponse {
        if let handler { return try handler(request) }
        return DesktopPluginHTTPResponse(data: Data("{}".utf8), status: 200, headers: [:])
    }
}

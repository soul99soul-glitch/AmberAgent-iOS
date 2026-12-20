import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSPluginObservabilityTests: IOSRecipeIntegrationTestCase {

    func testJSClampsBeforeConvertingAndDeepFreezesNestedRows() async throws {
        let store = IOSAgentObservabilityStore()
        for i in 0..<201 {
            store.recordExecution(runId: "run", callId: "c\(i)", toolName: "runtime_status",
                                  argumentsJSON: "{}", status: .succeeded, durationMs: 1)
            store.recordEvent(kind: .lifecycle, target: "runtime_status", outcome: "completed")
        }
        let result = await IOSJsSandboxEngine().evaluate(
            code: """
            Array.prototype.forEach = function () {};
            const h = host.executionHistory({limit: 4294967296});
            const e = host.events({limit: 4294967296, sinceMs: -1e40});
            const m = host.metrics({sinceMs: 1e40});
            [h.length, h[0].sequence, e.length, m.totalCalls, host.events({sinceMs: 1e40}).length,
             Object.isFrozen(h[0]), Object.isFrozen(e[0])]
            """,
            pluginBridge: IOSJsSandboxPluginBridge(
                executionHistoryProvider: { _, limit in store.executionHistoryJSON(runId: "run", limit: limit) },
                metricsProvider: { scope, since in store.metricsJSON(runId: "run", scope: scope, sinceMs: since) },
                eventsProvider: { limit, kind, since in store.eventsJSON(limit: limit, kind: kind, sinceMs: since) }
            ),
            restrictedPluginMode: true
        )
        XCTAssertEqual(result, .success(result: "[200,2,150,0,0,true,true]", logs: []))
    }

    func testDifferentCandidatesAndUnrelatedListNeverVerifyAnImport() {
        let store = IOSAgentObservabilityStore()
        let directory = #"{"workspace_directory":"plugins/example"}"#
        store.recordExecution(runId: "a", callId: "install", toolName: "plugin_import", argumentsJSON: directory,
                              outputText: #"{"id":"example","hash":"version1"}"#, status: .succeeded, durationMs: 1)
        store.recordExecution(runId: "a", callId: "test", toolName: "plugin_test", argumentsJSON: directory,
                              outputText: #"{"candidate_hash":"version2"}"#, status: .succeeded, durationMs: 1)
        store.recordExecution(runId: "a", callId: "list", toolName: "plugins_list", argumentsJSON: "{}",
                              outputText: #"{"plugins":[{"id":"other"}]}"#, status: .succeeded, durationMs: 1)
        XCTAssertEqual(store.executionHistory(runId: "a").first?.verificationStatus, .unverified)
        store.recordExecution(runId: "a", callId: "confirm", toolName: "plugins_list", argumentsJSON: "{}",
                              outputText: #"{"plugins":[{"id":"example"}]}"#, status: .succeeded, durationMs: 1)
        XCTAssertEqual(store.executionHistory(runId: "a").map(\.verificationOf), [nil, nil, nil, "install"])
    }

    func testUntrustedOutputCannotBecomeAnErrorCodeAcrossTasks() throws {
        let root = tempRoot()
        let (_, dao) = makeDatabase(root: root)
        let runtime = makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao))
        let run = UUID().uuidString
        let store = runtime.observabilityStore
        for key in ["error", "code", "error_code", "policy"] {
            runtime.recordToolExecutionMetadata(
                runId: run, toolCall: makeRecipeToolCall(name: "mcp_call", input: "{}"),
                outputText: #"{"ok":false,"\#(key)":"PRIVATE_TEST_TOKEN","denied":\#(key == "policy")}"#,
                durationMs: 1
            )
        }
        XCTAssertEqual(store.executionHistory(runId: run).map(\.status), [.failed, .failed, .failed, .denied])
        for json in [store.executionHistoryJSON(runId: run), store.metricsJSON(runId: "another"), store.eventsJSON()] {
            XCTAssertFalse(json.contains("PRIVATE_TEST_TOKEN"))
        }
        XCTAssertEqual(IOSAgentObservabilityStore.inferOutcome(from: #"{"error":"something failed"}"#).status, .failed)
        XCTAssertEqual(IOSAgentObservabilityStore.inferOutcome(from: #"{"status":"running"}"#).status, .pending)
    }

    func testVerificationUsesActualWorkspaceFileAndSearchResults() async throws {
        let workspace = makeWorkspaceStore(root: tempRoot())
        let store = IOSAgentObservabilityStore()
        func call(_ id: String, _ name: String, _ arguments: String) async throws -> String {
            let output = await workspace.executeTool(toolName: name, input: arguments)
            let receipt = try XCTUnwrap(parse(output))
            XCTAssertEqual(receipt["ok"] as? Bool, true, output)
            store.recordExecution(runId: "run", callId: id, toolName: name, argumentsJSON: arguments,
                                  outputText: output, status: .succeeded, durationMs: 1)
            return receipt["id"] as? String ?? ""
        }
        let b = try await call("b", "workspace_file_write", #"{"path":"b.txt","content":"bravo"}"#)
        let a = try await call("a", "workspace_file_write", #"{"path":"a.txt","content":"alpha"}"#)
        _ = try await call("read-b", "workspace_file_read", #"{"file_id":"\#(b)","path":"a.txt"}"#)
        _ = try await call("miss", "workspace_file_search", #"{"query":"no-such-content"}"#)
        _ = try await call("hit", "workspace_file_search", #"{"query":"bravo"}"#)
        _ = try await call("read-a", "workspace_file_read", #"{"file_id":"\#(a)"}"#)
        XCTAssertEqual(store.executionHistory(runId: "run").map(\.verificationOf), [nil, nil, "b", nil, "b", "a"])
    }

    func testPhoneStatusAndUnrelatedObservationNeverVerifyAnAction() {
        let store = IOSAgentObservabilityStore()
        for (name, output) in [("phone_act", #"{"bundle_id":"app.one"}"#),
                               ("phone_status", "{}"), ("phone_observe", #"{"bundle_id":"app.two"}"#)] {
            store.recordExecution(runId: "phone", callId: name, toolName: name, argumentsJSON: "{}",
                                  outputText: output, status: .succeeded, durationMs: 5)
        }
        let entries = store.executionHistory(runId: "phone")
        XCTAssertEqual(entries.map(\.verificationOf), [nil, nil, nil])
        XCTAssertEqual(entries.map(\.verificationStatus), [.unverified, .notApplicable, .notApplicable])
    }

    func testForegroundPhoneExecutorRecordsRealCallWithoutChangingExecutorType() async throws {
        let root = tempRoot()
        let (_, dao) = makeDatabase(root: root)
        let runtime = makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao))
        let run = UUID().uuidString
        let executors = runtime.foregroundToolExecutors(
            providerSetting: makeProviderSetting(), params: makeParams(tools: IOSPhoneControlToolCatalog.declarations),
            runId: run, startedAt: 1, inputDigest: "", conversationId: nil, toolExposureBridge: nil,
            baseMessagesProvider: { [] }, approvalPromptBox: .init()
        )
        let executor = try XCTUnwrap(executors["phone_status"] as? IOSPhoneControlToolExecutor)
        let call = makeRecipeToolCall(name: "phone_status", input: "{}")
        _ = await executor.execute(tool: call, isUserInitiated: false)
        let entries = runtime.observabilityStore.executionHistory(runId: run)
        XCTAssertEqual(entries.map(\.callId), [call.toolCallId])
        XCTAssertEqual(entries.first?.verificationStatus, .notApplicable)
    }

    // MARK: - Store & Verification Contract (§3.1, §3.3, §3.4)

    func testExecutionHistoryExactFieldsDeterministicVerificationAndNoCrossSessionLeak() throws {
        let store = IOSAgentObservabilityStore()

        // Unrelated session / run must never appear in run-A's current_task history.
        store.recordExecution(
            runId: "run-other",
            callId: "other-1",
            toolName: "workspace_file_write",
            argumentsJSON: #"{"path":"/workspace/secret.txt","content":"TOP_SECRET_CHAT_BODY"}"#,
            outputText: #"{"ok":true,"content":"RAW_OUTPUT_SECRET"}"#,
            status: .succeeded,
            durationMs: 12
        )

        // run-A: write -> read same path -> verified
        store.recordExecution(
            runId: "run-A",
            callId: "c1",
            toolName: "workspace_file_write",
            argumentsJSON: #"{"path":"/workspace/notes/plan.md","content":"SUPER_PRIVATE_ARG_CONTENT"}"#,
            outputText: #"{"ok":true,"body":"SUPER_PRIVATE_OUTPUT_CONTENT"}"#,
            status: .succeeded,
            durationMs: 25,
            timestampMs: 1_000
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c2",
            toolName: "workspace_file_read",
            argumentsJSON: #"{"path":"/workspace/notes/plan.md"}"#,
            outputText: #"{"ok":true}"#,
            status: .succeeded,
            durationMs: 10,
            timestampMs: 1_100
        )
        // run-A: write another file -> list unrelated dir (no link) -> list parent dir (failed -> verification_failed)
        store.recordExecution(
            runId: "run-A",
            callId: "c3",
            toolName: "workspace_file_write",
            argumentsJSON: #"{"path":"/workspace/plugins/demo/plugin.json"}"#,
            status: .succeeded,
            durationMs: 15,
            timestampMs: 1_200
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c4",
            toolName: "workspace_file_list",
            argumentsJSON: #"{"path":"/workspace/unrelated"}"#,
            status: .succeeded,
            durationMs: 5,
            timestampMs: 1_300
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c5",
            toolName: "workspace_file_list",
            argumentsJSON: #"{"path":"/workspace/plugins"}"#,
            status: .failed,
            durationMs: 8,
            errorCode: "read_failed",
            timestampMs: 1_400
        )
        // run-A: plugin_validate -> plugin_test -> plugin_import -> plugins_list
        store.recordExecution(
            runId: "run-A",
            callId: "c6",
            toolName: "plugin_validate",
            argumentsJSON: #"{"workspace_directory":"/workspace/plugins/demo"}"#,
            outputText: #"{"ok":true,"id":"demo"}"#,
            status: .succeeded,
            durationMs: 14,
            timestampMs: 1_500
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c7",
            toolName: "plugin_test",
            argumentsJSON: #"{"workspace_directory":"/workspace/plugins/demo","tool":"ping","inputs":{}}"#,
            outputText: #"{"ok":true}"#,
            status: .succeeded,
            durationMs: 30,
            timestampMs: 1_600
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c8",
            toolName: "plugin_import",
            argumentsJSON: #"{"workspace_directory":"/workspace/plugins/demo"}"#,
            outputText: #"{"ok":true,"id":"demo"}"#,
            status: .succeeded,
            durationMs: 40,
            timestampMs: 1_700
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c9",
            toolName: "plugin__demo__ping",
            argumentsJSON: #"{}"#,
            outputText: #"{"ok":true}"#,
            status: .succeeded,
            durationMs: 6,
            isReadOnlyOverride: true,
            timestampMs: 1_800
        )
        // run-A: phone_act -> phone_observe
        store.recordExecution(
            runId: "run-A",
            callId: "c10",
            toolName: "phone_act",
            argumentsJSON: #"{"action":"tap","ref":"btn_1"}"#,
            status: .succeeded,
            durationMs: 50,
            timestampMs: 1_900
        )
        store.recordExecution(
            runId: "run-A",
            callId: "c11",
            toolName: "phone_observe",
            argumentsJSON: #"{}"#,
            status: .succeeded,
            durationMs: 20,
            timestampMs: 2_000
        )
        // run-A: pure query with no target stays not_applicable & null verificationOf
        store.recordExecution(
            runId: "run-A",
            callId: "c12",
            toolName: "runtime_status",
            argumentsJSON: #"{}"#,
            status: .succeeded,
            durationMs: 3,
            timestampMs: 2_100
        )

        let rawJSON = store.executionHistoryJSON(runId: "run-A", limit: 100)
        XCTAssertFalse(rawJSON.contains("SUPER_PRIVATE_ARG_CONTENT"))
        XCTAssertFalse(rawJSON.contains("SUPER_PRIVATE_OUTPUT_CONTENT"))
        XCTAssertFalse(rawJSON.contains("TOP_SECRET_CHAT_BODY"))
        XCTAssertFalse(rawJSON.contains("RAW_OUTPUT_SECRET"))
        XCTAssertFalse(rawJSON.contains("other-1"))

        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.count, 12)
        let expectedKeys: Set<String> = [
            "callId", "toolName", "sequence", "status",
            "durationMs", "errorCode", "verificationStatus", "verificationOf",
        ]
        for (idx, row) in rows.enumerated() {
            XCTAssertEqual(Set(row.keys), expectedKeys, "record \(idx) must have exact 8 v1 fields")
            XCTAssertEqual(row["sequence"] as? Int, idx + 1)
        }

        // c1 verified by c2
        XCTAssertEqual(rows[0]["verificationStatus"] as? String, "verified")
        XCTAssertTrue(rows[0]["verificationOf"] is NSNull)
        XCTAssertEqual(rows[1]["verificationStatus"] as? String, "not_applicable")
        XCTAssertEqual(rows[1]["verificationOf"] as? String, "c1")

        // c4 (unrelated dir) must NOT link to c3; c5 (parent dir, failed) links to c3 and marks verification_failed
        XCTAssertTrue(rows[3]["verificationOf"] is NSNull)
        XCTAssertEqual(rows[4]["verificationOf"] as? String, "c3")
        XCTAssertEqual(rows[2]["verificationStatus"] as? String, "verification_failed")

        // c6 validated -> verified by c7 (plugin_test)
        XCTAssertEqual(rows[5]["verificationStatus"] as? String, "verified")
        XCTAssertEqual(rows[6]["verificationOf"] as? String, "c6")

        // c8 plugin_import -> verified by c9 (plugin__demo__ping)
        XCTAssertEqual(rows[7]["verificationStatus"] as? String, "verified")
        XCTAssertEqual(rows[8]["verificationOf"] as? String, "c8")
        XCTAssertEqual(rows[8]["verificationStatus"] as? String, "not_applicable")

        // c10 phone_act -> verified by c11 phone_observe
        XCTAssertEqual(rows[9]["verificationStatus"] as? String, "verified")
        XCTAssertEqual(rows[10]["verificationOf"] as? String, "c10")

        // c12 pure query
        XCTAssertEqual(rows[11]["verificationStatus"] as? String, "not_applicable")
        XCTAssertTrue(rows[11]["verificationOf"] is NSNull)
    }

    func testMetricsAndEventsRingBuffersFilteringAndSanitization() throws {
        let store = IOSAgentObservabilityStore()

        // Overflow rolling 300-entry ring buffer
        for i in 1...310 {
            store.recordExecution(
                runId: i <= 5 ? "run-old" : "run-new",
                callId: "call-\(i)",
                toolName: i % 10 == 0 ? "workspace_file_write" : "workspace_file_read",
                argumentsJSON: "{}",
                status: i % 10 == 0 ? .failed : .succeeded,
                durationMs: i % 10 == 0 ? 100 : 10,
                errorCode: i % 10 == 0 ? "io_error" : nil,
                timestampMs: Int64(10_000 + i)
            )
        }

        let recentMetrics = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(store.metricsJSON(runId: "run-new", scope: "recent").utf8)) as? [String: Any]
        )
        XCTAssertEqual(recentMetrics["scope"] as? String, "recent")
        XCTAssertEqual(recentMetrics["windowCount"] as? Int, 300)
        XCTAssertEqual(recentMetrics["totalCalls"] as? Int, 300)
        XCTAssertEqual(recentMetrics["succeeded"] as? Int, 270)
        XCTAssertEqual(recentMetrics["failed"] as? Int, 30)
        XCTAssertEqual(recentMetrics["successRate"] as? Double, 0.9)
        XCTAssertEqual(recentMetrics["failureRate"] as? Double, 0.1)
        XCTAssertEqual(recentMetrics["p95DurationMs"] as? Int, 100)

        let byTool = try XCTUnwrap(recentMetrics["byTool"] as? [[String: Any]])
        let writeRow = try XCTUnwrap(byTool.first { ($0["toolName"] as? String) == "workspace_file_write" })
        XCTAssertEqual(writeRow["count"] as? Int, 30)
        XCTAssertEqual(writeRow["failed"] as? Int, 30)
        XCTAssertEqual(writeRow["topErrorCode"] as? String, "io_error")

        // sinceMs filter
        let filteredMetrics = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(store.metricsJSON(runId: "run-new", scope: "recent", sinceMs: 10_301).utf8)
            ) as? [String: Any]
        )
        XCTAssertEqual(filteredMetrics["totalCalls"] as? Int, 10)

        // Events ring buffer (max 150) + URL secret stripping + kind whitelist
        for i in 1...160 {
            store.recordEvent(
                kind: i % 2 == 0 ? .plugin : .approval,
                target: "https://api.example.com/v1/hook?token=SECRET_TOKEN_\(i)",
                outcome: "imported",
                code: nil,
                ts: Int64(20_000 + i)
            )
        }
        let allEvents = store.queryEvents(limit: 200)
        XCTAssertEqual(allEvents.count, 150)
        XCTAssertFalse(allEvents.contains { $0.target.contains("SECRET_TOKEN") })
        XCTAssertTrue(allEvents.allSatisfy { $0.target == "api.example.com/v1/hook" })

        let pluginEvents = store.queryEvents(limit: 10, kind: "plugin", sinceMs: 20_150)
        XCTAssertFalse(pluginEvents.isEmpty)
        XCTAssertTrue(pluginEvents.allSatisfy { $0.kind == .plugin && $0.ts >= 20_150 })

        // Unknown kind returns empty
        XCTAssertTrue(store.queryEvents(limit: 50, kind: "chat_messages").isEmpty)
    }

    // MARK: - End-to-end JS Sandbox & Plugin Runtime Integration (§2 + §3)

    func testPluginHostObservabilityAPIsFreezeIsolationAndSchemaMaxItemsEnforcement() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let pluginStore = IOSPluginFileStore(baseDirectory: root)
        let (_, dao) = makeDatabase(root: root)
        let ledger = IOSAgentRunLedger(dao: dao)
        let observability = IOSAgentObservabilityStore()
        let defaults = UserDefaults(suiteName: "obs-test-\(UUID().uuidString)")!
        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            localToolExecutor: nil,
            searchTransport: RecipeNoopSearchTransport(),
            mcpManager: IOSMcpManager(
                sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
                configStore: .shared
            ),
            workspaceStore: workspace,
            ledger: ledger,
            recipeStoreBaseDirectory: root,
            recipeRegistry: registry,
            observabilityStore: observability
        )

        // Seed another session/run execution that must stay invisible to current_task.
        observability.recordExecution(
            runId: "other-session-run",
            callId: "leak-call",
            toolName: "workspace_file_write",
            argumentsJSON: #"{"path":"/workspace/other.txt","secret":"DO_NOT_LEAK"}"#,
            status: .succeeded,
            durationMs: 9
        )

        // Install a plugin with maxItems schema constraint and a script exercising all host.* APIs.
        let manifest: [String: Any] = [
            "id": "obs_probe",
            "name": "Observability Probe",
            "version": "1.2.3",
            "tools": [[
                "name": "inspect",
                "script": "scripts/inspect.js",
                "output": "object",
                "input_schema": [
                    "type": "object",
                    "properties": [
                        "tags": [
                            "type": "array",
                            "items": ["type": "string", "minLength": 1, "maxLength": 16],
                            "minItems": 1,
                            "maxItems": 2,
                            "default": ["ok"],
                        ],
                    ],
                    "required": ["tags"],
                    "additionalProperties": false,
                ],
            ]],
        ]
        let script = """
        const hist = host.executionHistory({ scope: 'current_task', limit: 50 });
        const crossScopeHist = host.executionHistory({ scope: 'recent', limit: 50 });
        const plugins = host.plugins();
        const metrics = host.metrics({ scope: 'current_task' });
        const recentMetrics = host.metrics({ scope: 'recent' });
        const pluginEvents = host.events({ kind: 'plugin', limit: 20 });
        const unknownEvents = host.events({ kind: 'secrets', limit: 20 });
        let hostFrozen = Object.isFrozen(host);
        let histFrozen = Object.isFrozen(hist) && (hist.length === 0 || Object.isFrozen(hist[0]));
        let pluginsFrozen = Object.isFrozen(plugins) && (plugins.length === 0 || Object.isFrozen(plugins[0]));
        let metricsFrozen = Object.isFrozen(metrics) && Object.isFrozen(metrics.byTool);
        let eventsFrozen = Object.isFrozen(pluginEvents);
        let mutateThrew = false;
        try { host.plugins = () => []; } catch (e) { mutateThrew = true; }
        return {
          hist,
          crossScopeCount: crossScopeHist.length,
          plugins,
          metrics,
          recentTotal: recentMetrics.totalCalls,
          pluginEvents,
          unknownEventsCount: unknownEvents.length,
          hostFrozen,
          histFrozen,
          pluginsFrozen,
          metricsFrozen,
          eventsFrozen,
          mutateThrew
        };
        """
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try await seedWorkspaceRecipe(workspace: workspace, json: manifestData, workspacePath: "/workspace/plugins/obs_probe/plugin.json")
        try await seedWorkspaceRecipe(workspace: workspace, json: Data(script.utf8), workspacePath: "/workspace/plugins/obs_probe/scripts/inspect.js")

        let runId = "obs-run-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let fullAutonomy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: true,
            webSearchEnabled: false
        )

        // Import plugin via ChatToolRuntime (records plugin_import execution + approval + plugin event).
        let importCall = makeRecipeToolCall(
            name: "plugin_import",
            input: #"{"workspace_directory":"/workspace/plugins/obs_probe","enable":true}"#
        )
        let importResult = await executeRecipeCall(
            runtime: runtime,
            toolCall: importCall,
            snapshot: nil,
            bridge: nil,
            runId: runId,
            executionPolicy: fullAutonomy
        )
        guard case .completed = importResult else {
            return XCTFail("plugin_import should succeed: \(importResult)")
        }

        // Seed a write + read pair in the same run to verify deterministic linkage through host.executionHistory.
        observability.recordExecution(
            runId: runId,
            callId: "w-1",
            toolName: "workspace_file_write",
            argumentsJSON: #"{"path":"/workspace/report.md","content":"PRIVATE_ARG_BODY"}"#,
            status: .succeeded,
            durationMs: 18
        )
        observability.recordExecution(
            runId: runId,
            callId: "r-1",
            toolName: "workspace_file_read",
            argumentsJSON: #"{"path":"/workspace/report.md"}"#,
            status: .succeeded,
            durationMs: 7
        )

        let snapshot = try unwrapSnapshot(await registry.refresh())
        let declaration = try XCTUnwrap(IOSGeminiPayloadBuilder.functionDeclarations(tools: snapshot.recipeDeclarations()).first)
        let schema = try XCTUnwrap(declaration["parametersJsonSchema"] as? [String: Any])
        XCTAssertNil(declaration["parameters"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["tags"]?["maxItems"] as? Int, 2)
        XCTAssertEqual(properties["tags"]?["default"] as? [String], ["ok"])
        XCTAssertEqual((properties["tags"]?["items"] as? [String: Any])?["minLength"] as? Int, 1)
        let bridge = IOSDynamicToolBridgeRebuilder.rebuiltBridge(
            from: IosToolExposureBridge(tools: fullIosDeclarations()),
            snapshot: snapshot
        )
        bridge.exposeToolNames(names: ["plugin__obs_probe__inspect"])

        // 1. maxItems violation MUST be rejected before script runs.
        let invalidCall = makeRecipeToolCall(
            name: "plugin__obs_probe__inspect",
            input: #"{"tags":["a","b","c"]}"#
        )
        let rejected = await executeRecipeCall(
            runtime: runtime,
            toolCall: invalidCall,
            snapshot: snapshot,
            bridge: bridge,
            runId: runId,
            executionPolicy: fullAutonomy
        )
        guard case .completed(let rejectedMessages) = rejected else {
            return XCTFail("expected completed rejection: \(rejected)")
        }
        let rejectedText = try XCTUnwrap(toolOutputText(in: rejectedMessages, toolCallId: invalidCall.toolCallId))
        XCTAssertEqual(try parse(rejectedText)?["ok"] as? Bool, false, rejectedText)
        XCTAssertTrue(rejectedText.contains("数组元素个数不能超过 2"), rejectedText)

        // 2. Valid call executes and reads host.* observability snapshots.
        let validCall = makeRecipeToolCall(
            name: "plugin__obs_probe__inspect",
            input: #"{"tags":["alpha","beta"]}"#
        )
        let executed = await executeRecipeCall(
            runtime: runtime,
            toolCall: validCall,
            snapshot: snapshot,
            bridge: bridge,
            runId: runId,
            executionPolicy: fullAutonomy
        )
        guard case .completed(let messages) = executed else {
            return XCTFail("expected plugin completion: \(executed)")
        }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: validCall.toolCallId))
        XCTAssertFalse(output.contains("DO_NOT_LEAK"))
        XCTAssertFalse(output.contains("PRIVATE_ARG_BODY"))
        XCTAssertFalse(output.contains("leak-call"))

        let parsed = try XCTUnwrap(parse(output))
        XCTAssertEqual(parsed["ok"] as? Bool, true, output)
        let res = try XCTUnwrap(parsed["result"] as? [String: Any])

        // Freeze checks
        XCTAssertEqual(res["hostFrozen"] as? Bool, true)
        XCTAssertEqual(res["histFrozen"] as? Bool, true)
        XCTAssertEqual(res["pluginsFrozen"] as? Bool, true)
        XCTAssertEqual(res["metricsFrozen"] as? Bool, true)
        XCTAssertEqual(res["eventsFrozen"] as? Bool, true)
        XCTAssertEqual(res["mutateThrew"] as? Bool, true)
        XCTAssertEqual(res["crossScopeCount"] as? Int, 0)
        XCTAssertEqual(res["unknownEventsCount"] as? Int, 0)

        // executionHistory contains current run calls (import + write + read + rejected inspect) and NO other run
        let hist = try XCTUnwrap(res["hist"] as? [[String: Any]])
        XCTAssertEqual(hist.count, 4)
        let writeEntry = try XCTUnwrap(hist.first { ($0["callId"] as? String) == "w-1" })
        let readEntry = try XCTUnwrap(hist.first { ($0["callId"] as? String) == "r-1" })
        XCTAssertEqual(writeEntry["verificationStatus"] as? String, "verified")
        XCTAssertEqual(readEntry["verificationOf"] as? String, "w-1")

        // host.plugins() returns exact 7 fields
        let plugins = try XCTUnwrap(res["plugins"] as? [[String: Any]])
        XCTAssertEqual(plugins.count, 1)
        let plugin = plugins[0]
        XCTAssertEqual(Set(plugin.keys), ["id", "name", "version", "enabled", "tools", "packageHash", "errorCode"])
        XCTAssertEqual(plugin["id"] as? String, "obs_probe")
        XCTAssertEqual(plugin["version"] as? String, "1.2.3")
        XCTAssertEqual(plugin["enabled"] as? Bool, true)
        XCTAssertEqual(plugin["tools"] as? [String], ["plugin__obs_probe__inspect"])
        XCTAssertEqual(plugin["packageHash"] as? String, try pluginStore.readLivePlugin(id: "obs_probe").hash)
        XCTAssertTrue(plugin["errorCode"] is NSNull)

        // host.metrics() distinguishes current_task vs recent (which includes other-session-run)
        let taskMetrics = try XCTUnwrap(res["metrics"] as? [String: Any])
        XCTAssertEqual(taskMetrics["scope"] as? String, "current_task")
        XCTAssertEqual(taskMetrics["totalCalls"] as? Int, 4)
        XCTAssertEqual(res["recentTotal"] as? Int, 5)

        // host.events({ kind: "plugin" }) includes the import event
        let pluginEvents = try XCTUnwrap(res["pluginEvents"] as? [[String: Any]])
        XCTAssertTrue(pluginEvents.contains {
            ($0["kind"] as? String) == "plugin"
                && ($0["target"] as? String) == "obs_probe"
                && ($0["outcome"] as? String) == "imported"
        })
    }

    func testPluginSDKDocumentsObservabilityAPIsAndJSONSchemaKeywords() throws {
        let sdk = IOSPluginDevelopmentSDK.response()
        for token in [
            "minItems", "maxItems", "minLength", "maxLength", "minimum", "maximum", "default",
            "host.catalog()", "host.plugins()", "host.executionHistory", "host.metrics", "host.events",
        ] {
            XCTAssertTrue(sdk.contains(token), "plugin_sdk must document \(token)")
        }
    }
}

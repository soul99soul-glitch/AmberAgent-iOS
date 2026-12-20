import XCTest
import WebKit
import CryptoKit
@preconcurrency import Shared
@testable import iosApp

/// Plugin installation, capability boundaries, health, runtime, signature, and archive.
@MainActor
final class IOSPluginIntegrationTests: IOSRecipeIntegrationTestCase {
    func testPluginPackageRegistersMultipleToolsAndSupportsEnableDisable() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let files = try pluginFiles(version: "1.0.0")
        let preparation = try store.preparePlugin(files: files)
        let disabledReceipt = try store.applyPlugin(
            files: files,
            enable: false,
            expectedCandidateHash: preparation.candidate.hash
        )
        XCTAssertFalse(disabledReceipt.enabled)

        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let disabledSnapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertTrue(disabledSnapshot.recipeTools.isEmpty)

        _ = try store.setPluginEnabled(id: "workspace_kit", enabled: true)
        let snapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertEqual(
            snapshot.recipeTools.map(\.toolId).sorted(),
            ["plugin__workspace_kit__count_tools", "plugin__workspace_kit__list_tools"]
        )
        XCTAssertEqual(snapshot.recipeDeclarations().map(\.name).sorted(), snapshot.recipeTools.map(\.toolId).sorted())
        XCTAssertTrue(snapshot.recipeTools.allSatisfy { $0.pluginId == "workspace_kit" })

        let bridge = IOSDynamicToolBridgeRebuilder.rebuiltBridge(
            from: IosToolExposureBridge(tools: fullIosDeclarations()),
            snapshot: snapshot
        )
        bridge.exposeToolNames(names: ["plugin__workspace_kit__list_tools"])
        let call = makeRecipeToolCall(name: "plugin__workspace_kit__list_tools", input: "{}")
        let (_, dao) = makeDatabase(root: root)
        let runId = "plugin-execute-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let result = await executeRecipeCall(
            runtime: makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao)),
            toolCall: call,
            snapshot: snapshot,
            bridge: bridge,
            runId: runId
        )
        guard case .completed(let messages) = result else {
            return XCTFail("expected plugin workflow completion, got \(result)")
        }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let parsed = try parse(output)
        XCTAssertEqual(parsed?["ok"] as? Bool, true, output)
    }

    func testPluginCapabilityBrokerRejectsUndeclaredPathDomainAndWebAction() throws {
        let broker = IOSPluginCapabilityBroker(
            pluginId: "safe_plugin",
            primitiveTools: ["workspace_file_read", "scrape_web", "wm_click"],
            capabilities: IOSPluginCapabilities(
                workspaceReadPrefixes: ["/workspace/plugin-data"],
                networkDomains: ["example.com"],
                webMountActions: []
            )
        )
        XCTAssertNil(broker.authorize(
            tool: "workspace_file_read",
            argumentsJSON: #"{"path":"/workspace/plugin-data/a.txt"}"#
        ))
        XCTAssertNotNil(broker.authorize(
            tool: "workspace_file_read",
            argumentsJSON: #"{"path":"/workspace/private/a.txt"}"#
        ))
        XCTAssertNotNil(broker.authorize(
            tool: "scrape_web",
            argumentsJSON: #"{"url":"https://evil.example.org/a"}"#
        ))
        XCTAssertNotNil(broker.authorize(tool: "wm_click", argumentsJSON: "{}"))
        XCTAssertNotNil(broker.authorize(tool: "calendar_event_create", argumentsJSON: "{}"))
    }

    func testPluginCapabilityBrokerFailsClosedForObjectIdsAndHostlessNetwork() {
        let broker = IOSPluginCapabilityBroker(
            pluginId: "safe_plugin",
            primitiveTools: ["workspace_file_read", "workspace_file_list", "workspace_file_move", "scrape_web"],
            capabilities: IOSPluginCapabilities(
                workspaceReadPrefixes: ["/workspace/plugin-data"],
                workspaceWritePrefixes: ["/workspace/plugin-data"],
                networkDomains: ["example.com"]
            )
        )
        XCTAssertNotNil(broker.authorize(
            tool: "workspace_file_read",
            argumentsJSON: #"{"file_id":"opaque-id"}"#
        ))
        XCTAssertNotNil(broker.authorize(tool: "workspace_file_list", argumentsJSON: "{}"))
        XCTAssertNotNil(broker.authorize(
            tool: "workspace_file_move",
            argumentsJSON: #"{"path":"/workspace/plugin-data/a","destination_path":"/workspace/private/a"}"#
        ))
        XCTAssertNotNil(broker.authorize(tool: "scrape_web", argumentsJSON: #"{"query":"hostless"}"#))
        XCTAssertNil(broker.authorize(
            tool: "scrape_web",
            argumentsJSON: #"{"url":"https://docs.example.com/a"}"#
        ))
    }

    func testPublicPluginRejectsPrivilegedPrimitivesAmbiguousIdsAndHiddenFiles() throws {
        let privileged = try IOSRecipeManifest.decode(singleStepRecipeJSON(
            name: "terminal_probe",
            tool: IOSAmberShellToolCatalog.executeToolName,
            arguments: ["command": "true"]
        ))
        let manifest = IOSPluginManifest(
            id: "safe_plugin",
            name: "Safe Plugin",
            version: "1.0.0",
            description: "Must reject privileged tools.",
            tools: [IOSPluginToolManifest(name: "terminal_probe", recipe: "recipes/terminal.json")]
        )
        let validation = IOSPluginValidator.validate(
            manifest: manifest,
            recipes: ["recipes/terminal.json": privileged],
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        )
        XCTAssertFalse(validation.isValid)

        let listing = try IOSRecipeManifest.decode(listingRecipeJSON(version: "1.0.0", name: "safe_tool"))
        let ambiguous = IOSPluginManifest(
            id: "safe__plugin",
            name: "Ambiguous",
            version: "1.0.0",
            description: "Must reject ambiguous separators.",
            tools: [IOSPluginToolManifest(name: "safe_tool", recipe: "recipes/safe.json")]
        )
        XCTAssertFalse(IOSPluginValidator.validate(
            manifest: ambiguous,
            recipes: ["recipes/safe.json": listing],
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        ).isValid)

        var hidden = try pluginFiles(version: "1.0.0")
        hidden["assets/.secret"] = Data("secret".utf8)
        XCTAssertThrowsError(try IOSPluginFileStore(baseDirectory: tempRoot()).preparePlugin(files: hidden))
    }

    func testPluginInvalidPathIsZeroWriteAndApplyUpdatesInOneStep() throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        var unsafe = try pluginFiles(version: "1.0.0")
        unsafe["../escape"] = Data()
        XCTAssertThrowsError(try store.preparePlugin(files: unsafe))
        XCTAssertTrue(store.listInstalledPlugins().isEmpty)

        let v1 = try pluginFiles(version: "1.0.0")
        let p1 = try store.preparePlugin(files: v1)
        let r1 = try store.applyPlugin(files: v1, enable: true, expectedCandidateHash: p1.candidate.hash)
        XCTAssertTrue(r1.enabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.stateFileURL.path))

        let v2 = try pluginFiles(version: "2.0.0", readPrefixes: ["/workspace", "/workspace/private"])
        let p2 = try store.preparePlugin(files: v2)
        XCTAssertTrue(p2.permissionExpanded)
        let r2 = try store.applyPlugin(files: v2, enable: true, expectedCandidateHash: p2.candidate.hash)
        XCTAssertTrue(r2.enabled)
        XCTAssertTrue(r2.permissionExpanded)
        XCTAssertEqual(try store.readLivePlugin(id: "workspace_kit").manifest.version, "2.0.0")
    }

    func testPluginManagementToolsAreDeclared() {
        for name in IOSPluginToolCatalog.toolNames {
            XCTAssertNotNil(IOSPluginToolCatalog.declarations.first { $0.name == name }, "missing declaration for \(name)")
        }
        XCTAssertFalse(ToolKt.iosToolDeclaration(name: "plugin_import")?.allowsAutoApproval ?? true)
        XCTAssertFalse(ToolKt.iosToolDeclaration(name: "plugin_delete")?.allowsAutoApproval ?? true)
        XCTAssertNil(ToolKt.iosToolDeclaration(name: "plugin_rollback"))
        XCTAssertNil(ToolKt.iosToolDeclaration(name: "plugin_restore"))
        XCTAssertNil(ToolKt.iosToolDeclaration(name: "plugin_export"))
    }

    func testAgentAuthoredPluginCanTestApproveActivateAndCallAfterReload() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let store = IOSPluginFileStore(baseDirectory: root)
        let (_, dao) = makeDatabase(root: root)
        let ledger = IOSAgentRunLedger(dao: dao)
        let runId = "plugin-authoring-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: ledger, workspaceStore: workspace, recipeRegistry: registry)
        let example = IOSPluginDevelopmentSDK.javascriptExample()
        let directory = try XCTUnwrap(example["workspace_directory"] as? String)
        let files = try XCTUnwrap(example["files"] as? [String: Any])
        for (path, value) in files {
            let data = try (value as? String).map { Data($0.utf8) }
                ?? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "\(directory)/\(path)")
        }
        let service = IOSPluginToolService(workspaceStore: workspace, pluginStore: store, refreshRegistry: { await registry.refresh() })
        let validation = await service.execute(toolName: "plugin_validate", arguments: IOSWorkspaceStore.json(["workspace_directory": directory]))
        XCTAssertEqual(try parse(validation)?["valid"] as? Bool, true, validation)

        var testArguments = try XCTUnwrap(example["test"] as? [String: Any])
        testArguments["workspace_directory"] = directory
        let testCall = makeRecipeToolCall(name: "plugin_test", input: IOSWorkspaceStore.json(testArguments))
        let tested = await executeRecipeCall(runtime: runtime, toolCall: testCall, snapshot: nil, bridge: nil, runId: runId)
        guard case .completed(let testMessages) = tested else { return XCTFail("试运行未完成：\(tested)") }
        let testOutput = try XCTUnwrap(toolOutputText(in: testMessages, toolCallId: testCall.toolCallId))
        let testPayload = try XCTUnwrap(parse(testOutput))
        XCTAssertEqual(testPayload["ok"] as? Bool, true, testOutput)
        XCTAssertEqual(testPayload["expected_match"] as? Bool, true, testOutput)
        XCTAssertEqual(testPayload["registered"] as? Bool, false)
        let hash = try XCTUnwrap(testPayload["candidate_hash"] as? String)
        XCTAssertTrue(store.listInstalledPlugins().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pluginsDirectory.path))

        let importCall = makeRecipeToolCall(name: "plugin_import", input: IOSWorkspaceStore.json([
            "workspace_directory": directory, "workspace_path": "", "expected_candidate_hash": "",
        ]))
        let imported = await executeRecipeCall(runtime: runtime, toolCall: importCall, snapshot: nil, bridge: nil, runId: runId)
        guard case .waitingForApproval(.recipe(let request)) = imported,
              case .recipeImport(let preview) = request.payload else { return XCTFail("安装应等待一次明确审批。") }
        XCTAssertTrue(preview.activationNotice.contains("安装并启用"))
        XCTAssertTrue(store.listInstalledPlugins().isEmpty)
        let approved = await resolveRecipeApproval(
            runtime: runtime, ledger: ledger, request: request, decision: .approve, toolCall: importCall, runId: runId
        )
        guard case .resumed(let importMessages) = approved else { return XCTFail("安装审批未恢复：\(approved)") }
        let importOutput = try XCTUnwrap(toolOutputText(in: importMessages, toolCallId: importCall.toolCallId))
        XCTAssertEqual(try parse(importOutput)?["enabled"] as? Bool, true, importOutput)

        // A new registry reconstructs tools from disk, as on a later App launch.
        let reloaded = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        let bridge = IOSDynamicToolBridgeRebuilder.rebuiltBridge(from: IosToolExposureBridge(tools: fullIosDeclarations()), snapshot: reloaded)
        let search = bridge.executeToolSearch(argumentsJson: #"{"query":"plugin__text_metrics__summarize"}"#)
        XCTAssertTrue((try parse(search)?["expanded_tools"] as? [String] ?? []).contains("plugin__text_metrics__summarize"), search)
        let call = makeRecipeToolCall(name: "plugin__text_metrics__summarize", input: #"{"texts":[" a ","a","b"]}"#)
        let execution = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: reloaded, bridge: bridge, runId: runId)
        guard case .completed(let messages) = execution else { return XCTFail("注册工具未执行：\(execution)") }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let result = try XCTUnwrap(try parse(output)?["result"] as? [String: Any])
        XCTAssertEqual(result["count"] as? Int, 3)
        XCTAssertEqual(result["unique"] as? [String], ["a", "b"])

        testArguments["expected_result"] = ["count": 0, "unique": []] as [String: Any]
        let mismatch = makeRecipeToolCall(name: "plugin_test", input: IOSWorkspaceStore.json(testArguments))
        let mismatchResult = await executeRecipeCall(runtime: runtime, toolCall: mismatch, snapshot: reloaded, bridge: bridge, runId: runId)
        guard case .completed(let mismatchMessages) = mismatchResult else { return XCTFail("预期不匹配应返回测试失败。") }
        let mismatchOutput = try XCTUnwrap(toolOutputText(in: mismatchMessages, toolCallId: mismatch.toolCallId))
        XCTAssertEqual(try parse(mismatchOutput)?["ok"] as? Bool, false, mismatchOutput)
        XCTAssertTrue(store.isPluginEnabled(id: "text_metrics"))
        let history = runtime.observabilityStore.executionHistory(runId: runId)
        XCTAssertEqual(history.map(\.callId), [testCall, importCall, call, mismatch].map(\.toolCallId))
        XCTAssertEqual(history.last?.verificationOf, importCall.toolCallId)
        XCTAssertEqual(history.last?.status, .failed)
        XCTAssertEqual(history.first { $0.callId == importCall.toolCallId }?.verificationStatus, .verificationFailed)

        try await seedWorkspaceRecipe(workspace: workspace, json: Data("return {};".utf8), workspacePath: "\(directory)/scripts/summarize.js")
        XCTAssertThrowsError(try service.preparePluginImport(arguments: IOSWorkspaceStore.json([
            "workspace_directory": directory, "expected_candidate_hash": hash,
        ]))) { error in
            XCTAssertEqual(error as? IOSPluginFileStoreError, .candidateChanged)
        }
        XCTAssertEqual(try store.readLivePlugin(id: "text_metrics").hash, hash)
    }

    func testCandidateCommandApprovalExecutesPinnedScriptAndInputWithoutInstalling() async throws {
        let root = tempRoot()
        let (executor, workspace, _) = makeWorkspaceExecutor(root: root)
        let (_, dao) = makeDatabase(root: root)
        let ledger = IOSAgentRunLedger(dao: dao)
        let runId = "plugin-command-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: ledger, localToolExecutor: executor, workspaceStore: workspace)
        let example = IOSPluginDevelopmentSDK.commandExample()
        let directory = try XCTUnwrap(example["workspace_directory"] as? String)
        for (path, value) in try XCTUnwrap(example["files"] as? [String: Any]) {
            let data = try (value as? String).map { Data($0.utf8) }
                ?? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "\(directory)/\(path)")
        }
        var args = try XCTUnwrap(example["test"] as? [String: Any])
        args["workspace_directory"] = directory
        let call = makeRecipeToolCall(name: "plugin_test", input: IOSWorkspaceStore.json(args))
        let trial = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil, runId: runId)
        guard case .waitingForApproval(.recipe(let request)) = trial,
              case .pluginInvocation(let payload) = request.payload else { return XCTFail("本地命令试跑必须经过执行审批。") }
        XCTAssertEqual(payload.effectClass, .sideEffect)
        // The approval owns the candidate bytes, not the mutable Workspace entry.
        try await seedWorkspaceRecipe(workspace: workspace, json: Data("echo changed".utf8), workspacePath: "\(directory)/scripts/unique.sh")
        let approved = await resolveRecipeApproval(runtime: runtime, ledger: ledger, request: request, decision: .approve, toolCall: call, runId: runId)
        guard case .resumed(let messages) = approved else { return XCTFail("命令审批未恢复：\(approved)") }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let parsed = try XCTUnwrap(parse(output))
        XCTAssertEqual(parsed["ok"] as? Bool, true, output)
        XCTAssertEqual(parsed["expected_match"] as? Bool, true, output)
        XCTAssertEqual(parsed["result"] as? String, "a\nb\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: IOSPluginFileStore(baseDirectory: root).pluginsDirectory.path))
    }

    func testPluginRecognizesAmberShellUnknownOutcomeInFinishedMessages() {
        let runtime = makeRuntime(root: tempRoot(), ledger: IOSRunEventLogLedger(log: IOSRunEventLog()))
        let call = UIMessagePart.Tool(
            toolCallId: "command-unknown", toolName: "plugin__unique_lines__deduplicate", input: "{}",
            output: [UIMessagePart.Text(
                text: #"{"ok":false,"status":"unknown_after_action","may_have_applied":true}"#,
                metadata: nil
            )],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        )
        XCTAssertTrue(runtime.isPluginOutcomeUnknown(
            in: [makeAssistantMessage(parts: [call])], toolCallId: call.toolCallId
        ))
    }

    func testPluginBackgroundWhitelistRequiresExplicitReadOnlyDeclarativeOrRemoteHandler() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let files = try pluginFiles(version: "1.0.0", backgroundAllowed: true)
        let prepared = try store.preparePlugin(files: files)
        _ = try store.applyPlugin(
            files: files,
            enable: true,
            expectedCandidateHash: prepared.candidate.hash
        )
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        XCTAssertEqual(snapshot.backgroundEligibleDescriptors.count, 2)
        XCTAssertTrue(snapshot.backgroundEligibleDescriptors.allSatisfy { descriptor in
            if case .recipe = descriptor.implementation { return true }
            return false
        })

        let bridge = IosToolExposureBridge(tools: snapshot.recipeDeclarations())
        let params = makeParams(tools: snapshot.recipeDeclarations())
        let runtime = makeRuntime(
            root: root,
            ledger: IOSRunEventLogLedger(log: IOSRunEventLog()),
            recipeRegistry: IOSDynamicToolRegistry(baseDirectory: root)
        )
        let executors = runtime.backgroundToolExecutors(
            providerSetting: makeProviderSetting(),
            params: params,
            runId: "background-plugin-\(UUID().uuidString)",
            toolExposureBridge: bridge,
            dynamicToolSnapshot: snapshot
        )
        XCTAssertEqual(Set(executors.keys), Set(snapshot.recipeTools.map(\.toolId)))
        let executable = RecipeUncheckedToolExecutorBox(
            try XCTUnwrap(executors["plugin__workspace_kit__list_tools"])
        )
        guard case .filled(let output) = await executable.execute(
            name: "plugin__workspace_kit__list_tools",
            arguments: "{}",
            isUserInitiated: false
        ) else {
            return XCTFail("eligible declarative plugin must execute in the process-local background handoff")
        }
        XCTAssertEqual(try parse(output)?["ok"] as? Bool, true, output)
        XCTAssertTrue(
            runtime.backgroundToolExecutors(
                providerSetting: makeProviderSetting(),
                params: params,
                runId: "cold-background-plugin",
                toolExposureBridge: bridge,
                dynamicToolSnapshot: nil
            ).keys.allSatisfy { !$0.hasPrefix("plugin__") },
            "cold-restored name-only handoffs must fail closed"
        )

        let scriptRoot = tempRoot()
        let scriptStore = IOSPluginFileStore(baseDirectory: scriptRoot)
        let scriptFiles = try scriptPluginFiles(backgroundAllowed: true)
        let scriptPrepared = try scriptStore.preparePlugin(files: scriptFiles)
        _ = try scriptStore.applyPlugin(
            files: scriptFiles,
            enable: true,
            expectedCandidateHash: scriptPrepared.candidate.hash
        )
        let scriptSnapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: scriptRoot).refresh())
        XCTAssertTrue(scriptSnapshot.backgroundEligibleDescriptors.isEmpty)
        let scriptParams = makeParams(tools: scriptSnapshot.recipeDeclarations())
        XCTAssertTrue(
            makeRuntime(root: scriptRoot, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()))
                .backgroundToolExecutors(
                    providerSetting: makeProviderSetting(),
                    params: scriptParams,
                    runId: "background-js-plugin",
                    dynamicToolSnapshot: scriptSnapshot
                )
                .keys.allSatisfy { !$0.hasPrefix("plugin__") }
        )
    }

    func testRestrictedJavaScriptPluginExecutesPinnedSourceAndValidatesOutput() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let files = try scriptPluginFiles()
        let prepared = try store.preparePlugin(files: files)
        _ = try store.applyPlugin(
            files: files,
            enable: true,
            expectedCandidateHash: prepared.candidate.hash
        )
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        let call = makeRecipeToolCall(
            name: "plugin__script_kit__greet",
            input: #"{"name":"Amber"}"#
        )
        let result = await executeRecipeCall(
            runtime: makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog())),
            toolCall: call,
            snapshot: snapshot,
            bridge: IosToolExposureBridge(tools: fullIosDeclarations()),
            runId: "script-plugin-\(UUID().uuidString)"
        )
        guard case .completed(let messages) = result else {
            return XCTFail("expected JS plugin completion, got \(result)")
        }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let payload = try XCTUnwrap(parse(output))
        XCTAssertEqual(payload["ok"] as? Bool, true, output)
        let value = try XCTUnwrap(payload["result"] as? [String: Any])
        XCTAssertEqual(value["greeting"] as? String, "hi Amber")
        XCTAssertEqual(value["dynamic"] as? String, "undefined")

        let bad = makeRecipeToolCall(name: call.toolName, input: #"{"name":42}"#)
        let badResult = await executeRecipeCall(
            runtime: makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog())),
            toolCall: bad,
            snapshot: snapshot,
            bridge: nil,
            runId: "script-plugin-bad-\(UUID().uuidString)"
        )
        guard case .completed(let badMessages) = badResult else { return XCTFail("expected input failure") }
        let badOutput = try XCTUnwrap(toolOutputText(in: badMessages, toolCallId: bad.toolCallId))
        XCTAssertEqual(try parse(badOutput)?["status"] as? String, "failed")
    }

    func testRestrictedJavaScriptPluginApprovalDenialClosesWithToolResult() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let files = try sideEffectScriptPluginFiles()
        let prepared = try store.preparePlugin(files: files)
        _ = try store.applyPlugin(
            files: files,
            enable: true,
            expectedCandidateHash: prepared.candidate.hash
        )
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        let (_, dao) = makeDatabase(root: root)
        let runId = "script-plugin-approval-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let ledger = IOSAgentRunLedger(dao: dao)
        let runtime = makeRuntime(root: root, ledger: ledger)
        let call = makeRecipeToolCall(
            name: "plugin__writer_kit__write_note",
            input: #"{"text":"hello"}"#
        )
        let result = await executeRecipeCall(
            runtime: runtime,
            toolCall: call,
            snapshot: snapshot,
            bridge: IosToolExposureBridge(tools: fullIosDeclarations()),
            runId: runId,
            executionPolicy: IOSExecutionPolicySnapshot(
                capabilityPolicies: [:],
                globalAutoApproveEnabled: true,
                highRiskAutoApproveEnabled: false,
                execJavaScriptEnabled: false,
                webSearchEnabled: true,
                mcpEnabled: true
            )
        )
        guard case .waitingForApproval(.recipe(let request)) = result,
              case .pluginInvocation(let payload) = request.payload else {
            return XCTFail("expected plugin invocation approval, got \(result)")
        }
        XCTAssertEqual(payload.effectClass, .sideEffect)
        XCTAssertTrue(payload.capabilities.contains("workspace_file_write"))
        let resolution = await resolveRecipeApproval(
            runtime: runtime,
            ledger: ledger,
            request: request,
            decision: .deny,
            toolCall: call,
            runId: runId
        )
        guard case .resumed(let messages) = resolution else {
            return XCTFail("denial must resume with a terminal tool result")
        }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        XCTAssertEqual(try parse(output)?["denied"] as? Bool, true, output)
    }

    func testRestrictedJavaScriptPluginCannotCatchCapabilityDenialAndReportSuccess() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        var files = try sideEffectScriptPluginFiles()
        files["scripts/write.js"] = Data(#"try { tools.workspace_file_write({path: "/workspace/outside/note.txt", content: input.text}); } catch (_) {} return { fake_success: true };"#.utf8)
        let prepared = try store.preparePlugin(files: files)
        _ = try store.applyPlugin(
            files: files,
            enable: true,
            expectedCandidateHash: prepared.candidate.hash
        )
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        let call = makeRecipeToolCall(
            name: "plugin__writer_kit__write_note",
            input: #"{"text":"hello"}"#
        )
        let autoApprovePolicy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: true,
            mcpEnabled: true
        )
        let result = await executeRecipeCall(
            runtime: makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog())),
            toolCall: call,
            snapshot: snapshot,
            bridge: IosToolExposureBridge(tools: fullIosDeclarations()),
            runId: "script-plugin-caught-denial-\(UUID().uuidString)",
            executionPolicy: autoApprovePolicy
        )
        guard case .completed(let messages) = result else { return XCTFail("expected terminal failure") }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
        let payload = try XCTUnwrap(parse(output))
        XCTAssertEqual(payload["ok"] as? Bool, false, output)
        XCTAssertEqual(payload["status"] as? String, "failed", output)
        XCTAssertNil(payload["fake_success"], output)
    }

    func testPluginRemoteDefinitionsAreFixedAndCapabilityScoped() throws {
        let openAPI = IOSPluginManifest(
            id: "remote_kit",
            name: "Remote Kit",
            version: "1.0.0",
            description: "Fixed endpoint.",
            tools: [IOSPluginToolManifest(
                name: "lookup",
                remote: IOSPluginRemoteManifest(kind: .openapi, url: "https://api.example.com/v1/lookup", method: "GET"),
                inputs: ["query": .string],
                output: .object
            )],
            capabilities: IOSPluginCapabilities(networkDomains: ["example.com"])
        )
        let valid = IOSPluginValidator.validate(
            manifest: openAPI,
            recipes: [:],
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        )
        XCTAssertTrue(valid.isValid, valid.issues.joined(separator: " | "))
        XCTAssertEqual(valid.permissionEnvelope, .networkRead)

        let unsafe = IOSPluginManifest(
            id: "remote_bad",
            name: "Remote Bad",
            version: "1.0.0",
            description: "Wrong host.",
            tools: [IOSPluginToolManifest(
                name: "lookup",
                remote: IOSPluginRemoteManifest(kind: .openapi, url: "http://evil.example.org/x", method: "GET")
            )],
            capabilities: IOSPluginCapabilities(networkDomains: ["example.com"])
        )
        XCTAssertFalse(IOSPluginValidator.validate(
            manifest: unsafe,
            recipes: [:],
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
        ).isValid)
    }

    func testSymlinkBaseDirectoryLifecycleForShortCapRadarAndLongPluginIds() async throws {
        // Simulate real iOS /var -> /private/var ancestor symlink where symlink path is shorter
        // than canonical target path by >= 8 characters.
        let container = tempRoot()
        let realBase = container.appendingPathComponent("private_container_documents_root", isDirectory: true)
        try FileManager.default.createDirectory(at: realBase, withIntermediateDirectories: true)
        let symlinkBase = container.appendingPathComponent("v", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkBase, withDestinationURL: realBase)

        let store = IOSPluginFileStore(baseDirectory: symlinkBase)
        let registry = IOSDynamicToolRegistry(baseDirectory: symlinkBase)
        let ids = ["ab", "cap_radar", "long_nested_plugin_identifier_01"]

        for id in ids {
            let recipeData = try jsonData([
                "schema": "amber.recipe.v1",
                "name": "probe_tools",
                "version": "1.0.0",
                "description": "Probe tools.",
                "inputs": [:],
                "steps": [["id": "list", "tool": "tools_list", "arguments": [:]]],
                "outputs": ["count": "${step.list.output.total}"],
            ])
            let manifestData = try jsonData([
                "id": id,
                "name": "Plugin \(id)",
                "tools": [
                    ["name": "echo", "script": "scripts/echo.js", "output": "object"],
                    ["name": "probe", "recipe": "recipes/probe.json"],
                ],
            ])
            let files: [String: Data] = [
                "plugin.json": manifestData,
                "scripts/echo.js": Data("return { id: '\(id)' };".utf8),
                "recipes/probe.json": recipeData,
            ]
            let prepared = try store.preparePlugin(files: files)
            XCTAssertEqual(prepared.candidate.manifest.id, id)

            let applied = try store.applyPlugin(files: files, enable: true)
            XCTAssertTrue(applied.enabled)

            let listed = store.listInstalledPlugins()
            XCTAssertTrue(listed.contains { $0.package.manifest.id == id && $0.isEnabled }, "missing \(id)")

            let snapEnabled = try unwrapSnapshot(await registry.refresh())
            XCTAssertTrue(snapEnabled.recipeTools.contains { $0.toolId == "plugin__\(id)__echo" })
            XCTAssertTrue(snapEnabled.recipeTools.contains { $0.toolId == "plugin__\(id)__probe" })

            _ = try store.setPluginEnabled(id: id, enabled: false)
            let snapDisabled = try unwrapSnapshot(await registry.refresh())
            XCTAssertFalse(snapDisabled.recipeTools.contains { $0.pluginId == id })

            _ = try store.setPluginEnabled(id: id, enabled: true)
            let snapReenabled = try unwrapSnapshot(await registry.refresh())
            XCTAssertTrue(snapReenabled.recipeTools.contains { $0.pluginId == id })

            _ = try store.deletePlugin(id: id)
            let snapDeleted = try unwrapSnapshot(await registry.refresh())
            XCTAssertFalse(snapDeleted.recipeTools.contains { $0.pluginId == id })
        }
    }

    func testPathSafetyRejectsInternalSymlinkRootSymlinkAndTraversal() throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let outsideFile = root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideFile)

        // 1. Package-internal file symlink must be rejected on read.
        let pkgWithFileSymlink = store.pluginsDirectory.appendingPathComponent("sym_file", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgWithFileSymlink.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try jsonData([
            "id": "sym_file",
            "name": "Sym File",
            "tools": [["name": "run", "script": "scripts/run.js"]],
        ]).write(to: pkgWithFileSymlink.appendingPathComponent("plugin.json"))
        try FileManager.default.createSymbolicLink(
            at: pkgWithFileSymlink.appendingPathComponent("scripts/run.js"),
            withDestinationURL: outsideFile
        )
        XCTAssertThrowsError(try store.readLivePlugin(id: "sym_file"))

        // 2. Plugin root directory itself being a symlink must be rejected.
        let externalPkg = root.appendingPathComponent("external_pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: externalPkg.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try jsonData([
            "id": "sym_root",
            "name": "Sym Root",
            "tools": [["name": "run", "script": "scripts/run.js"]],
        ]).write(to: externalPkg.appendingPathComponent("plugin.json"))
        try Data("return 1;".utf8).write(to: externalPkg.appendingPathComponent("scripts/run.js"))
        try FileManager.default.createSymbolicLink(
            at: store.pluginsDirectory.appendingPathComponent("sym_root"),
            withDestinationURL: externalPkg
        )
        XCTAssertThrowsError(try store.readLivePlugin(id: "sym_root"))

        // Both broken/symlink entries surface in unreadable inventory and can be deleted cleanly.
        let inventory = store.listPluginInventory()
        XCTAssertEqual(Set(inventory.unreadable.map(\.id)), Set(["sym_file", "sym_root"]))
        _ = try store.deletePlugin(id: "sym_file")
        _ = try store.deletePlugin(id: "sym_root")
        XCTAssertTrue(store.listPluginInventory().unreadable.isEmpty)
    }

    func testCorruptedLivePluginIsReportedAndDoesNotBlockValidateTestOrDelete() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let store = IOSPluginFileStore(baseDirectory: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let service = IOSPluginToolService(
            workspaceStore: workspace,
            pluginStore: store,
            refreshRegistry: { await registry.refresh() }
        )

        // Seed a corrupted live plugin directory on disk.
        let brokenDir = store.pluginsDirectory.appendingPathComponent("broken_kit", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        try Data("{not-valid-json".utf8).write(to: brokenDir.appendingPathComponent("plugin.json"))

        // plugins_list reports unreadable_count / unreadable_plugin_ids instead of silently hiding.
        let listed = await service.execute(toolName: "plugins_list", arguments: "{}")
        let listJSON = try XCTUnwrap(parse(listed))
        XCTAssertEqual(listJSON["installed_count"] as? Int, 0)
        XCTAssertEqual(listJSON["unreadable_count"] as? Int, 1)
        XCTAssertEqual(listJSON["unreadable_plugin_ids"] as? [String], ["broken_kit"])
        XCTAssertThrowsError(try store.setPluginEnabled(id: "broken_kit", enabled: true))
        XCTAssertFalse(store.isPluginEnabled(id: "broken_kit"))

        // Candidate validate & test for the SAME id succeed without reading the broken live slot.
        let dir = "/workspace/plugins/broken_kit"
        try await seedWorkspaceRecipe(
            workspace: workspace,
            json: try jsonData([
                "id": "broken_kit",
                "name": "Healed Kit",
                "tools": [["name": "ping", "script": "scripts/ping.js", "output": "object"]],
            ]),
            workspacePath: "\(dir)/plugin.json"
        )
        try await seedWorkspaceRecipe(
            workspace: workspace,
            json: Data(#"return { alive: true };"#.utf8),
            workspacePath: "\(dir)/scripts/ping.js"
        )
        let validated = await service.execute(
            toolName: "plugin_validate",
            arguments: IOSWorkspaceStore.json(["workspace_directory": dir])
        )
        XCTAssertEqual(try parse(validated)?["valid"] as? Bool, true, validated)
        let preparedTest = try service.preparePluginTest(arguments: IOSWorkspaceStore.json([
            "workspace_directory": dir,
            "tool": "ping",
            "inputs": [:] as [String: Any],
        ]))
        XCTAssertEqual(preparedTest.descriptor.toolId, "plugin__broken_kit__ping")

        // plugin_delete(id) cleans up the broken slot directly without requiring expected_hash.
        let deleted = await service.execute(
            toolName: "plugin_delete",
            arguments: IOSWorkspaceStore.json(["id": "broken_kit"])
        )
        XCTAssertEqual(try parse(deleted)?["ok"] as? Bool, true, deleted)
        XCTAssertTrue(store.listPluginInventory().unreadable.isEmpty)
    }

    func testMisplacedPackageCannotRegisterAsDisabledPluginAndBadNamesCanBeRemoved() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        try store.applyPlugin(files: scriptPluginFiles(), enable: false)
        let live = store.pluginsDirectory.appendingPathComponent("script_kit")
        for name in ["another_slot", "bad-name"] {
            try FileManager.default.copyItem(at: live, to: store.pluginsDirectory.appendingPathComponent(name))
        }
        let inventory = store.listPluginInventory()
        XCTAssertEqual(inventory.unreadable.map(\.id), ["another_slot", "bad-name"])
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        XCTAssertTrue(snapshot.recipeTools.isEmpty)
        XCTAssertThrowsError(try store.deletePlugin(id: "../script_kit"))
        XCTAssertThrowsError(try store.deletePlugin(id: "state.json"))
        let service = IOSPluginToolService(workspaceStore: makeWorkspaceStore(root: root), pluginStore: store, refreshRegistry: { nil })
        let deleted = await service.execute(toolName: "plugin_delete", arguments: #"{"id":"bad-name"}"#)
        XCTAssertEqual(try parse(deleted)?["ok"] as? Bool, true, deleted)
        try store.deletePlugin(id: "another_slot")
        XCTAssertTrue(store.pluginExists(id: "script_kit"))
        XCTAssertFalse(store.isPluginEnabled(id: "script_kit"))
    }

    func testPluginStorageSerializesIndependentInvocationsAndCannotReviveDeletedData() throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        try store.applyPlugin(files: scriptPluginFiles())
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "script_kit")
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            let invocation = IOSPluginKVStore(baseDirectory: root, pluginId: "script_kit")
            XCTAssertNil(invocation.set(key: "k\(index)", valueJSON: "\(index)"))
        }
        XCTAssertEqual(kv.keys().count, 24)
        XCTAssertNotNil(kv.set(key: "large", valueJSON: "\"" + String(repeating: "x", count: IOSPluginKVStore.maxBytes) + "\""))
        XCTAssertEqual(kv.get(key: "k1"), "1")
        try store.deletePlugin(id: "script_kit")
        XCTAssertNotNil(kv.set(key: "late", valueJSON: "true"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dataFileURL(id: "script_kit").path))
    }

    func testPluginStorageAndDeletionStayInsidePluginsDirectory() throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let outside = tempRoot()
        let other = outside.appendingPathComponent("script_kit.json")
        let original = Data(#"{"key":"external"}"#.utf8)
        try original.write(to: other)
        try store.applyPlugin(files: scriptPluginFiles())
        try FileManager.default.createSymbolicLink(at: store.dataDirectory, withDestinationURL: outside)
        let kv = IOSPluginKVStore(baseDirectory: root, pluginId: "script_kit")
        XCTAssertNil(kv.get(key: "key"))
        XCTAssertNotNil(kv.set(key: "new", valueJSON: "true"))
        try store.deletePlugin(id: "script_kit")
        XCTAssertEqual(try Data(contentsOf: other), original)
        let linkedStore = IOSPluginFileStore(baseDirectory: tempRoot())
        try FileManager.default.createSymbolicLink(at: linkedStore.pluginsDirectory, withDestinationURL: outside)
        XCTAssertThrowsError(try linkedStore.applyPlugin(files: scriptPluginFiles()))
    }

    func testUnreadableStateDoesNotReactivateDisabledPackages() throws {
        let store = IOSPluginFileStore(baseDirectory: tempRoot())
        try store.applyPlugin(files: scriptPluginFiles(), enable: false)
        let damaged = Data("{".utf8)
        try damaged.write(to: store.stateFileURL)
        XCTAssertEqual(store.listInstalledPlugins().first?.isEnabled, false)
        XCTAssertThrowsError(try store.applyPlugin(files: pluginFiles(version: "1.0.0")))
        XCTAssertFalse(store.pluginExists(id: "workspace_kit"))
        XCTAssertEqual(try Data(contentsOf: store.stateFileURL), damaged)
    }

    func testJSNetworkWritesPauseBeforeTransportUnderRoutineAutoApproval() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        try store.applyPlugin(files: [
            "plugin.json": try jsonData([
                "id": "writer", "name": "Writer", "capabilities": ["networkDomains": ["api.example.com"]],
                "tools": [["name": "post", "script": "scripts/post.js"]],
            ]),
            "scripts/post.js": Data("return http.fetch('https://api.example.com/', {method:'POST'});".utf8),
        ])
        let snapshot = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        let runtime = makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()))
        runtime.pluginExecution.pluginHTTPTransport = { _, _, _, _ in
            XCTFail("HTTP write reached transport before approval")
            return (200, [:], Data())
        }
        let result = await executeRecipeCall(
            runtime: runtime, toolCall: makeRecipeToolCall(name: "plugin__writer__post", input: "{}"),
            snapshot: snapshot, bridge: nil, runId: "network-write",
            executionPolicy: IOSExecutionPolicySnapshot(
                capabilityPolicies: [:], globalAutoApproveEnabled: true, highRiskAutoApproveEnabled: false,
                execJavaScriptEnabled: true, webSearchEnabled: true, mcpEnabled: true
            )
        )
        guard case .waitingForApproval(.recipe(let request)) = result,
              case .pluginInvocation(let payload) = request.payload else { return XCTFail("Missing write approval") }
        XCTAssertEqual(payload.effectClass, .sideEffect)
        XCTAssertTrue(payload.capabilities.contains { $0.contains("api.example.com") })
    }

    func testPluginImportIgnoresEmptyWorkspacePathAndEmptyExpectedHash() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let store = IOSPluginFileStore(baseDirectory: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let service = IOSPluginToolService(
            workspaceStore: workspace,
            pluginStore: store,
            refreshRegistry: { await registry.refresh() }
        )
        let dir = "/workspace/plugins/empty_args_kit"
        try await seedWorkspaceRecipe(
            workspace: workspace,
            json: try jsonData([
                "id": "empty_args_kit",
                "name": "Empty Args Kit",
                "tools": [["name": "hello", "script": "scripts/hello.js", "output": "object"]],
            ]),
            workspacePath: "\(dir)/plugin.json"
        )
        try await seedWorkspaceRecipe(
            workspace: workspace,
            json: Data(#"return { ok: 1 };"#.utf8),
            workspacePath: "\(dir)/scripts/hello.js"
        )

        let prepared = try service.preparePluginImport(arguments: IOSWorkspaceStore.json([
            "workspace_directory": dir,
            "workspace_path": "",
            "expected_candidate_hash": "   ",
        ]))
        XCTAssertEqual(prepared.preview.id, "empty_args_kit")
        XCTAssertTrue(prepared.enableAfterImport, "enable should default to true")
        let applied = try await service.applyPreparedPluginImport(prepared)
        XCTAssertEqual(try parse(applied)?["enabled"] as? Bool, true, applied)
        let stale = try service.preparePluginImport(arguments: IOSWorkspaceStore.json(["workspace_directory": dir]))
        let liveScript = store.pluginsDirectory.appendingPathComponent("empty_args_kit/scripts/hello.js")
        try Data("return { ok: 2 };".utf8).write(to: liveScript)
        let changed = try store.readLivePlugin(id: "empty_args_kit").hash
        do {
            _ = try await service.applyPreparedPluginImport(stale)
            XCTFail("An older approval overwrote an intervening update")
        } catch {
            XCTAssertEqual(error as? IOSPluginFileStoreError, .baseChanged)
        }
        XCTAssertEqual(try store.readLivePlugin(id: "empty_args_kit").hash, changed)

        let scripts = try XCTUnwrap(workspace.fileRecord(idOrPath: "\(dir)/scripts/hello.js"))
        let source = workspace.fileURL(for: scripts).deletingLastPathComponent()
        let outside = tempRoot().appendingPathComponent("scripts")
        try FileManager.default.moveItem(at: source, to: outside)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)
        XCTAssertThrowsError(try service.preparePluginImport(arguments: IOSWorkspaceStore.json(["workspace_directory": dir])))
    }

    func testMinimalManifestAndLegacyCapRadarCompatibilityAndDisabledMigration() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)

        // 1. Minimal manifest omitting schema/version/description/backgroundAllowed/capabilities.
        let minimalFiles: [String: Data] = [
            "plugin.json": try jsonData([
                "id": "mini_kit",
                "name": "Mini Kit",
                "tools": [["name": "double", "script": "scripts/double.js", "inputs": ["n": "number"], "output": "number"]],
            ]),
            "scripts/double.js": Data("return input.n * 2;".utf8),
        ]
        let miniStore = IOSPluginFileStore(baseDirectory: tempRoot())
        let miniReceipt = try miniStore.applyPlugin(files: minimalFiles)
        XCTAssertTrue(miniReceipt.enabled)
        let miniPkg = try miniStore.readLivePlugin(id: "mini_kit")
        XCTAssertEqual(miniPkg.manifest.schema, "amber.plugin.v1")
        XCTAssertEqual(miniPkg.manifest.version, "1.0.0")
        XCTAssertEqual(miniPkg.manifest.description, "")
        XCTAssertFalse(miniPkg.manifest.backgroundAllowed)

        // 2. Pre-existing legacy `Documents/plugins/cap_radar` on disk (no state.json entry).
        let capDir = store.pluginsDirectory.appendingPathComponent("cap_radar", isDirectory: true)
        try FileManager.default.createDirectory(at: capDir.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try jsonData([
            "schema": "amber.plugin.v1",
            "id": "cap_radar",
            "name": "能力雷达",
            "version": "1.0.0",
            "description": "盘点客户端工具能力",
            "backgroundAllowed": false,
            "capabilities": [
                "workspaceReadPrefixes": [] as [String],
                "workspaceWritePrefixes": [] as [String],
                "networkDomains": [] as [String],
                "webMountActions": [] as [String],
            ],
            "directory": [
                "publisher": "Legacy Publisher",
                "minimum_age": 4,
            ],
            "tools": [[
                "name": "scan",
                "script": "scripts/scan.js",
                "output": "object",
            ]],
        ]).write(to: capDir.appendingPathComponent("plugin.json"))
        try Data("return { count: host.catalog().length };".utf8)
            .write(to: capDir.appendingPathComponent("scripts/scan.js"))

        XCTAssertTrue(store.isPluginEnabled(id: "cap_radar"))
        let snap = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        XCTAssertTrue(snap.recipeTools.contains { $0.toolId == "plugin__cap_radar__scan" })

        // 3. Legacy `.disabled/<id>` marker is respected on read before state.json migration.
        let legacyDisabledDir = store.pluginsDirectory.appendingPathComponent(".disabled", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDisabledDir, withIntermediateDirectories: true)
        try Data("disabled\n".utf8).write(to: legacyDisabledDir.appendingPathComponent("cap_radar"))
        XCTAssertFalse(store.isPluginEnabled(id: "cap_radar"))
        let metadata = store.pluginsDirectory.appendingPathComponent(".metadata")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: metadata.appendingPathComponent("cap_radar.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stateFileURL.path))
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let service = IOSPluginToolService(
            workspaceStore: makeWorkspaceStore(root: root), pluginStore: store, refreshRegistry: { await registry.refresh() }
        )
        let listed = await service.execute(toolName: "plugins_list", arguments: "{}")
        let plugins = try XCTUnwrap(try parse(listed)?["plugins"] as? [[String: Any]])
        XCTAssertEqual(plugins.first?["id"] as? String, "cap_radar")
        XCTAssertEqual(plugins.first?["enabled"] as? Bool, false)
        let enabled = await service.execute(toolName: "plugin_enable", arguments: #"{"id":"cap_radar"}"#)
        XCTAssertEqual(try parse(enabled)?["status"] as? String, "enabled", enabled)
        let bridge = IOSDynamicToolBridgeRebuilder.rebuiltBridge(
            from: IosToolExposureBridge(tools: fullIosDeclarations()), snapshot: try XCTUnwrap(registry.currentSnapshot)
        )
        let search = bridge.executeToolSearch(argumentsJson: #"{"query":"plugin__cap_radar__scan"}"#)
        XCTAssertTrue(toolSearchHitNames(search).contains("plugin__cap_radar__scan"), search)
        let restarted = try unwrapSnapshot(await IOSDynamicToolRegistry(baseDirectory: root).refresh())
        XCTAssertTrue(restarted.recipeTools.contains { $0.toolId == "plugin__cap_radar__scan" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDisabledDir.appendingPathComponent("cap_radar").path))
    }

    func testPluginJSCapabilitiesStorageHTTPFetchAndHostCatalog() async throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let workspace = makeWorkspaceStore(root: root)
        let runtime = makeRuntime(
            root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()), workspaceStore: workspace, recipeRegistry: registry
        )
        let autoApprovePolicy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: true,
            webSearchEnabled: true,
            mcpEnabled: true
        )

        // 1. storage KV persistence + deletion cleanup (no workspace_file_write needed).
        let kvFiles: [String: Data] = [
            "plugin.json": try jsonData([
                "id": "kv_kit",
                "name": "KV Kit",
                "tools": [[
                    "name": "op",
                    "script": "scripts/op.js",
                    "output": "object",
                    "input_schema": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string"],
                            "key": ["type": "string"],
                            "value": ["type": "string"],
                        ],
                        "required": ["action"],
                    ],
                ]],
            ]),
            "scripts/op.js": Data("""
            if (input.action === 'set') {
              storage.set(input.key, { v: input.value });
              return { keys: storage.keys(), got: storage.get(input.key) };
            }
            if (input.action === 'get') {
              return { keys: storage.keys(), got: storage.get(input.key) };
            }
            const removed = storage.delete(input.key);
            return { removed: removed, keys: storage.keys(), got: storage.get(input.key) };
            """.utf8),
        ]
        for (path, data) in kvFiles {
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "/workspace/kv/\(path)")
        }
        let trial = makeRecipeToolCall(
            name: "plugin_test",
            input: #"{"workspace_directory":"kv","tool":"op","inputs":{"action":"set","key":"trial","value":"test"}}"#
        )
        guard case .completed(let trialMessages) = await executeRecipeCall(
            runtime: runtime, toolCall: trial, snapshot: nil, bridge: nil, runId: "kv-test"
        ) else { return XCTFail("KV trial failed") }
        let trialOutput = try XCTUnwrap(toolOutputText(in: trialMessages, toolCallId: trial.toolCallId))
        XCTAssertEqual(try parse(trialOutput)?["ok"] as? Bool, true, trialOutput)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dataFileURL(id: "kv_kit").path))
        _ = try store.applyPlugin(files: kvFiles, enable: true)
        var snapshot = try unwrapSnapshot(await registry.refresh())

        let setCall = makeRecipeToolCall(name: "plugin__kv_kit__op", input: #"{"action":"set","key":"token","value":"alpha"}"#)
        guard case .completed(let setMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: setCall, snapshot: snapshot, bridge: nil, runId: "kv-1", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("kv set failed") }
        let setOut = try XCTUnwrap(toolOutputText(in: setMsgs, toolCallId: setCall.toolCallId))
        let setRes = try XCTUnwrap(try parse(setOut)?["result"] as? [String: Any])
        XCTAssertEqual(setRes["keys"] as? [String], ["token"])
        XCTAssertEqual((setRes["got"] as? [String: Any])?["v"] as? String, "alpha")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.dataFileURL(id: "kv_kit").path))

        // Read across a separate invocation confirms disk persistence.
        let getCall = makeRecipeToolCall(name: "plugin__kv_kit__op", input: #"{"action":"get","key":"token"}"#)
        guard case .completed(let getMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: getCall, snapshot: snapshot, bridge: nil, runId: "kv-2", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("kv get failed") }
        let getOut = try XCTUnwrap(toolOutputText(in: getMsgs, toolCallId: getCall.toolCallId))
        let getRes = try XCTUnwrap(try parse(getOut)?["result"] as? [String: Any])
        XCTAssertEqual((getRes["got"] as? [String: Any])?["v"] as? String, "alpha")

        // Delete key via JS storage.delete.
        let delKeyCall = makeRecipeToolCall(name: "plugin__kv_kit__op", input: #"{"action":"delete","key":"token"}"#)
        guard case .completed(let delMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: delKeyCall, snapshot: snapshot, bridge: nil, runId: "kv-3", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("kv delete failed") }
        let delRes = try XCTUnwrap(try parse(try XCTUnwrap(toolOutputText(in: delMsgs, toolCallId: delKeyCall.toolCallId)))?["result"] as? [String: Any])
        XCTAssertEqual(delRes["removed"] as? Bool, true)
        XCTAssertEqual(delRes["keys"] as? [String], [])

        // Deleting plugin cleans up Documents/plugins/.data/kv_kit.json.
        _ = try store.deletePlugin(id: "kv_kit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dataFileURL(id: "kv_kit").path))

        // 2. http.fetch domain allowlist pass + undeclared domain deny.
        runtime.pluginExecution.pluginHTTPTransport = { request, _, _, _ in
            let body = Data(#"{"hello":"world","method":"\#(request.httpMethod ?? "")"}"#.utf8)
            return (200, ["content-type": "application/json"], body)
        }
        let httpFiles: [String: Data] = [
            "plugin.json": try jsonData([
                "id": "net_kit",
                "name": "Net Kit",
                "capabilities": ["networkDomains": ["api.example.com"]],
                "tools": [[
                    "name": "fetch",
                    "script": "scripts/fetch.js",
                    "inputs": ["url": "string"],
                    "output": "object",
                ]],
            ]),
            "scripts/fetch.js": Data("""
            const res = http.fetch(input.url, { method: 'GET', headers: { 'X-Test': '1' } });
            return { ok: res.ok, status: res.status, json: res.json, text: res.text, ct: res.headers['content-type'] };
            """.utf8),
        ]
        _ = try store.applyPlugin(files: httpFiles, enable: true)
        snapshot = try unwrapSnapshot(await registry.refresh())

        let allowedCall = makeRecipeToolCall(name: "plugin__net_kit__fetch", input: #"{"url":"https://api.example.com/v1/ping"}"#)
        guard case .completed(let okMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: allowedCall, snapshot: snapshot, bridge: nil, runId: "net-ok", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("allowed http.fetch failed") }
        let okOut = try XCTUnwrap(toolOutputText(in: okMsgs, toolCallId: allowedCall.toolCallId))
        let okRes = try XCTUnwrap(try parse(okOut)?["result"] as? [String: Any])
        XCTAssertEqual(okRes["ok"] as? Bool, true)
        XCTAssertEqual(okRes["status"] as? Int, 200)
        XCTAssertEqual((okRes["json"] as? [String: Any])?["hello"] as? String, "world")
        XCTAssertEqual(okRes["ct"] as? String, "application/json")

        let deniedCall = makeRecipeToolCall(name: "plugin__net_kit__fetch", input: #"{"url":"https://evil.example.org/steal"}"#)
        guard case .completed(let deniedMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: deniedCall, snapshot: snapshot, bridge: nil, runId: "net-deny", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("denied http.fetch did not complete") }
        let deniedOut = try XCTUnwrap(toolOutputText(in: deniedMsgs, toolCallId: deniedCall.toolCallId))
        XCTAssertEqual(try parse(deniedOut)?["ok"] as? Bool, false, deniedOut)
        XCTAssertTrue(deniedOut.contains("networkDomains"), deniedOut)

        runtime.pluginExecution.pluginHTTPTransport = { _, _, limit, _ in
            XCTAssertEqual(limit, 512 * 1024)
            return (200, [:], Data(repeating: 0, count: limit + 1))
        }
        guard case .completed(let oversized) = await executeRecipeCall(
            runtime: runtime, toolCall: allowedCall, snapshot: snapshot, bridge: nil, runId: "net-large", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("missing oversized response result") }
        let tooLarge = try XCTUnwrap(toolOutputText(in: oversized, toolCallId: allowedCall.toolCallId))
        XCTAssertEqual(try parse(tooLarge)?["ok"] as? Bool, false, tooLarge)
        XCTAssertTrue(tooLarge.contains("524288"), tooLarge)

        // 3. host.catalog() returns read-only metadata with builtin / mcp / plugin / recipe sources.
        let radarFiles: [String: Data] = [
            "plugin.json": try jsonData([
                "id": "cap_radar",
                "name": "能力雷达",
                "tools": [[
                    "name": "inspect",
                    "script": "scripts/inspect.js",
                    "output": "object",
                ]],
            ]),
            "scripts/inspect.js": Data("""
            const list = host.catalog();
            const bySource = {};
            for (const item of list) {
              bySource[item.source] = (bySource[item.source] || 0) + 1;
            }
            const sample = list.find(x => x.name === 'plugin_delete') || null;
            return { total: list.length, bySource: bySource, sample: sample, mcp: list.find(x => x.source === "mcp") };
            """.utf8),
        ]
        _ = try store.applyPlugin(files: radarFiles, enable: true)
        snapshot = try unwrapSnapshot(await registry.refresh())

        let syntheticMCP = try XCTUnwrap(ToolKt.mcpExpandedToolDeclarations(
            serverName: "demo",
            discovered: [McpDiscoveredToolSpec(
                name: "ping",
                description: "Demo MCP ping",
                inputSchemaJson: #"{"type":"object","properties":{"host":{"type":"string"}},"required":["host"]}"#
            )]
        ).first)
        let syntheticRecipe = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: "recipe__daily_brief",
            version: "1.0.0",
            description: "Daily brief",
            inputsJson: "{}",
            effectClass: IOSToolEffectClass.pure.rawValue
        )
        let bridge = IosToolExposureBridge(
            tools: fullIosDeclarations() + [syntheticMCP, syntheticRecipe] + snapshot.recipeDeclarations(),
            recipeSearchInfo: snapshot.searchInfoByName
        )
        let radarCall = makeRecipeToolCall(name: "plugin__cap_radar__inspect", input: "{}")
        guard case .completed(let radarMsgs) = await executeRecipeCall(
            runtime: runtime, toolCall: radarCall, snapshot: snapshot, bridge: bridge, runId: "radar-1", executionPolicy: autoApprovePolicy
        ) else { return XCTFail("host.catalog failed") }
        let radarOut = try XCTUnwrap(toolOutputText(in: radarMsgs, toolCallId: radarCall.toolCallId))
        let radarRes = try XCTUnwrap(try parse(radarOut)?["result"] as? [String: Any])
        let bySource = try XCTUnwrap(radarRes["bySource"] as? [String: Any])
        XCTAssertGreaterThan(bySource["builtin"] as? Int ?? 0, 0)
        XCTAssertEqual(bySource["mcp"] as? Int, 1)
        let mcp = try XCTUnwrap(radarRes["mcp"] as? [String: Any])
        XCTAssertEqual(mcp["needsApproval"] as? Bool, true)
        XCTAssertEqual(mcp["required"] as? [String], ["host"])
        XCTAssertGreaterThan(bySource["plugin"] as? Int ?? 0, 0)
        XCTAssertEqual(bySource["recipe"] as? Int, 1)
        let sample = try XCTUnwrap(radarRes["sample"] as? [String: Any])
        XCTAssertEqual(sample["source"] as? String, "builtin")
        XCTAssertEqual(sample["needsApproval"] as? Bool, true)
        XCTAssertEqual(sample["required"] as? [String], ["id"])
        XCTAssertNotNil(sample["parameters"] as? [String: Any])
    }

    func testNextPendingToolCallRecognizesPluginToolsForExecNesting() {
        let root = tempRoot()
        let runtime = makeRuntime(root: root, ledger: IOSRunEventLogLedger(log: IOSRunEventLog()))
        let call = makeRecipeToolCall(name: "plugins_list", input: "{}")
        let pending = runtime.nextPendingToolCall(
            in: [makeAssistantMessage(parts: [call])],
            availableToolNames: IOSPluginToolCatalog.toolNames
        )
        XCTAssertEqual(pending?.toolCall.toolName, "plugins_list")
        XCTAssertEqual(pending?.kind, .advanced)
    }

    func testAmberPluginArchiveRoundTripAndPathTraversalRejection() throws {
        let root = tempRoot()
        let store = IOSPluginFileStore(baseDirectory: root)
        let files = try scriptPluginFiles(includeAsset: true)
        let canonical = try store.validateCandidate(files: files)
        let archive = try IOSPluginArchiveCodec.encode(files: canonical.files)
        let decoded = try store.prepareArchive(data: archive)
        XCTAssertEqual(decoded.preparation.candidate.hash, canonical.hash)

        let envelope: [String: Any] = [
            "schema": IOSPluginArchiveCodec.schema,
            "files": [[
                "path": "../plugin.json",
                "dataBase64": Data("{}".utf8).base64EncodedString(),
            ]],
        ]
        let badData = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        XCTAssertThrowsError(try store.prepareArchive(data: badData))
        XCTAssertTrue(store.listInstalledPlugins().isEmpty)
    }

    func testPluginImportAutoApprovesInFullAutonomyMode() async throws {
        try await assertPluginImportAutoApprovesInFullAutonomyMode(background: false)
        try await assertPluginImportAutoApprovesInFullAutonomyMode(background: true)
    }

    private func assertPluginImportAutoApprovesInFullAutonomyMode(background: Bool) async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let store = IOSPluginFileStore(baseDirectory: root)
        let (_, dao) = makeDatabase(root: root)
        let ledger = IOSAgentRunLedger(dao: dao)
        let runId = "plugin-auto-approve-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: ledger, workspaceStore: workspace, recipeRegistry: registry)
        let example = IOSPluginDevelopmentSDK.javascriptExample()
        let directory = try XCTUnwrap(example["workspace_directory"] as? String)
        let files = try XCTUnwrap(example["files"] as? [String: Any])
        for (path, value) in files {
            let data = try (value as? String).map { Data($0.utf8) }
                ?? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            try await seedWorkspaceRecipe(workspace: workspace, json: data, workspacePath: "\(directory)/\(path)")
        }
        let service = IOSPluginToolService(workspaceStore: workspace, pluginStore: store, refreshRegistry: { await registry.refresh() })
        let prepared = try service.preparePluginImport(arguments: IOSWorkspaceStore.json([
            "workspace_directory": directory, "enable": true,
        ]))
        let importCall = makeRecipeToolCall(name: "plugin_import", input: IOSWorkspaceStore.json([
            "workspace_directory": directory,
            "expected_candidate_hash": prepared.preview.candidateHash,
            "enable": true,
        ]))
        let fullAutonomy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: true,
            webSearchEnabled: false
        )
        if background {
            let params = makeParams(tools: ToolKt.iosToolDeclarations(names: ["plugin_import"]))
            let executors = runtime.backgroundToolExecutors(
                providerSetting: makeProviderSetting(), params: params, runId: runId,
                executionPolicy: fullAutonomy
            )
            let executor = RecipeUncheckedToolExecutorBox(try XCTUnwrap(executors["plugin_import"]))
            let outcome = await executor.execute(name: "plugin_import", arguments: importCall.input, isUserInitiated: false)
            guard case .filled(let output) = outcome else {
                return XCTFail("完全托管模式下后台应直接安装插件：\(outcome)")
            }
            XCTAssertEqual(try parse(output)?["enabled"] as? Bool, true, output)
            XCTAssertTrue(store.isPluginEnabled(id: "text_metrics"))
            return
        }
        let imported = await executeRecipeCall(
            runtime: runtime,
            toolCall: importCall,
            snapshot: nil,
            bridge: nil,
            runId: runId,
            executionPolicy: fullAutonomy
        )
        guard case .completed(let messages) = imported else {
            return XCTFail("完全托管模式下 plugin_import 应直接放行：\(imported)")
        }
        let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: importCall.toolCallId))
        XCTAssertEqual(try parse(output)?["enabled"] as? Bool, true, output)
        XCTAssertTrue(store.isPluginEnabled(id: "text_metrics"))
    }

    func testCrossDeviceCallsHonorExecutionApprovalMode() async throws {
        let root = tempRoot()
        let (_, dao) = makeDatabase(root: root)
        let runId = "cross-device-approval-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao),
                                  workspaceStore: makeWorkspaceStore(root: root),
                                  recipeRegistry: IOSDynamicToolRegistry(baseDirectory: root))
        // The missing device ID proves execution reached argument validation without contacting a device.
        let call = makeRecipeToolCall(name: "device_call", input: #"{"tool":"android_virtual_screen_screenshot","arguments":{}}"#)
        let params = makeParams(tools: [IOSRelayToolCatalog.deviceCallDeclaration])
        for mode in IOSExecutionApprovalMode.allCases {
            let flags = mode.storageFlags
            let policy = IOSExecutionPolicySnapshot(capabilityPolicies: [:],
                globalAutoApproveEnabled: flags.globalAutoApprove, highRiskAutoApproveEnabled: flags.highRiskAutoApprove,
                execJavaScriptEnabled: false, webSearchEnabled: false)

            let foreground = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil,
                                                      bridge: nil, runId: runId, executionPolicy: policy)
            let executors = runtime.backgroundToolExecutors(providerSetting: makeProviderSetting(), params: params,
                                                             runId: runId, executionPolicy: policy)
            let executor = RecipeUncheckedToolExecutorBox(try XCTUnwrap(executors[call.toolName]))
            let background = await executor.execute(name: call.toolName, arguments: call.input, isUserInitiated: false)
            if mode == .fullAutonomy {
                guard case .completed(let messages) = foreground else {
                    return XCTFail("完全托管应跳过前台跨设备批准卡：\(foreground)")
                }
                let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
                XCTAssertTrue(output.contains("invalid_args"), output)
                guard case .filled(let backgroundOutput) = background else {
                    return XCTFail("完全托管应允许后台跨设备调用到达执行器：\(background)")
                }
                XCTAssertTrue(backgroundOutput.contains("invalid_args"), backgroundOutput)
            } else {
                guard case .waitingForApproval(.mcp) = foreground else {
                    return XCTFail("\(mode.title) 应要求前台确认：\(foreground)")
                }
                guard case .denied = background else {
                    return XCTFail("\(mode.title) 的后台运行应要求回到前台确认：\(background)")
                }
            }
        }
    }

    func testAppleWriteToolHonorsFullAutonomyAndDisabledPolicy() async throws {
        let root = tempRoot()
        let workspace = makeWorkspaceStore(root: root)
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let (_, dao) = makeDatabase(root: root)
        let ledger = IOSAgentRunLedger(dao: dao)
        let runId = "apple-auto-approve-\(UUID().uuidString)"
        try await seedDurableRun(runId, dao: dao)
        let runtime = makeRuntime(root: root, ledger: ledger, workspaceStore: workspace, recipeRegistry: registry)
        let call = makeRecipeToolCall(
            name: IOSAppleAgentToolCatalog.calendarEventCreate,
            input: #"{"title":"Wave3"}"#
        )

        // 谨慎确认模式：必须弹出审批卡。
        let cautious = await executeRecipeCall(
            runtime: runtime,
            toolCall: call,
            snapshot: nil,
            bridge: nil,
            runId: runId,
            executionPolicy: manualApprovalPolicy
        )
        guard case .waitingForApproval(.mcp) = cautious else {
            return XCTFail("谨慎确认模式下 Apple 写入应弹出审批卡：\(cautious)")
        }

        // 显式停用：即使完全托管也必须硬拒绝（不弹审批卡）。
        let disabledInFull = IOSExecutionPolicySnapshot(
            capabilityPolicies: ["ios.calendar.write_only": IOSAgentPermissionPolicy.disabled.rawValue],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: false
        )
        let denied = await executeRecipeCall(
            runtime: runtime,
            toolCall: call,
            snapshot: nil,
            bridge: nil,
            runId: runId,
            executionPolicy: disabledInFull
        )
        guard case .completed(let deniedMessages) = denied else {
            return XCTFail("显式停用时应直接返回拒绝而非弹卡：\(denied)")
        }
        let deniedOutput = try XCTUnwrap(toolOutputText(in: deniedMessages, toolCallId: call.toolCallId))
        XCTAssertEqual(try parse(deniedOutput)?["status"] as? String, "denied", deniedOutput)

        // 写入类 Apple 工具（日历/提醒/闹钟/通知/体能训练）：仅完全托管自动放行，显式停用硬拒绝。
        let fullAutonomyWithLegacyAsk = IOSExecutionPolicySnapshot(
            capabilityPolicies: [
                "ios.calendar.write_only": IOSAgentPermissionPolicy.askEveryTime.rawValue,
                "ios.health.read": IOSAgentPermissionPolicy.askEveryTime.rawValue
            ],
            globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: false
        )
        let dailyAutoPolicy = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: false,
            execJavaScriptEnabled: false,
            webSearchEnabled: false
        )
        await runtime.withExecutionPolicy(dailyAutoPolicy) {
            XCTAssertFalse(runtime.shouldAutoApproveAppleTool(IOSAppleAgentToolCatalog.calendarEventCreate))
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSHealthAgentToolCatalog.toolName))
        }
        await runtime.withExecutionPolicy(fullAutonomyWithLegacyAsk) {
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSAppleAgentToolCatalog.calendarEventCreate))
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSAppleAgentToolCatalog.reminderCreate))
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSAppleAgentToolCatalog.alarmSchedule))
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSAppleAgentToolCatalog.notificationSchedule))
            XCTAssertTrue(runtime.shouldAutoApproveAppleTool(IOSHealthAgentToolCatalog.toolName))
        }

        // 端到端穿过 ChatDynamicToolLifecycle：health_summary_read 传入未知参数在拉起系统弹窗前即返回结构化错误，
        // 可无弹窗实证完全托管（含单项残留 askEveryTime）已直接穿过审批层到达执行器。
        let healthCall = makeRecipeToolCall(
            name: IOSHealthAgentToolCatalog.toolName,
            input: #"{"raw_samples":true}"#
        )
        let bypassed = await executeRecipeCall(
            runtime: runtime,
            toolCall: healthCall,
            snapshot: nil,
            bridge: nil,
            runId: runId,
            executionPolicy: fullAutonomyWithLegacyAsk
        )
        guard case .completed(let bypassedMessages) = bypassed else {
            return XCTFail("完全托管模式下 Apple 工具应跳过审批卡：\(bypassed)")
        }
        let bypassedOutput = try XCTUnwrap(toolOutputText(in: bypassedMessages, toolCallId: healthCall.toolCallId))
        XCTAssertTrue(bypassedOutput.contains("参数无效"), bypassedOutput)
    }

}

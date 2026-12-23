import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSComposableBlockTests: IOSRecipeIntegrationTestCase {
    private let enabled = IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: true,
        highRiskAutoApproveEnabled: true, execJavaScriptEnabled: true, webSearchEnabled: false)

    private func recipe(_ name: String, _ steps: [[String: Any]], _ outputs: [String: Any],
                        inputs: [String: Any] = [:], remote: Bool = false) throws -> Data {
        try jsonData(["schema": "amber.recipe.v2", "name": name, "version": "1", "description": name,
                      "inputs": inputs, "steps": steps, "outputs": outputs, "allow_remote": remote])
    }

    private func step(_ id: String, _ tool: String, _ args: [String: Any] = [:],
                      when: Any? = nil, continuing: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["id": id, "tool": tool, "arguments": args]
        row["when"] = when
        if continuing { row["onError"] = "continue" }
        return row
    }

    private func script(_ name: String, _ source: String, _ inputs: [String: String] = [:]) throws -> IOSScriptPackage {
        try IOSScriptPackage(data: jsonData(["schema": "amber.script.v1", "name": name,
                                            "runtime": "js", "inputs": inputs, "source": source]))
    }

    private func invoke(_ name: String, root: URL, input: String = "{}", allow: Bool = true) async throws -> [String: Any] {
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let snapshot = try unwrapSnapshot(await registry.refresh())
        let ledger = IOSRunEventLogLedger(log: IOSRunEventLog())
        let runtime = makeRuntime(root: root, ledger: ledger, recipeRegistry: registry)
        let bridge = IosToolExposureBridge(tools: fullIosDeclarations() + IOSPluginToolCatalog.declarations
            .filter { item in !fullIosDeclarations().contains { $0.name == item.name } }
            + ToolKt.iosToolDeclarations(names: ["runtime_status"]) + snapshot.recipeDeclarations())
        let adapter = ChatRunKernelAdapter(runtime: runtime, ledger: ledger, callbacks: .init())
        let request = ChatRunKernelAdapter.RunRequest(provider: RecipeUnusedProvider(), providerSetting: makeProviderSetting(),
            params: makeParams(tools: bridge.fullToolDeclarations()), runId: UUID().uuidString, startedAt: 1,
            inputDigest: "digest", conversationId: KotlinUuid.companion.random(), initialMessages: [],
            toolExposureBridge: bridge, recipeCatalogSnapshot: snapshot, executionPolicy: allow ? enabled : manualApprovalPolicy,
            maxToolResumeCount: 1, drainSteer: nil, mailboxDrain: nil, citationTracker: nil,
            prepareUploadMessages: nil, nestedToolRunner: nil, approvalDecider: { _ in .deny })
        let runner = adapter.nestedExecToolRunnerForTesting(request: request)
        let text = await runner(name, input)
        return try XCTUnwrap(parse(text), text)
    }

    func testMorningInspectionAndPluginInspectionThroughKernel() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let plugins = IOSPluginFileStore(baseDirectory: root)
        let files = try scriptPluginFiles()
        _ = try plugins.applyPlugin(files: files, enable: true, expectedCandidateHash: plugins.preparePlugin(files: files).candidate.hash)
        try apply(store: store, json: listingRecipeJSON(version: "1"))
        try apply(store: store, json: recipe("morning", [
            step("tools", "tools_list"), step("plugins", "plugins_list"), step("recipes", "recipes_list"),
            step("host", "runtime_status"), step("legacy", "recipe__catalog_probe")
        ], ["host": "${step.host.output}", "id": "${step.plugins.output.plugins[0].tool_ids[0]}",
            "legacy": "${step.legacy.output.outputs.tool_count}", "count": "${step.tools.output.total}"]))
        let morning = try await invoke("recipe__morning", root: root)
        let summary = try XCTUnwrap(morning["outputs"] as? [String: Any], "\(morning)")
        XCTAssertEqual(summary["legacy"] as? Int, summary["count"] as? Int)
        XCTAssertNotNil(summary["host"])
        XCTAssertEqual(summary["id"] as? String, "plugin__script_kit__greet")

        let inspector = try script("inspect_plugins", """
            console.log("inspecting")
            return amber.call("plugin_validate", {id: inputs.plugins[0].id}).valid
            """, ["plugins": "array"])
        try store.replaceScript("inspect_plugins", with: inspector, expectedHash: nil)
        try apply(store: store, json: recipe("inspect", [
            step("list", "plugins_list"),
            step("check", "script__inspect_plugins", ["plugins": "${step.list.output.plugins}"]),
            step("broken", "plugin_validate", ["id": "missing"], continuing: true),
            step("greet", "plugin__script_kit__greet", ["name": "check"], when: "${step.check.output.result}")
        ], ["greeting": "${step.greet.output.result.greeting}"]))
        let inspected = try await invoke("recipe__inspect", root: root)
        XCTAssertEqual(inspected["status"] as? String, "partial", "\(inspected)")
        XCTAssertEqual((inspected["outputs"] as? [String: String])?["greeting"], "hi check")
        XCTAssertNotNil((inspected["errors"] as? [String: String])?["broken"])
    }

    func testDeviceRollCallRootArraysConditionsAndDefaults() async throws {
        let selector = try script("select_mac", "return inputs.devices.find(d => d.platform === 'macos' && d.online)?.deviceId",
                                  ["devices": "array"]).manifest
        let manifest = try IOSRecipeManifest.decode(recipe("roll_call", [
            step("list", "device_list"),
            step("select", "script__select_mac", ["devices": "${step.list.output}"]),
            step("call", "device_call", ["tool": "device_status", "deviceId": "${step.select.output.result}"],
                 when: ["nonEmpty": "${step.select.output.result}"]),
            step("verbose", "tools_list", when: "${input.verbose}"),
            step("missing", "tools_list", when: ["eq": ["${input.options.missing}", true]]),
            step("again", "device_list", when: ["eq": ["${input.targets[0]}", "mac"]])
        ], ["first": "${step.list.output[0].deviceId}", "line": "${input.options.prefix} ${step.call.output.battery}%",
            "skipped": "${step.verbose.output}", "again": "${step.again.output}"],
            inputs: ["verbose": ["type": "boolean", "default": false], "options": "object", "targets": "array"]))
        let runner = IOSRecipeRunner(manifest: manifest, artifactId: "recipe__roll_call",
            catalog: { _ in .init(exists: true, minVersion: nil, effectClass: .pure) },
            executePrimitive: { tool, args in
                switch tool {
                case "device_list": return #"[{"deviceId":"phone"},{"platform":"macos","deviceId":"mac-1","online":true}]"#
                case "script__select_mac": return await selector.execute(input: args, tools: nil, jsEnabled: true, engine: IOSJsSandboxEngine())
                case "device_call":
                    XCTAssertEqual(ChatToolCallParsing.jsonObject(args)?["deviceId"] as? String, "mac-1")
                    return #"{"battery":72}"#
                default: XCTFail(tool); return "{}"
                }
            }, ledger: nil, runId: "roll-call")
        var args: [String: IOSRecipeJSONValue] = ["options": .object(["prefix": .string("电量")]), "targets": .array([.string("mac")])]
        let outcome = await runner.run(inputs: args)
        guard case .partial(let outputs, let completed, let skipped, let errors) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(skipped, ["verbose", "missing"])
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(completed, ["list", "select", "call", "again"])
        XCTAssertEqual(outputs["first"], .string("phone"))
        XCTAssertEqual(outputs["line"], .string("电量 72%"))
        XCTAssertEqual(outputs["skipped"], .null)
        args["verbose"] = .string("true")
        XCTAssertThrowsError(try runner.resolvePlan(inputs: args))
    }

    func testContinueStopsAtPendingOrNestedDeviceDenial() async throws {
        let manifest = try IOSRecipeManifest.decode(recipe("remote", [
            step("remote", "device_call", continuing: true), step("next", "tools_list")
        ], [:]))
        for response in [
            #"{"callId":"a","status":"pending","result":null,"error":null}"#,
            #"{"status":"completed","result":{"status":"failed","error":{"code":"device_denied","message":"拒绝执行"}}}"#
        ] {
            let runner = IOSRecipeRunner(manifest: manifest, artifactId: "recipe__remote",
                catalog: { _ in .init(exists: true, minVersion: nil, effectClass: .sideEffect) },
                executePrimitive: { tool, _ in
                    XCTAssertEqual(tool, "device_call", "不得继续执行后续步骤")
                    return response
                }, ledger: nil, runId: UUID().uuidString)
            let outcome = await runner.run(inputs: [:])
            guard case .failed(let step, _, let completed) = outcome else { return XCTFail("\(outcome)") }
            XCTAssertEqual(step, "remote")
            XCTAssertTrue(completed.isEmpty)
        }
    }

    func testFourLayersThroughRealPluginAndCycleStop() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let plugin = IOSPluginFileStore(baseDirectory: root)
        var files = try scriptPluginFiles()
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(files["plugin.json"])) as? [String: Any])
        var tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        tools[0]["host_tools"] = ["recipe__inner", "tools_list"]
        body["tools"] = tools
        files["plugin.json"] = try jsonData(body)
        files["scripts/greet.js"] = Data(#"return amber.call("recipe__inner", {})"#.utf8)
        _ = try plugin.applyPlugin(files: files, enable: true, expectedCandidateHash: plugin.preparePlugin(files: files).candidate.hash)
        try apply(store: store, json: listingRecipeJSON(version: "1", name: "inner"))
        try store.replaceScript("relay", with: script("relay", #"return amber.call("plugin__script_kit__greet",{name:"world"})"#), expectedHash: nil)
        try apply(store: store, json: recipe("outer", [step("relay", "script__relay")],
            ["count": "${step.relay.output.result.result.outputs.tool_count}"]))
        let four = try await invoke("recipe__outer", root: root)
        XCTAssertGreaterThan((four["outputs"] as? [String: Int])?["count"] ?? 0, 0, "\(four)")
        try apply(store: store, json: recipe("fifth", [step("outer", "recipe__outer", continuing: true)], [:]))
        let fifth = try await invoke("recipe__fifth", root: root)
        XCTAssertTrue(String(describing: fifth).contains("depth_exceeded"), "\(fifth)")
        try apply(store: store, json: recipe("cycle", [step("loop", "recipe__cycle", continuing: true)], [:]))
        let cycle = try await invoke("recipe__cycle", root: root)
        XCTAssertTrue(String(describing: cycle).contains("cycle_detected"), "\(cycle)")
        let a = try IOSBlockCall().entering("recipe__outer")
        XCTAssertNoThrow(try a.entering("recipe__outer", host: "peer"))
        XCTAssertThrowsError(try a.entering("script__relay").entering("recipe__outer"))
    }

    func testInlineJSUsesKernelAndDeniedWriteStopsEvenWithContinue() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        try apply(store: store, json: recipe("inline", [
            step("eval", "exec", ["code": """
                let blocked = false;
                try { amber.call('exec', {code:'1'}) } catch (e) { blocked = String(e).includes('tool not available') }
                blocked && !ALL_TOOLS.some(t => t.name === 'exec') && typeof tools.exec === 'undefined'
                    && parallel([{tool:'exec', args:{code:'1'}}])[0].error.includes('tool not available')
                    && amber.call('recipes_list', {}).ok
                """])
        ], ["legacy": "${step.eval.output.result}"]))
        let result = try await invoke("recipe__inline", root: root)
        XCTAssertEqual((result["outputs"] as? [String: String])?["legacy"], "true", "\(result)")
        let candidate = ["schema": "amber.script.v1", "name": "saved", "runtime": "js", "source": "return 1"]
        try apply(store: store, json: recipe("writer", [
            step("write", "script_write", ["script": candidate], continuing: true),
            step("read", "scripts_list")
        ], ["all": "${step.read.output}"]))
        let denied = try await invoke("recipe__writer", root: root, allow: false)
        XCTAssertEqual(denied["ok"] as? Bool, false)
        XCTAssertTrue(store.installedScripts().isEmpty)
        let managed = try await invoke("recipe__writer", root: root)
        XCTAssertEqual(managed["ok"] as? Bool, true, "\(managed)")
        XCTAssertEqual(store.installedScripts().count, 1)
    }

    func testV2LimitsAndGuardsRejectInvalidManifestsBeforeExecution() throws {
        func valid(_ steps: [[String: Any]], outputs: [String: Any] = [:]) throws -> Bool {
            IOSRecipeValidator.validate(data: try recipe("guarded", steps, outputs),
                                        catalog: IOSDynamicToolRegistry.primitiveCatalogEntry).isValid
        }
        let steps = (0..<24).map { step("s\($0)", "tools_list") }
        XCTAssertTrue(try valid(steps))
        XCTAssertFalse(try valid(steps + [step("extra", "tools_list")]))
        XCTAssertFalse(try valid([step("write", "script_write", when: NSNull())]))
        XCTAssertFalse(try valid([step("write", "script_write", when: ["eq": [1]])]))
        XCTAssertFalse(try valid([step("first", "tools_list", ["a": ["${step.second.output}"]]),
                                  step("second", "tools_list")]))
        XCTAssertFalse(try valid(steps, outputs: ["bad": "id=${step.s0.output[-1]}"]))
        let wrongDefault: [String: Any] = ["type": "array", "default": "not-an-array"]
        XCTAssertThrowsError(try IOSRecipeManifest.decode(recipe("wrong", steps, [:], inputs: ["items": wrongDefault])))
    }

    func testImmediateProviderCompletionAlwaysReachesRecipeCaller() async throws {
        let provider = ParamsRecordingProvider([])
        let setting = makeProviderSetting()
        let params = makeParams(tools: [])
        for _ in 0..<64 {
            let chunk = try await IOSAgentProviderStep.generateTextCancellably(
                provider: provider, providerSetting: setting, messages: [], params: params)
            XCTAssertEqual(chunk.choices.first?.finishReason, "stop")
        }
        XCTAssertEqual(provider.recordedParams.count, 64)
    }

    func testScriptCRUDAndPinnedHash() async throws {
        let root = tempRoot()
        let registry = IOSDynamicToolRegistry(baseDirectory: root)
        let service = IOSRecipeToolService(workspaceStore: makeWorkspaceStore(root: root), recipeStore: makeStore(root: root),
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry, refreshRegistry: { await registry.refresh() })
        func run(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
            let text = await service.execute(toolName: name, arguments: IOSWorkspaceStore.json(args))
            return try XCTUnwrap(parse(text))
        }
        var manifest = ["schema": "amber.script.v1", "name": "sample", "runtime": "js", "source": "return 1"]
        let created = try await run("script_write", ["script": manifest])
        let hash = try XCTUnwrap(created["hash"] as? String)
        let pinned = try XCTUnwrap(registry.currentSnapshot)
        let read = try await run("script_read", ["name": "sample"])
        XCTAssertEqual(read["hash"] as? String, hash)
        manifest["source"] = "return 2"
        let conflict = try await run("script_write", ["script": manifest])
        XCTAssertEqual(conflict["ok"] as? Bool, false)
        let changed = try await run("script_write", ["script": manifest, "expected_hash": hash])
        let second = try XCTUnwrap(changed["hash"] as? String)
        XCTAssertNotEqual(hash, second)
        XCTAssertEqual(pinned.recipeTools.first?.manifestHash, hash)
        XCTAssertEqual(registry.currentSnapshot?.recipeTools.first?.manifestHash, second)
        let listed = try await run("scripts_list", [:])
        XCTAssertEqual((listed["scripts"] as? [[String: Any]])?.count, 1)
        let stale = try await run("script_delete", ["name": "sample", "expected_hash": hash])
        XCTAssertEqual(stale["ok"] as? Bool, false)
        _ = try await run("script_delete", ["name": "sample", "expected_hash": second])
        XCTAssertEqual(registry.currentSnapshot?.recipeTools.count, 0)
    }
}

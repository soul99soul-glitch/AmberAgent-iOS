import Foundation
import XCTest
@testable import AmberMac

@MainActor final class DesktopRecipeTests: XCTestCase {
    private let fixture = #"{"schema":"amber.recipe.v1","name":"digest_save","version":"1.0.0","description":"列目录并写入工作区","inputs":{"output_path":"string"},"steps":[{"id":"list","tool":"tools_list","arguments":{}},{"id":"save","tool":"workspace_file_write","arguments":{"path":"${input.output_path}","content":"${step.list.output.status}"}}],"outputs":{"file_path":"${step.save.output.path}"}}"#
    private let tools: Set<String> = ["tools_list", "workspace_file_write"]

    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("amber-recipe-" + UUID().uuidString) }
    private func installed(_ root: URL, json: String? = nil, names: Set<String>? = nil) throws -> DesktopRecipeStore {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("recipe.json")
        try Data((json ?? fixture).utf8).write(to: source)
        let store = DesktopRecipeStore(directory: root.appendingPathComponent("Installed"), registeredTools: names ?? tools)
        try store.importRecipe(from: source)
        return store
    }

    func testControlExportsMaskSecretsAndReturnSafeRecipeAndScheduleDetails() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test.export.\(UUID())"))
        let tasks = DesktopAgentTasks(defaults: defaults)
        let secret = "这是报告 https://example.org/?token=privateValue918"
        let message = DesktopMessage(role: .assistant, text: secret)
        let chat = DesktopConversation(title: "当前", messages: [message])
        let store = try installed(root, json: fixture.replacingOccurrences(of: "列目录并写入工作区", with: secret))
        let workspace = DesktopWorkspace(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            storage: DesktopMemoryConversationStorage([chat]), provider: DesktopKMPProvider(), initialConversations: [chat],
            files: DesktopWorkspaceFiles(directory: root), agentTasks: tasks, recipes: DesktopRecipeRuns(store: store, tasks: tasks))
        let recipe = try await workspace.manageExtendedData(domain: "recipe", action: "read", arguments: ["id": "digest_save"])
        XCTAssertEqual(recipe["version"] as? String, "1.0.0")
        XCTAssertNil(recipe["json"])
        workspace.artifactShelf.pin(messageID: message.id, kind: .message, text: secret, in: chat.id)
        let pin = try XCTUnwrap(workspace.artifactShelf.pins(for: chat.id).first)
        for (domain, id) in [("conversation", chat.id), ("artifact", pin.id)] {
            let receipt = try await workspace.manageExtendedData(domain: domain, action: "export",
                arguments: ["id": id.uuidString, "_owner": chat.id.uuidString])
            let path = try XCTUnwrap(receipt["path"] as? String)
            let data = try await workspace.files.read(conversationID: chat.id, path: path)
            let exported = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(exported.contains("这是报告"))
            XCTAssertFalse(exported.contains("privateValue918"))
        }
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil), defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed) },
            timerEnabled: false)
        await scheduler.waitUntilLoaded()
        workspace.scheduler = scheduler
        let task = DesktopScheduledTask(name: "早报", prompt: secret, schedule: .daily(hour: 9, minute: 0), createdAt: Date())
        _ = await scheduler.save(task: task)
        let schedule = try await workspace.manageExtendedData(domain: "schedule", action: "read", arguments: ["id": task.id.uuidString])
        XCTAssertEqual(schedule["name"] as? String, "早报")
        XCTAssertFalse(try XCTUnwrap(schedule["prompt"] as? String).contains("privateValue918"))
    }

    func testRecipeUpdateRollbackAndValidation() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        try store.saveRecipe(name: "digest_save", json: fixture.replacingOccurrences(of: "1.0.0", with: "1.1.0"))
        XCTAssertEqual(store.recipes.first?.manifest.version, "1.1.0")
        XCTAssertThrowsError(try store.saveRecipe(name: "digest_save", json: "{}"))
        try store.reload()
        try store.rollbackRecipe(name: "digest_save")
        try store.reload()
        XCTAssertEqual(store.recipes.first?.manifest.version, "1.0.0")
        XCTAssertFalse(try XCTUnwrap(store.recipes.first).enabled)
    }

    func testIOSWireRecipeBindsInputsAndPreviousOutputAndWritesActualFile() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        let calls = RecipeCalls()
        let disabled = await store.run(name: "digest_save", inputs: ["output_path": .string("result.txt")]) { _, _ in calls.names.append("unexpected"); return "{}" }
        XCTAssertFalse(disabled.succeeded)
        XCTAssertTrue(calls.names.isEmpty)
        try store.setEnabled("digest_save", enabled: true)
        let result = await store.run(name: "digest_save", inputs: ["output_path": .string("result.txt")]) { name, json in
            calls.names.append(name)
            if name == "tools_list" { return #"{"status":"真实目录摘要"}"# }
            let args = try JSONDecoder().decode([String: DesktopRecipeJSONValue].self, from: Data(json.utf8))
            guard case .string(let path) = args["path"], case .string(let content) = args["content"] else { throw DesktopRuntimeError.message("Binding type lost") }
            try Data(content.utf8).write(to: root.appendingPathComponent(path))
            return #"{"ok":true,"path":"result.txt"}"#
        }
        XCTAssertTrue(result.succeeded, result.error ?? "")
        XCTAssertEqual(result.completedSteps, ["list", "save"])
        XCTAssertEqual(calls.names, ["tools_list", "workspace_file_write"])
        XCTAssertEqual(result.outputs["file_path"], .string("result.txt"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("result.txt"), encoding: .utf8), "真实目录摘要")
        let edited = fixture.replacingOccurrences(of: "1.0.0", with: "1.1.0")
        try store.saveRecipe(name: "digest_save", json: edited)
        let restarted = DesktopRecipeStore(directory: store.directory, registeredTools: tools)
        XCTAssertNil(restarted.loadError)
        XCTAssertTrue(restarted.recipes.first?.enabled == true)
        XCTAssertEqual(restarted.recipes.first?.manifest.version, "1.1.0")
        try restarted.setEnabled("digest_save", enabled: false)
        XCTAssertFalse(DesktopRecipeStore(directory: store.directory, registeredTools: tools).recipes.first?.enabled ?? true)
        try restarted.deleteRecipe(name: "digest_save")
        XCTAssertTrue(DesktopRecipeStore(directory: store.directory, registeredTools: tools).recipes.isEmpty)
    }

    func testValidationRejectsForwardMissingMalformedRecursiveAndUnregisteredCalls() throws {
        let invalid = [
            fixture.replacingOccurrences(of: "amber.recipe.v1", with: "amber.recipe.v3"),
            fixture.replacingOccurrences(of: #""id":"list""#, with: #""id":"list","when":"${input.output_path}""#),
            fixture.replacingOccurrences(of: "tools_list", with: "recipe__digest_save"),
            fixture.replacingOccurrences(of: "tools_list", with: "not_registered"),
            fixture.replacingOccurrences(of: "${input.output_path}", with: "${input.missing}"),
            fixture.replacingOccurrences(of: "${input.output_path}", with: "${step.save.output.path}"),
            fixture.replacingOccurrences(of: "${input.output_path}", with: "${input.output_path"),
            fixture.replacingOccurrences(of: "${step.save.output.path}", with: "${input.output_path}"),
            fixture.replacingOccurrences(of: #""name":"digest_save""#, with: #""name":"digest_save\n""#),
        ]
        for json in invalid {
            let manifest = try JSONDecoder().decode(DesktopRecipeManifest.self, from: Data(json.utf8))
            XCTAssertThrowsError(try manifest.validated(registeredTools: tools), json)
        }
        let manifest = DesktopRecipeManifest(name: "too_many", version: "1", description: "九个步骤", inputs: [:],
            steps: (1...9).map { DesktopRecipeStep(id: "s\($0)", tool: "tools_list", arguments: [:]) }, outputs: [:])
        XCTAssertThrowsError(try manifest.validated(registeredTools: tools))
    }

    func testFirstPrimitiveFailureNeverDispatchesLaterSteps() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        try store.setEnabled("digest_save", enabled: true)
        let calls = RecipeCalls()
        let failed = await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in
            calls.names.append(name); throw DesktopRuntimeError.message("真实失败")
        }
        XCTAssertFalse(failed.succeeded)
        XCTAssertEqual(failed.failedStep, "list")
        XCTAssertEqual(failed.completedSteps, [])
        XCTAssertEqual(calls.names, ["tools_list"])
        calls.names = []
        let failedJSON = await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in
            calls.names.append(name); return #"{"ok":false,"error":"denied"}"#
        }
        XCTAssertFalse(failedJSON.succeeded)
        XCTAssertEqual(calls.names, ["tools_list"])
    }

    func testMissingRuntimeBindingAndBadInputsDoNotReachNextPrimitive() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        try store.setEnabled("digest_save", enabled: true)
        let calls = RecipeCalls()
        let result = await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in calls.names.append(name); return #"{"wrong_field":"value"}"# }
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.completedSteps, ["list"])
        XCTAssertEqual(result.failedStep, "save")
        XCTAssertTrue(result.error?.contains("status") == true)
        XCTAssertEqual(calls.names, ["tools_list"])
        calls.names = []
        let badInputs = await store.run(name: "digest_save", inputs: ["output_path": .number(3)]) { name, _ in calls.names.append(name); return "{}" }
        XCTAssertFalse(badInputs.succeeded)
        XCTAssertTrue(calls.names.isEmpty)
        store.registeredTools = []
        let unavailable = await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in calls.names.append(name); return "{}" }
        XCTAssertFalse(unavailable.succeeded)
        XCTAssertTrue(calls.names.isEmpty)
    }

    func testCancellationStopsTheActivePrimitiveAndNeverRunsTheNext() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        try store.setEnabled("digest_save", enabled: true)
        let calls = RecipeCalls(), started = AsyncStream<Void>.makeStream()
        let task = Task { await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in
            calls.names.append(name); started.continuation.yield(())
            try await Task.sleep(for: .seconds(10)); return "{}"
        } }
        for await _ in started.stream { break }
        task.cancel()
        let result = await task.value
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.error?.contains("取消") == true)
        XCTAssertEqual(calls.names, ["tools_list"])
    }

    func testStepTimeoutStopsWithoutDispatchingLaterSteps() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let timed = fixture.replacingOccurrences(of: #""id":"list""#, with: #""id":"list","timeoutSeconds":1"#)
        let store = try installed(root, json: timed)
        try store.setEnabled("digest_save", enabled: true)
        let calls = RecipeCalls(), start = ContinuousClock.now
        let result = await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in
            calls.names.append(name); try await Task.sleep(for: .seconds(10)); return "{}"
        }
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.error?.contains("超时") == true)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        XCTAssertEqual(calls.names, ["tools_list"])
    }

    func testConfirmedPrimitiveOutputIsKeptWhenCancellationArrivesBeforeTheNextStep() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installed(root)
        try store.setEnabled("digest_save", enabled: true)
        let calls = RecipeCalls()
        let task = Task { await store.run(name: "digest_save", inputs: ["output_path": .string("out")]) { name, _ in
            calls.names.append(name)
            calls.task?.cancel()
            return #"{"status":"confirmed"}"#
        } }
        calls.task = task
        let result = await task.value
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.completedSteps, ["list"])
        XCTAssertEqual(calls.names, ["tools_list"])
    }

    func testWatchtowerV1RunsWithTheOriginalSnapshotArguments() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        DesktopBuiltInRecipes.install(into: root, hasFeishu: false)
        let store = DesktopRecipeStore(directory: root, registeredTools: ["scrape_web", "plugin__watchtower__snapshot"])
        let result = await store.run(name: "watch_page", inputs: ["url": .string("https://example.org")]) { name, json in
            if name == "scrape_web" { return #"{"title":"目录","content":"新增条目"}"# }
            XCTAssertEqual(name, "plugin__watchtower__snapshot")
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
                           ["title": "目录", "url": "https://example.org", "content": "新增条目"])
            return #"{"changed":true,"added":["新增条目"],"quiet":false}"#
        }
        XCTAssertEqual(result.completedSteps, ["fetch", "compare"])
        XCTAssertEqual(result.outputs, ["added": .array([.string("新增条目")]), "quiet": .bool(false), "changed": .bool(true)])
    }

    private func installV2(_ root: URL, steps: String, inputs: String = "{}", outputs: String = "{}",
                           names: Set<String>) throws -> DesktopRecipeStore {
        let json = """
        {"schema":"amber.recipe.v2","name":"test_v2","description":"验收","version":"1",
         "inputs":\(inputs),"steps":[\(steps)],"outputs":\(outputs)}
        """
        let store = try installed(root, json: json, names: names)
        try store.setEnabled("test_v2", enabled: true)
        return store
    }

    func testObjectInputWithoutDefaultIsRequired() throws {
        let input = try JSONDecoder().decode(DesktopRecipeInputType.self, from: Data(#"{"type":"string"}"#.utf8))
        XCTAssertEqual(input, .string)
        XCTAssertNil(input.defaultValue)
    }

    func testV2MorningInspectionPreservesObjectsDefaultsAndTypedTemplateValues() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installV2(root, steps: """
            {"id":"tools","tool":"tools_list","arguments":{}},
            {"id":"plugins","tool":"plugins_list","arguments":{}},
            {"id":"recipes","tool":"recipes_list","arguments":{},"when":"${input.verbose}"},
            {"id":"clock","tool":"get_time_info","arguments":{},"when":{"eq":["${input.options.host}","mac"]}}
            """, inputs: #"{"verbose":{"type":"boolean","default":true},"options":{"type":"object","default":{"host":"mac"}}}"#,
            outputs: """
            {"title":"${step.clock.output.date} · ${step.tools.output.total} tools",
            "summary":{"first":"${step.recipes.output.recipes[0].name}","plugins":"${step.plugins.output}","count":"${step.tools.output.total}"}}
            """, names: ["tools_list", "plugins_list", "recipes_list", "get_time_info"])
        try store.reload()
        let result = await store.run(name: "test_v2", inputs: [:]) { name, _ in
            switch name {
            case "tools_list": return #"{"total":4}"#
            case "plugins_list": return #"{"plugins":[]}"#
            case "recipes_list": return #"{"recipes":[{"name":"watch_page"}]}"#
            case "get_time_info": return #"{"date":"2026-12-23"}"#
            default: XCTFail(name); return "{}"
            }
        }
        XCTAssertEqual(result.completedSteps, ["tools", "plugins", "recipes", "clock"])
        XCTAssertEqual(result.outputs["title"], .string("2026-12-23 · 4 tools"))
        XCTAssertEqual(result.outputs["summary"], .object(["first": .string("watch_page"),
            "plugins": .object(["plugins": .array([])]), "count": .number(4)]))
        let bad = await store.run(name: "test_v2", inputs: ["verbose": .number(1)]) { _, _ in XCTFail(); return "{}" }
        XCTAssertFalse(bad.succeeded, "An explicit wrong type never falls back to a default")
    }

    func testV2PluginInspectionContinuesOrdinaryErrorsAndSkipsMissingConditions() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installV2(root, steps: """
            {"id":"list","tool":"plugins_list","arguments":{}},
            {"id":"select","tool":"script__inspect_plugins","arguments":{"plugins":"${step.list.output.plugins}"}},
            {"id":"check","tool":"plugin_validate","arguments":{"id":"${step.select.output.result.id}"},"onError":"continue"},
            {"id":"skip","tool":"plugin__sample__status","arguments":{},"when":{"nonEmpty":"${step.check.output.tools[0]}"}},
            {"id":"status","tool":"plugin__sample__status","arguments":{},"when":{"eq":["${step.list.output.plugins[0].enabled}",true]}}
            """, outputs: #"{"skipped":"${step.skip.output}","checked":"${step.check.output}","status":"${step.status.output}"}"#,
            names: ["plugins_list", "script__inspect_plugins", "plugin_validate", "plugin__sample__status"])
        let result = await store.run(name: "test_v2", inputs: [:]) { tool, json in
            switch tool {
            case "plugins_list": return #"{"plugins":[{"enabled":true,"id":"sample","tool_ids":["plugin__sample__status"]}]}"#
            case "script__inspect_plugins":
                XCTAssertTrue(json.contains(#""tool_ids":["plugin__sample__status"]"#))
                return #"{"ok":true,"result":{"id":"sample"},"logs":[]}"#
            case "plugin_validate":
                XCTAssertEqual(json, #"{"id":"sample"}"#)
                return #"{"ok":false,"error":"invalid package"}"#
            case "plugin__sample__status": return "healthy"
            default: XCTFail(tool); return "{}"
            }
        }
        XCTAssertEqual(result.status, "partial")
        XCTAssertEqual(result.completedSteps, ["list", "select", "status"])
        XCTAssertEqual(result.skipped, ["skip"])
        XCTAssertTrue(result.errors["check"]?.contains("invalid package") == true)
        XCTAssertEqual(result.outputs, ["skipped": .null, "checked": .null, "status": .string("healthy")])
        guard case .object(let payload) = result.jsonValue else { return XCTFail() }
        XCTAssertEqual(payload["status"], .string("partial"))
        XCTAssertEqual(payload["skipped"], .array([.string("skip")]))
    }

    func testV2DeviceRollCallHandlesRootArrayStructuredArgumentsAndMissingTargets() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installV2(root, steps: """
            {"id":"list","tool":"device_list","arguments":{}},
            {"id":"mac","tool":"script__select_mac","arguments":{"devices":"${step.list.output}","hints":["${input.targets[0]}"]}},
            {"id":"call","tool":"device_call","arguments":{"deviceId":"${step.mac.output.result.deviceId}","tool":"device_status","arguments":"${input.options}"},"when":{"nonEmpty":"${step.mac.output.result.deviceId}"}}
            """, inputs: #"{"options":"object","targets":"array"}"#,
            outputs: #"{"first":"${step.list.output[0].deviceId}","result":"${step.call.output}"}"#,
            names: ["device_list", "script__select_mac", "device_call"])
        for online in [false, true] {
            let result = await store.run(name: "test_v2", inputs: ["targets": .array([.string("macOS")]), "options": .object([:])]) { tool, json in
                switch tool {
                case "device_list": return #"[{"deviceId":"mac","platform":"macOS"}]"#
                case "script__select_mac":
                    XCTAssertEqual(json, #"{"devices":[{"deviceId":"mac","platform":"macOS"}],"hints":["macOS"]}"#)
                    return online ? #"{"result":{"deviceId":"mac"}}"# : #"{"result":null}"#
                case "device_call":
                    XCTAssertTrue(online)
                    XCTAssertEqual(json, #"{"arguments":{},"deviceId":"mac","tool":"device_status"}"#)
                    return #"{"status":"completed"}"#
                default: XCTFail(tool); return "{}"
                }
            }
            XCTAssertEqual(result.status, "success", result.error ?? "")
            XCTAssertEqual(result.outputs["first"], .string("mac"))
            XCTAssertEqual(result.outputs["result"], online ? .object(["status": .string("completed")]) : .null)
            XCTAssertEqual(result.skipped, online ? [] : ["call"])
        }
    }

    func testV2OnErrorCannotContinueAfterGuardCancellationUnknownOrLedgerErrors() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try installV2(root, steps: """
            {"id":"one","tool":"device_call","arguments":{},"onError":"continue"},
            {"id":"two","tool":"recipe__nested","arguments":{}}
            """, names: ["device_call", "recipe__nested"])
        for output in [#"{"ok":false,"denied":true}"#, #"{"cancelled":true}"#, #"{"status":"outcome_unknown"}"#,
                       #"{"status":"failed","error":{"code":"device_denied"}}"#, #"{"status":"pending"}"#,
                       #"{"status":"failed","error":{"code":"device_tool_forbidden"}}"#,
                       #"{"status":"completed","result":{"ok":false,"code":"cycle_detected"}}"#,
                       #"{"status":"completed","result":{"fatal":true}}"#,
                       #"{"status":"completed","result":{"error":"approval_required"}}"#] {
            let result = await store.run(name: "test_v2", inputs: [:]) { name, _ in
                XCTAssertEqual(name, "device_call")
                return output
            }
            XCTAssertEqual(result.failedStep, "one")
            XCTAssertTrue(result.isFatal)
        }
        let ordinary = await store.run(name: "test_v2", inputs: [:]) { name, _ in
            name == "device_call" ? #"{"status":"completed","result":{"ok":false,"error":"not_found"}}"# : "{}"
        }
        XCTAssertEqual(ordinary.status, "partial")
        XCTAssertEqual(ordinary.completedSteps, ["two"])
        for failure in [DesktopBlockFailure("cycle_detected"), DesktopBlockFailure("ledger", kind: .durability),
                        DesktopBlockFailure("outcome_unknown", kind: .unknown)] {
            let result = await store.run(name: "test_v2", inputs: [:]) { name, _ in
                XCTAssertEqual(name, "device_call")
                throw failure
            }
            XCTAssertEqual(result.failure, failure)
        }
        store.currentTools = { ["device_call"] }
        let result = await store.run(name: "test_v2", inputs: [:]) { _, _ in XCTFail(); return "{}" }
        XCTAssertTrue(result.isFatal, "A disabled dependency stops the entire run before the first step")
    }

    func testV2RejectsInvalidPathsConditionsDefaultsAndMoreThan24Steps() throws {
        let valid = DesktopRecipeStep(id: "first", tool: "tools_list", arguments: [:])
        let allowed = (1...24).map { DesktopRecipeStep(id: "s\($0)", tool: "tools_list", arguments: [:]) }
        func validate(_ steps: [DesktopRecipeStep], inputs: [String: DesktopRecipeInputType] = [:]) throws {
            try DesktopRecipeManifest(schema: "amber.recipe.v2", name: "test_v2", version: "1", description: "验证",
                                      inputs: inputs, steps: steps, outputs: [:]).validated(registeredTools: tools)
        }
        XCTAssertNoThrow(try validate(allowed))
        XCTAssertThrowsError(try validate(allowed + [valid]))
        XCTAssertThrowsError(try validate([]))
        XCTAssertThrowsError(try validate([valid], inputs: ["test": .init(.array, defaultValue: .null)]))
        for path in ["${step.first.output[-1]}", "${step.first.output[0}", "${step.first.output.extra.}", "a ${step.after.output}"] {
            XCTAssertThrowsError(try validate([valid, DesktopRecipeStep(id: "after", tool: "tools_list", arguments: ["a": .array([.string(path)])])]))
        }
        for bad in [DesktopRecipeJSONValue.null, .object(["eq": .array([.bool(true)])]), .object(["other": .bool(true)])] {
            var step = valid
            step.when = bad
            XCTAssertThrowsError(try validate([step]))
        }
    }
}

@MainActor private final class RecipeCalls {
    var names: [String] = []
    var task: Task<DesktopRecipeRunResult, Never>?
}

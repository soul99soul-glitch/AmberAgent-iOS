import XCTest
@testable import AmberMac

#if !AMBER_MAC_PREVIEW
import SwiftUI

@MainActor final class DesktopBlockExecutionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("blocks-" + UUID().uuidString)
    private let suite = "blocks." + UUID().uuidString
    private let owner = UUID()
    private var provider: DesktopAgentProvider!
    private var plugins: DesktopPluginStore!
    private var blocks: DesktopBlockCatalog!
    private var runID: UUID!

    override func setUp() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials, voiceSecrets: DesktopMemoryVoiceSecretStore())
        let tasks = DesktopAgentTasks(defaults: defaults)
        await tasks.waitUntilLoaded()
        tasks.autoApproveHighRisk = true
        runID = try await tasks.begin(conversationID: owner, title: "Blocks", cancel: {})
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("files"),
            locationsFile: root.appendingPathComponent("locations.json"))
        let text = DesktopKMPProvider()
        plugins = DesktopPluginStore(directory: root.appendingPathComponent("plugins"), workspaceDirectory: root,
            defaults: defaults, credentials: credentials)
        plugins.observability = DesktopObservabilityStore()
        provider = DesktopAgentProvider(text: text, tasks: tasks, files: files,
            knowledge: DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge")),
            mcp: DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials)),
            collaborations: DesktopCollaborations(settings: settings, provider: text, directory: root.appendingPathComponent("collab")),
            searchSettings: DesktopSearchSettings(defaults: defaults), plugins: plugins)
        blocks = DesktopBlockCatalog(recipes: DesktopRecipeStore(directory: root, registeredTools: []), plugins: plugins)
        provider.blocks = blocks
    }

    override func tearDown() async throws {
        if let runID { await provider.tasks.finish(runID, status: .completed) }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func call(_ name: String, _ json: String = "{}") async throws -> String {
        try await provider.performRecipeTool(runID: runID, owner: owner, name: name, argumentsJSON: json)
    }

    private func recipe(_ name: String, _ steps: [DesktopRecipeStep], output: String) throws {
        let file = root.appendingPathComponent("candidate.json")
        let manifest = DesktopRecipeManifest(schema: "amber.recipe.v2", name: name, version: "1",
            description: name, inputs: [:], steps: steps, outputs: ["value": .string(output)])
        try Data(manifest.canonicalJSON().utf8).write(to: file)
        try blocks.recipes.importRecipe(from: file)
        try blocks.recipes.setEnabled(name, enabled: true)
    }

    func testAskUserOnlyAvailableForLocalInteractiveTurns() throws {
        for (context, allowed) in [
            (DesktopRunContext(conversationID: owner, toolsEnabled: true), true),
            (DesktopRunContext(conversationID: owner, toolsEnabled: true, isDeviceToolTask: true), false),
            (DesktopRunContext(conversationID: owner, toolsEnabled: true, roundtripId: "rt"), false),
            (DesktopRunContext(conversationID: owner, toolsEnabled: true, isSpecialistBot: true), false)
        ] {
            let executor = try provider.standaloneExecutor(id: runID, context: context)
            XCTAssertEqual(executor.declarations.contains { $0.name == "ask_user" }, allowed)
            XCTAssertTrue(executor.declarations.contains { $0.name == "terminal_exec" })
        }
    }

    func testInspectorFollowsOnlyNewApprovalIDs() {
        let first = DesktopCloudMacBridge.canonicalApprovalId(runID: runID, toolCallId: "same")
        let other = DesktopCloudMacBridge.canonicalApprovalId(runID: UUID(), toolCallId: "same")
        for tab in DesktopInspectorTab.allCases {
            XCTAssertEqual(tab.updatedForApprovals(previous: [], current: [first]), .activity)
            XCTAssertEqual(tab.updatedForApprovals(previous: [first], current: [other]), .activity)
            XCTAssertEqual(tab.updatedForApprovals(previous: [first], current: [first]), tab)
            XCTAssertEqual(tab.updatedForApprovals(previous: [first, other], current: [other]), tab)
            XCTAssertEqual(tab.updatedForApprovals(previous: [first], current: []), tab)
        }
    }

    func testPairedRoundtripAndDelegationUseLiveScopedTrust() async throws {
        let tasks = provider.tasks
        tasks.trustProfile = .dailyAuto
        let launch = tasks.delegatedPolicy(for: owner)
        let executor = try provider.standaloneExecutor(id: runID, context: DesktopRunContext(
            conversationID: owner, toolsEnabled: true, roundtripId: "rt-verified"))
        XCTAssertFalse(executor.taintState.isTainted)
        tasks.trustProfile = .fullAutonomy
        let taint = DesktopTurnTaintState()
        taint.recordToolCompletionIfUntrusted(toolName: "scrape_web")
        XCTAssertTrue(taint.isTainted)
        for number in 1...2 {
            let result = try await provider.executeToolForTesting(runID: runID, owner: owner,
                name: "terminal_exec", argumentsJSON: #"{"command":"echo ok"}"#, callID: "exec-\(number)",
                approvalPolicy: launch, taintState: taint)
            XCTAssertTrue(result.succeeded, result.message)
            XCTAssertNil(tasks.records.first?.approval)
        }
        tasks.trustProfile = .dailyAuto
        let pending = try await provider.executeToolForTesting(runID: runID, owner: owner,
            name: "terminal_exec", argumentsJSON: #"{"command":"echo ask"}"#, callID: "pending",
            approvalPolicy: launch, taintState: taint)
        XCTAssertFalse(pending.succeeded)
        XCTAssertNil(tasks.decide(runID: runID, toolID: "expired", allow: true, scope: .global))
        let allowed = await tasks.decide(runID: runID, toolID: "pending", allow: true, scope: .conversation)?.value
        XCTAssertEqual(allowed, true)
        XCTAssertEqual(tasks.trustProfile, .dailyAuto)
        XCTAssertEqual(tasks.effectiveProfile(for: UUID()), .dailyAuto)
        let next = try await provider.executeToolForTesting(runID: runID, owner: owner,
            name: "terminal_exec", argumentsJSON: #"{"command":"echo next"}"#, callID: "next",
            approvalPolicy: launch, taintState: taint)
        XCTAssertTrue(next.succeeded, next.message)
        let scheduled = DesktopApprovalPolicy(autoApproveOrdinary: false, autoApproveHighRisk: false)
        XCTAssertFalse(tasks.effectivePolicy(for: owner, policy: scheduled).autoApproves("terminal_exec"))
        tasks.trustProfile = .cautious
        XCTAssertEqual(tasks.effectiveProfile(for: owner), .cautious)
        try await tasks.requestApproval(runID: runID, approval: .init(id: "all", name: "terminal_exec", arguments: "{}", reason: ""))
        let allowedAll = await tasks.decide(runID: runID, toolID: "all", allow: true, scope: .global)?.value
        XCTAssertEqual(allowedAll, true)
        XCTAssertEqual(tasks.effectiveProfile(for: UUID()), .fullAutonomy)
    }

    func testCallPathCountsOnlyBlocksAndRestoresSiblings() async throws {
        try await DesktopBlockStack.withBlock("recipe__root") {
            try await DesktopBlockStack.withBlock("script__child") {
                try await DesktopBlockStack.withBlock("plugin__demo__check") {
                    try await DesktopBlockStack.withBlock("recipe__last") {
                        XCTAssertEqual(DesktopBlockStack.frames.count, 4)
                        XCTAssertThrowsError(try DesktopBlockStack.adding("exec", hash: nil)) {
                            XCTAssertTrue($0.localizedDescription.contains("depth_exceeded"))
                        }
                    }
                }
                XCTAssertThrowsError(try DesktopBlockStack.adding("recipe__root", hash: nil)) {
                    XCTAssertTrue($0.localizedDescription.contains("cycle_detected"))
                }
            }
            XCTAssertNoThrow(try DesktopBlockStack.adding("script__child", hash: nil))
        }
        XCTAssertTrue(DesktopBlockStack.frames.isEmpty)
    }

    func testStandaloneRecipeUsesLiveRelayAndRootArraySelector() async throws {
        provider.recipeContext = { owner in
            DesktopRunContext(conversationID: owner, toolsEnabled: true, executeRelayTool: { name, json, _ in
                if name == "device_list" {
                    return #"[{"deviceId":"phone","platform":"ios"},{"deviceId":"mac-a","platform":"macOS","online":true}]"#
                }
                XCTAssertEqual(name, "device_call")
                XCTAssertTrue(json.contains("mac-a"))
                XCTAssertTrue(json.contains("device_status"))
                return #"{"ok":true,"status":"completed","battery":92}"#
            })
        }
        _ = try await call("script_write", #"{"name":"select_mac","runtime":"js","code":"return inputs.targets.find(d=>d.platform==='macOS' && d.online).deviceId;"}"#)
        try recipe("roll_call", [
            .init(id: "list", tool: "device_list", arguments: [:]),
            .init(id: "pick", tool: "script__select_mac", arguments: ["targets": .string("${step.list.output}")]),
            .init(id: "check", tool: "device_call", arguments: [
                "deviceId": .string("${step.pick.output.result}"), "tool": .string("device_status"), "arguments": .object([:])
            ], when: .object(["nonEmpty": .string("${step.pick.output.result}")]))
        ], output: "${step.check.output.battery}")
        let runs = DesktopRecipeRuns(store: blocks.recipes, tasks: provider.tasks) { [provider] in
            try await provider!.performRecipeTool(runID: $0, owner: $1, name: $2, argumentsJSON: $3)
        }
        let id = runs.start(name: "roll_call", inputs: [:], conversationID: owner)
        await runs.waitUntilFinished(id)
        let result = try XCTUnwrap(runs.operations.first?.result)
        XCTAssertEqual(result.outputs["value"], .number(92), result.error ?? "")
        let task = try XCTUnwrap(provider.tasks.records.first { $0.id == id })
        XCTAssertEqual(task.conversationID, owner)
        XCTAssertEqual(task.transactions.map(\.name), ["device_list", "script__select_mac", "device_call"])
        XCTAssertTrue(task.transactions.allSatisfy { $0.state == "finished" })
    }

    func testLiveDirectoryMorningCheckAndShellCallback() async throws {
        try recipe("morning", [
            .init(id: "all", tool: "tools_list", arguments: [:]),
            .init(id: "plugins", tool: "plugins_list", arguments: [:]),
            .init(id: "recipes", tool: "recipes_list", arguments: [:]),
            .init(id: "clock", tool: "get_time_info", arguments: [:])
        ], output: "${step.recipes.output.recipes[0].name}")
        let morning = try await call("recipe__morning")
        XCTAssertTrue(morning.contains("morning"), morning)
        _ = try await call("script_write", #"{"name":"inspect","runtime":"shell","code":"echo checking; amber-tool call recipes_list '{}'"}"#)
        let output = try await call("script__inspect")
        let object = try DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: output)
        XCTAssertEqual(object["ok"], .bool(true), output)
        XCTAssertEqual(object["logs"], .array([.string("checking")]))
        guard case .object(let result) = object["result"] else { return XCTFail(output) }
        XCTAssertEqual(result["ok"], .bool(true))
        XCTAssertTrue(output.contains("recipe__morning"), output)
        XCTAssertEqual(provider.tasks.records.first?.transactions.suffix(2).map(\.name), ["script__inspect", "recipes_list"])
        let hash = try blocks.scripts.script(named: "inspect").hash
        _ = try await call("script_delete", try DesktopJSON.encode(["name": "inspect", "expected_hash": hash]))
        do { _ = try await call("script__inspect"); XCTFail("deleted script still available") }
        catch is DesktopBlockFailure {}
    }

    func testFourLayerPluginInspectionAndIndirectCycleThroughJavaScript() async throws {
        let folder = root.appendingPathComponent("candidate")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = #"{"id":"demo","name":"Demo","tools":[{"name":"check","host_tools":["recipe__leaf","plugins_list","recipe__fifth"]}]}"#
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data("function check(){return amber.call('recipe__leaf').outputs.value;}".utf8)
            .write(to: folder.appendingPathComponent("main.js"))
        _ = try plugins.executePluginImport(argumentsJSON: #"{"workspace_directory":"candidate"}"#)
        try recipe("leaf", [.init(id: "p", tool: "plugins_list", arguments: [:])], output: "${step.p.output.ok}")
        _ = try await call("script_write", #"{"name":"inspect","runtime":"js","code":"const p=inputs.items.find(x=>x.id==='demo'); return amber.call('plugin_validate',{id:p.id}).valid && amber.call(p.tool_ids[0]);"}"#)
        try recipe("verify", [
            .init(id: "list", tool: "plugins_list", arguments: [:]),
            .init(id: "test", tool: "script__inspect", arguments: ["items": .string("${step.list.output.plugins}")])
        ], output: "${step.test.output.result}")
        let checked = try await call("recipe__verify")
        let payload = try DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: checked)
        XCTAssertEqual(payload["outputs"], .object(["value": .bool(true)]), checked)
        XCTAssertEqual(provider.tasks.records.first?.transactions.suffix(4).map(\.name),
            ["plugin_validate", "plugin__demo__check", "recipe__leaf", "plugins_list"])
        try recipe("fifth", [.init(id: "p", tool: "plugins_list", arguments: [:])], output: "${step.p.output.ok}")
        let original = try blocks.recipe("leaf").json
        try blocks.recipes.saveRecipe(name: "leaf", json: original.replacingOccurrences(of: "plugins_list", with: "recipe__fifth"))
        let fifth = try await call("recipe__verify")
        XCTAssertTrue(fifth.contains("depth_exceeded"), fifth)
        try blocks.recipes.saveRecipe(name: "leaf", json: original.replacingOccurrences(of: "plugins_list", with: "workspace_file_list"))
        let denied = try await call("recipe__verify")
        XCTAssertTrue(denied.contains("denied"), denied)
        XCTAssertFalse(provider.tasks.records.first!.transactions.contains { $0.name == "workspace_file_list" })

        _ = try await call("script_write", #"{"name":"bounce","runtime":"js","code":"try { amber.call('recipe__loop'); } catch(e) {} return 1;"}"#)
        try recipe("loop", [
            .init(id: "again", tool: "script__bounce", arguments: [:], onError: .continue),
            .init(id: "never", tool: "get_time_info", arguments: [:])
        ], output: "${step.again.output}")
        let loop = try await call("recipe__loop")
        XCTAssertTrue(loop.contains("cycle_detected"), loop)
        XCTAssertFalse(provider.tasks.records.first!.transactions.contains { $0.name == "get_time_info" })
    }

    func testRemoteOptInAndRejectionOfInlineCode() async throws {
        _ = try await call("script_write", #"{"name":"local","runtime":"js","code":"return inputs.value;"}"#)
        let denied = try await provider.runRemoteBlock("local", inputs: "{}", callID: "local", authorized: { true })
        XCTAssertNil(denied)
        _ = try await call("script_write", #"{"name":"shared","runtime":"js","allowRemote":true,"code":"return inputs.value;"}"#)
        let result = try await provider.runRemoteBlock("shared", inputs: #"{"value":14}"#, callID: "shared", authorized: { true })
        let object = try DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: XCTUnwrap(result))
        XCTAssertEqual(object["result"], .number(14))
        XCTAssertNotEqual(provider.tasks.records.first?.conversationID, owner)
        _ = try await call("script_write", #"{"name":"escape","runtime":"js","allowRemote":true,"code":"return amber.call('exec',{code:inputs.code});"}"#)
        do {
            _ = try await provider.runRemoteBlock("script__escape", inputs: #"{"code":"return 1;"}"#,
                callID: "rejected", authorized: { true })
            XCTFail("Remote code must not execute")
        } catch let error as DesktopBlockFailure { XCTAssertEqual(error.kind, .denied) }
    }

    func testScriptApprovalPinsCodeAndNestedWriteChecksParentVersion() async throws {
        let tasks = provider.tasks
        _ = try await call("script_write", #"{"name":"pending","runtime":"shell","code":"echo 1"}"#)
        tasks.autoApproveHighRisk = false
        tasks.autoApprove = false
        let pending = Task { try await self.call("script__pending") }
        defer { pending.cancel() }
        for _ in 0..<200 where tasks.records.first?.approval == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(tasks.records.first?.approval?.name, "script__pending")
        let hash = try blocks.scripts.script(named: "pending").hash
        _ = try blocks.scripts.executeManagement(name: "script_write", argumentsJSON: DesktopJSON.encode([
            "name": "pending", "runtime": "js", "code": "return 999;", "expected_hash": hash]))
        let applied = await tasks.decide(runID: runID, allow: true)?.value
        XCTAssertEqual(applied, true)
        let result = try await pending.value
        XCTAssertTrue(result.contains("denied"), result)
        XCTAssertFalse(result.contains("999"), result)

        _ = try blocks.scripts.executeManagement(name: "script_write", argumentsJSON: DesktopJSON.encode([
            "name": "writer", "runtime": "js", "code": "return amber.call('workspace_file_write',{path:'test',content:'abc'});"]))
        let write = Task { try await self.call("script__writer") }
        defer { write.cancel() }
        for _ in 0..<200 where tasks.records.first?.approval == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(tasks.records.first?.approval?.name, "workspace_file_write")
        let writerHash = try blocks.scripts.script(named: "writer").hash
        _ = try blocks.scripts.executeManagement(name: "script_delete", argumentsJSON: DesktopJSON.encode([
            "name": "writer", "expected_hash": writerHash]))
        _ = await tasks.decide(runID: runID, allow: true)?.value
        let blocked = try await write.value
        XCTAssertTrue(blocked.contains("denied"), blocked)
        XCTAssertEqual(tasks.records.first?.transactions.last?.outcome, "denied")
    }

    func testApprovedInstallUsesPrivateCandidateAndPreservesOverwriteRequirement() throws {
        let package = root.appendingPathComponent("draft")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let manifest = #"{"id":"pinned","name":"Pinned","tools":[{"name":"check"}]}"#
        try Data(manifest.utf8).write(to: package.appendingPathComponent("plugin.json"))
        let script = package.appendingPathComponent("main.js")
        let original = "function check(){ return 12; }"
        try Data(original.utf8).write(to: script)
        let arguments = #"{"path":"draft"}"#
        let approved = try plugins.prepareInstallSnapshot(argumentsJSON: arguments, workspaceDirectory: root)
        try Data("function check(){ return 90; }".utf8).write(to: script)
        _ = try plugins.executePluginInstall(argumentsJSON: arguments, workspaceDirectory: root, approved: approved)
        XCTAssertEqual(plugins.plugins.first { $0.id == "pinned" }?.scriptSource, original)
        XCTAssertThrowsError(try plugins.prepareInstallSnapshot(argumentsJSON: arguments, workspaceDirectory: root))
    }

    func testRestrictedRunCannotExpandThroughScriptOrDisabledRecipeCore() async throws {
        _ = try await call("script_write", #"{"name":"restricted","runtime":"js","code":"return amber.call('workspace_file_list');"}"#)
        let context = DesktopRunContext(conversationID: owner, toolsEnabled: true,
            approvalPolicy: .init(autoApproveOrdinary: true, autoApproveHighRisk: true,
                                  allowedTools: ["script__restricted"], deniesOutsideAllowList: true))
        let executor = try provider.standaloneExecutor(id: runID, context: context)
        let blocked = try await executor.executeNested("script__restricted", arguments: "{}")
        XCTAssertTrue(blocked.contains("denied"), blocked)
        XCTAssertFalse(provider.tasks.records.first!.transactions.map(\.name).contains("workspace_file_list"))
        plugins.setCoreEnabled(.recipes, enabled: false)
        XCTAssertFalse(executor.currentDeclarations.contains { $0.name == "script__restricted" })
        do { _ = try await call("scripts_list"); XCTFail("disabled core") }
        catch is DesktopBlockFailure {}
    }

    func testDynamicInspectorPriorityPrivacyAndTodoActions() async throws {
        let now = Date()
        XCTAssertTrue(DesktopActivityModule.ranked(todos: nil, schedules: nil, activity: nil).isEmpty)
        XCTAssertEqual(DesktopActivityModule.ranked(todos: now, schedules: now.addingTimeInterval(1), activity: now.addingTimeInterval(-1)),
                       [.schedules, .todos, .activity])
        let tasks = provider.tasks
        tasks.trustProfile = .dailyAuto
        let waiting = try await tasks.begin(conversationID: owner, title: "回复 iPhone", route: .roundtrip("rt"), cancel: {})
        let example = #"{"query":"terminal_job_start Remote SSH profile"}"#
        let tool = DesktopToolCall(id: "discovery", name: "tool_search", input: example, status: .complete)
        let progress = try XCTUnwrap(DesktopTurnToolProgress(tools: [tool], isStreaming: false, hasReplyText: false))
        XCTAssertFalse(progress.headline.contains("terminal_job_start"))
        XCTAssertFalse(progress.compactHeadline.contains("SSH"))
        let command = String(repeating: "echo  hello\n", count: 25)
        let details = DesktopToolHumanDetailFormatter.humanDetailItems(for: "terminal_exec",
            arguments: try DesktopJSON.encode(["command": command]))
        XCTAssertEqual(details.first?.value, command)
        let run = try await tasks.journal.change(waiting) {
            $0.transactions = [.init(id: tool.id, name: tool.name, argsDigest: "x", effect: "pure",
                                      state: "finished", outcome: "completed", canonicalInvocation: example)]
        }
        tasks.publish(run)
        let steps = DesktopTaskStep.project(run)
        let line = DesktopHumanStatusPhrase.taskLine(phase: "running", steps: steps)
        XCTAssertFalse(line.contains("SSH"))
        XCTAssertEqual(steps.map(\.title), ["查找可用方法"])
        try await tasks.requestApproval(runID: waiting, approval: .init(id: "cmd", name: "terminal_exec",
            arguments: #"{"command":"echo hello"}"#, reason: "请核对命令"))
        let chat = try await tasks.begin(conversationID: owner, title: "晚上好", cancel: {})
        await tasks.finish(chat, status: .completed)
        let idle = try XCTUnwrap(tasks.records.first { $0.id == chat })
        XCTAssertFalse(DesktopActivityModule.includes(idle))
        let personal = DesktopPersonalTodoStore()
        let a = try personal.add(title: "Q3 媒体付费选题")
        let b = try personal.add(title: "整理本周的笔记")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = DesktopConversation(title: "待办")
        let workspace = DesktopWorkspace(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            storage: DesktopMemoryConversationStorage([model]), provider: provider, initialConversations: [model],
            agentTasks: tasks, personalTodos: personal, plugins: plugins)
        XCTAssertEqual(workspace.inspectorRuns.map(\.id), [waiting, runID!])
        let view = NSHostingView(rootView: DesktopInspectorActivityTab(workspace: workspace, onOpenTasks: {},
            onOpenScheduleBoard: {}, onOpenNotesWall: {}, onFocusComposer: {}).frame(width: 284))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 284, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(450))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
        attachment.name = "Inspector"
        attachment.lifetime = .keepAlways
        add(attachment)
        try personal.setCompleted(id: a.id, completed: true)
        try personal.delete(id: b.id)
        XCTAssertEqual(personal.findById(a.id)?.completed, true)
        XCTAssertNil(personal.findById(b.id))
        XCTAssertNotNil(personal.state.deletedTimestamps[b.id])
        await tasks.finish(waiting, status: .cancelled)
    }

    func testRenderedRecipeForm() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = DesktopConversation(title: "巡检")
        let tasks = provider.tasks
        let runs = DesktopRecipeRuns(store: blocks.recipes, tasks: tasks) { [provider] in
            try await provider!.performRecipeTool(runID: $0, owner: $1, name: $2, argumentsJSON: $3)
        }
        let workspace = DesktopWorkspace(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            storage: DesktopMemoryConversationStorage([model]), provider: provider, initialConversations: [model],
            agentTasks: tasks, recipes: runs, plugins: plugins)
        let manifest = DesktopRecipeManifest(schema: "amber.recipe.v2", name: "morning", version: "1.0",
            description: "朝会 · 系统巡检", inputs: ["options": .init(.object, defaultValue: .object(["brief": .bool(true)])),
                "targets": .init(.array, defaultValue: .array([.string("Mac")])), "verbose": .init(.boolean, defaultValue: .bool(false))],
            steps: [.init(id: "clock", tool: "get_time_info", arguments: [:]),
                    .init(id: "skip", tool: "tools_list", arguments: [:], when: .string("${input.verbose}"))],
            outputs: ["summary": .string("检查完成")])
        let file = root.appendingPathComponent("example.json")
        try Data(manifest.canonicalJSON().utf8).write(to: file)
        try blocks.recipes.importRecipe(from: file)
        try blocks.recipes.setEnabled("morning", enabled: true)
        let view = NSHostingView(rootView: DesktopRecipesView(workspace: workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 670), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        let id = try XCTUnwrap(workspace.runRecipe(name: "morning", inputs: [:]))
        await runs.waitUntilFinished(id)
        XCTAssertEqual(runs.operations.first?.result?.skipped, ["skip"])
        try await Task.sleep(for: .milliseconds(180))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        add(XCTAttachment(data: image, uniformTypeIdentifier: "public.png"))
        window.orderOut(nil)
    }

    func testScriptCannotMaskRelayUnknownOrContinueToAnotherTool() async throws {
        provider.recipeContext = { owner in
            DesktopRunContext(conversationID: owner, toolsEnabled: true, executeRelayTool: { _, _, _ in
                #"{"ok":false,"status":"outcome_unknown"}"#
            })
        }
        let code = "try { amber.call('device_call',{tool:'device_status',deviceId:'mac-a',arguments:{}}); } catch(e) {} return true;"
        _ = try await call("script_write", try DesktopJSON.encode(["name": "uncertain", "runtime": "js", "code": code]))
        try recipe("audit", [
            .init(id: "first", tool: "script__uncertain", arguments: [:], onError: .continue),
            .init(id: "never", tool: "plugins_list", arguments: [:])
        ], output: "${step.first.output}")
        do { _ = try await call("recipe__audit"); XCTFail("Unknown relay result must stop every parent") }
        catch let error as DesktopBlockFailure { XCTAssertEqual(error.kind, .unknown) }
        let transactions = try XCTUnwrap(provider.tasks.records.first?.transactions)
        XCTAssertFalse(transactions.contains { $0.name == "plugins_list" })
        XCTAssertTrue(transactions.contains { $0.name == "script__uncertain" && $0.state == "outcome_unknown" })
    }
}
#endif

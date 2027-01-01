import XCTest
import AppKit
import SwiftUI
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopMacUIV2Tests: XCTestCase {
    typealias Tools = DesktopMacUITools

    private func sample(trimmed: Bool = false, truncated: Bool = false, blocked: Bool = false) throws -> MacUIFrame {
        let box = CGRect(x: 20, y: 20, width: 200, height: 200)
        let root = MacAX.application(getpid())
        var tree = MacUITree<MacAX>()
        tree.trimmed = trimmed
        tree.truncated = truncated
        tree.blockImage = blocked
        let node = MacUINode(role: "AXButton", label: "发送", bounds: CGRect(x: 30,y: 40,width: 60,height: 30),
                             focused: true, actions: ["AXPress"], selected: true)
        tree.rows.append(.init(ref: "e1", parent: nil, node: node, element: root))
        return MacUIFrame(run: UUID(), scope: try .init("{}"), windows: [], window: nil, display: nil,
                          layout: [:], region: box, tree: tree, root: root, focus: nil)
    }

    func testActFrameExistsOnlyInRequestAndLedgerReplaysReplan() async throws {
        let frame = try sample()
        let receipt = try Tools.json(["ok":true,"snapshot_id":frame.id,"status":"dispatched","nodes":["secretAX"],"text":"draft"])
        let call = try DesktopProviderBridge.shared.toolInvocation(callId: "act", name: Tools.act, arguments: "{}")
        let tool = try XCTUnwrap(call.parts.first as? UIMessagePart.Tool)
        let output = [UIMessagePart.Text(text: receipt, metadata: nil), UIMessagePart.Text(text: "secretAX", metadata: nil),
                      UIMessagePart.Image(url: "data:image/jpeg;base64,secret", metadata: nil)] as [UIMessagePart]
        let live = MacUILiveOutput(id: frame.id, envelope: receipt, lines: frame.lines, image: "data:image/jpeg;base64,secret")
        let safe = try XCTUnwrap(DesktopEngineLedger.receipt(Tools.act, IosToolOutputJsonBridge.shared.encode(parts: output)))
        XCTAssertFalse(safe.contains("secret") || safe.contains("draft"))
        let sanitized = try IosToolOutputJsonBridge.shared.decode(json: safe)
        let part = PromptTranscript.shared.doCopyTool(tool: tool, input: "{}", output: sanitized)
        let message = UIMessage(id: call.id, role: call.role, parts: [part], annotations: call.annotations, createdAt: call.createdAt,
                                finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        let request = DesktopEngineTranscript.history(message, keepingSnapshot: frame.id, forModel: true, live: live)
        XCTAssertEqual((request.parts.first as? UIMessagePart.Tool)?.output.count, 3)
        XCTAssertEqual((message.parts.first as? UIMessagePart.Tool)?.output.count, 1)
        let persisted = try DesktopProviderBridge.shared.projectMessages(messages: [DesktopEngineTranscript.history(request)])
        XCTAssertFalse(persisted.contains("发送") || persisted.contains("secret"))
        let tasks = DesktopAgentTasks(directory: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let id = try await tasks.begin(conversationID: UUID(), title: "操作", cancel: {})
        let ledger = DesktopEngineLedger(tasks: tasks, runID: id)
        _ = await ledger.recordToolCallPrepared(runId: id.uuidString, toolCallId: "run", toolName: Tools.run, argsDigest: "1", effectClass: .sideEffect)
        _ = await ledger.recordToolCallTerminal(runId: id.uuidString, toolCallId: "run", outcome: "completed_requires_replan", resultPayload: safe)
        let result = await ledger.recordToolCallPrepared(runId: id.uuidString, toolCallId: "run", toolName: Tools.run, argsDigest: "1", effectClass: .sideEffect)
        guard case .replay(_, true) = result else { return XCTFail("lost replan") }
        await tasks.finish(id, status: .completed)
    }

    func testCompactRowsMasksAndQuotaDoNotStopTraversal() throws {
        var f = try sample()
        f.changed = ["e1"]
        XCTAssertEqual(f.lines, "*+e1 button \"发送\" @(10,20,60,30) press selected")
        XCTAssertEqual(f.maskCoverage, "complete")
        f = try sample(trimmed: true)
        XCTAssertEqual(f.maskCoverage, "complete")
        f = try sample(truncated: true)
        XCTAssertEqual(f.maskCoverage, "partial")
        f = try sample(blocked: true)
        XCTAssertEqual(f.maskCoverage, "blocked")
        let tree = MacUITree<Int>.read(root: 0, region: f.region, inspect: { index in
            MacUINode(role: "AXStaticText", label: "text", bounds: f.region, secure: index == 99)
        }, children: { $0 == 0 ? Array(1...99) : [] })
        XCTAssertEqual(tree.rows.count, 50)
        XCTAssertTrue(tree.trimmed && !tree.truncated)
        XCTAssertEqual(tree.masks, [f.region])
    }

    func testNamedDisplayKeepsSelectorAndVerifiesOnlySameElementValueChanges() throws {
        let run = UUID()
        let root = MacAX.application(91)
        let target = demo()
        func display(_ text: String, pid: pid_t = 92, truncated: Bool = false) throws -> MacUIFrame {
            var node = MacUINode(role: "AXStaticText")
            node.readLabel { ["AXDescription": "编辑字段", "AXValue": text][$0] }
            var tree = MacUITree<MacAX>()
            tree.truncated = truncated
            tree.rows.append(.init(ref: "e1", parent: nil, node: node, element: MacAX.application(pid)))
            return MacUIFrame(run: run, scope: try .init("{}"), windows: [target], window: target,
                              display: nil, layout: [:], region: target.frame, tree: tree, root: root, focus: nil)
        }
        let before = try display("6 × 7")
        let after = try display("42")
        XCTAssertEqual(after.lines, #"e1 statictext "编辑字段" value="42""#)
        XCTAssertEqual(after.tree.rows.first?.node.label, "编辑字段")
        XCTAssertNotEqual(before.fingerprint, after.fingerprint)
        XCTAssertTrue(after.hasDisplayChange(since: before))
        XCTAssertFalse(after.hasDisplayChange(since: after))
        XCTAssertFalse(try display("42", pid: 93).hasDisplayChange(since: before))
        XCTAssertFalse(try display("42", truncated: true).hasDisplayChange(since: before))
        XCTAssertFalse(try display("12:34").hasDisplayChange(since: before))
        let secret = try display("sk-abcdefghijklmnopqrstuv")
        XCTAssertFalse(secret.lines.contains("abcdef"))
        XCTAssertFalse(secret.hasDisplayChange(since: before))
        var password = MacUINode(role: "AXStaticText")
        password.readLabel { ["AXTitle": "密码", "AXValue": "123456"][$0] }
        XCTAssertNil(password.displayValue)
    }

    func testFlowBindingCompletionAndSlots() async throws {
        let f = try sample()
        let flow = try DesktopMacUIFlow(#"{"goal":"test","bundle_id":"demo","steps":[{"action":"click","target":{"label":"发送","role":"button"}}],"completion":{"kind":"selected","label":"发送"}}"#, active: false)
        XCTAssertThrowsError(try DesktopMacUIFlow.Step(["action":"hotkey", "key":"6", "bundle_id":"other"]))
        XCTAssertThrowsError(try DesktopMacUIFlow.Step(["action":"hotkey", "key":"6", "window_id":"other"]))
        let action = try Tools.Request(flow.steps[0].resolve(f))
        XCTAssertEqual(action.target, .ref("e1"))
        let matched = try await flow.completion.met(f)
        XCTAssertTrue(matched)
        let trimmed = try sample(trimmed: true)
        let absent = try MacUICondition(["kind":"absent","label":"missing"], semantic: false)
        let unknown = try await absent.met(trimmed)
        XCTAssertFalse(unknown)
        let raw = #"{"goal":"test","bundle_id":"demo","completion":{"kind":"goal_reached","description":"done"}}"#
        XCTAssertThrowsError(try DesktopMacUIFlow(raw, active: false))
        XCTAssertNoThrow(try DesktopMacUIFlow(raw, active: true))
        XCTAssertThrowsError(try MacUITextSlot(["slot_id":"s","purpose":"密码","text":"hidden"]))
        XCTAssertThrowsError(try MacUITextSlot(["slot_id":"s","purpose":"test","text":"a\nb"]))
        let choices = try DesktopMacUIGoal(slots: []).candidates(f)
        XCTAssertEqual(choices.count, 1)
        var watchdog = DeterministicLoopWatchdog(screenFingerprint: f.fingerprint)
        XCTAssertNil(watchdog.record(screenFingerprint: "next", actionKey: "click", kind: .click))
        XCTAssertEqual(watchdog.record(screenFingerprint: f.fingerprint, actionKey: "back", kind: .click), .oscillation)
    }

    func testOtherWindowAfterDispatchNeverBecomesLiveOutput() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: true, authorized: { true })
        let box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let intended = MacUIWindow(id: "1", pid: 91, launched: nil, bundle: "test.app", app: "A", frame: box)
        let other = MacUIWindow(id: "2", pid: 91, launched: nil, bundle: "test.app", app: "B", frame: box)
        service.lastVia = "AXPress"
        do {
            try await service.snapshot(.init(#"{"window_id":"1"}"#), allowEmpty: true, expectedWindow: intended,
                                       visibleWindows: { [other, intended] })
            XCTFail("Switched window must stop")
        } catch MacUIError.target_changed {}
        let result = try Tools.object(service.receipt("handback", error: .target_changed))
        XCTAssertEqual(result["effect"] as? String, "dispatched")
        XCTAssertEqual(result["fresh_observation_available"] as? Bool, false)
        XCTAssertNil(result["snapshot_id"])
        XCTAssertNil(try service.liveOutput())
    }

    func testIneffectiveClickExcludedAcrossTwoCorrections() throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let key = DesktopMacUIFlow.GoalKey(bundle: "demo", goal: "open")
        let f = try sample()
        let goal = DesktopMacUIGoal(slots: [])
        var progress = try service.beginGoal(key, screen: f.fingerprint)
        let click = Tools.Plan.clickKey(node: f.tree.rows[0].node, point: nil)
        XCTAssertEqual(try goal.candidates(f, watchdog: progress.watchdog).count, 1)
        XCTAssertNil(progress.watchdog.record(screenFingerprint: f.fingerprint, actionKey: click, kind: .click))
        progress.record(click, changed: false)
        for count in 1...2 {
            service.corrections[key] = progress
            progress = try service.beginGoal(key, screen: f.fingerprint)
            XCTAssertEqual(progress.watchdog.corrections, count)
            XCTAssertEqual(progress.recentSteps, [click + " unchanged"])
            XCTAssertTrue(try goal.candidates(f, watchdog: progress.watchdog).isEmpty)
        }
        service.corrections[key] = progress
        XCTAssertThrowsError(try service.beginGoal(key, screen: f.fingerprint)) {
            XCTAssertEqual($0 as? GUIHandbackReason, .correctionLimit)
        }
        XCTAssertNoThrow(try service.beginGoal(.init(bundle: "other", goal: key.goal), screen: f.fingerprint))
    }

    func testSameRunRefreshesRequiredStepsWithoutExposingHiddenTools() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let d = DesktopMacUIDecision(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        try d.saveKey("localTestKey")
        d.controls = true
        service.decision = d
        let transport = DesktopEngineTransport(macUI: service)
        let original = try DesktopProviderBridge.shared.declarations(json: DesktopAgentProvider.schemaJSON(Tools.declarations))
        for mode in [IOSJevMode.off, .active, .shadow] {
            d.mode = mode
            let tools = try await transport.refreshMacTools(original)
            let schema = try Tools.object(XCTUnwrap(tools.first { $0.name == Tools.run }?.parametersJsonSchema()))
            XCTAssertEqual((schema["required"] as? [String])?.contains("steps"), mode != .active)
            XCTAssertEqual(tools.map(\.name), original.map(\.name))
            let hidden = try await transport.refreshMacTools([])
            XCTAssertTrue(hidden.isEmpty)
        }
    }

    func testSteerStopsBeforeAcquiringKeyboardAndPreservesQueue() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let queue = ["stop"]
        service.hasPending = { !queue.isEmpty }
        let raw = #"{"goal":"open","bundle_id":"demo","steps":[{"action":"hotkey","key":"f1"}],"completion":{"kind":"visible","label":"Done"}}"#
        let result = await DesktopAgentExecutor.executeMac(service, name: Tools.run, raw: raw)
        guard case .replanRequired(let parts) = result else { return XCTFail("missing cut") }
        XCTAssertTrue((parts.first as? UIMessagePart.Text)?.text.contains("steered") == true)
        XCTAssertTrue(service.hasPending())
        XCTAssertFalse(service.input.partial)
    }

    func testActionLadderAndRisk() throws {
        let wait = #"{"action":"wait_until","snapshot_id":"s","condition":{"kind":"visible","label":"Hello"}}"#
        XCTAssertEqual(DesktopToolRegistry.effect(for: Tools.act, arguments: wait), .pure)
        XCTAssertNoThrow(try Tools.Request(#"{"action":"set_value","snapshot_id":"s","target":{"ref":"e1"},"text":"new"}"#))
        XCTAssertThrowsError(try Tools.Request(#"{"action":"set_value","snapshot_id":"s","text":"new"}"#))
        XCTAssertNoThrow(try Tools.Request(#"{"action":"invoke_menu","snapshot_id":"s","menu_path":["文件","打开"]}"#))
        XCTAssertThrowsError(try Tools.Request(#"{"action":"invoke_menu","snapshot_id":"s","menu_path":["文件"]}"#))
        for key in ["escape","home","end","f12","pageup","pagedown",".","/"] {
            XCTAssertNoThrow(try Tools.Request(Tools.json(["action":"hotkey","snapshot_id":"s","key":key])))
        }
        let full = DesktopApprovalPolicy(autoApproveOrdinary: true, autoApproveHighRisk: true)
        for name in [Tools.run,Tools.act] {
            XCTAssertTrue(full.autoApproves(name, hostRisk: .l3, localMacAction: true))
            XCTAssertFalse(full.autoApproves(name, hostRisk: .l3, localMacAction: false))
            XCTAssertTrue(DesktopTaintGuard.isUntrustedSource(toolName: name))
        }
    }

    func testAppConfigRoundTripAndKeyIsolation() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let values: [String:Any] = ["macUIMode":"active","macUIProvider":"geminiDecisions","macUIModel":"custom",
                                    "macUIControls":true,"macUIScreenshots":true]
        let result = try await workspace.manageAppConfig(domain: "settings", action: "set", arguments: ["values":values])
        XCTAssertEqual(result["ok"] as? Bool, true)
        let restored = DesktopMacUIDecision(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(restored.model, "custom")
        XCTAssertEqual(restored.reason, "missing_key")
        try restored.saveKey("privateTestKey")
        XCTAssertTrue(restored.active)
        XCTAssertFalse(try Tools.json(restored.status).contains("privateTestKey"))
        restored.provider = .systemone
        XCTAssertFalse(restored.active)
        let invalid = try await workspace.manageAppConfig(domain: "settings", action: "set", arguments: ["values":["macUIMode":"bad","macUIKey":"x"]])
        XCTAssertEqual(invalid["ok"] as? Bool, false)
    }

    func testDecisionWorkspacePrecedenceAndVoiceIsolation() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let legacy = #"{"mode":"active","provider":"bailianSystemone","models":{"bailianSystemone":"decision-model"},"controls":true,"screenshots":true,"slots":{}}"#
        defaults.set(Data(legacy.utf8), forKey: "desktop.cua.decision.v1")
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: DesktopMemoryVoiceSecretStore())
        let decision = settings.macDecision
        XCTAssertEqual(decision.mode, .active)
        XCTAssertTrue(decision.controls && decision.screenshots)
        XCTAssertEqual(decision.reason, "missing_endpoint")
        XCTAssertEqual(decision.status["endpoint_note"] as? String, IOSJevSettings.missingWorkspace)
        XCTAssertNil(IOSJevAPIStyle.bailianSystemone.provider.normalizedEndpoint("DASHSCOPE-intl.aliyuncs.com"))
        for bad in ["dashscope.aliyuncs.com", "https://DASHSCOPE.aliyuncs.com/relay", "host?api_key=hidden",
                    "dashscope-intl.aliyuncs.com", "https://DASHSCOPE-intl.aliyuncs.com/relay"] {
            XCTAssertThrowsError(try decision.setEndpoint(bad, for: .bailianSystemone))
        }
        try settings.saveProvider(.init(name: "通用", kind: .openAI, baseURL: "https://dashscope.aliyuncs.com", modelID: "chat"), apiKey: "")
        XCTAssertNil(decision.resolvedEndpoint)
        let runtime = DesktopMacUIDecision(defaults: defaults, credentials: DesktopMemoryCredentials())
        runtime.bailianWorkspaceHost = decision.bailianWorkspaceHost
        try runtime.saveKey("decision-test")
        let transport = JevStubTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "https://chat.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/systemone")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer decision-test")
            return (jevMixedPayload(noul: ["done":0.1], choice: ["next":"a1","progress":"advancing","blocker":"none"]), jevResponse(200))
        }
        func choose() async throws {
            _ = try await runtime.choose(goal: "go", lines: "e1", candidates: ["a1":"click e1"], semantic: true, image: nil, transport: transport)
        }
        do { try await choose(); XCTFail("Missing workspace must stop locally") }
        catch MacUIError.decision_unavailable {}
        XCTAssertEqual(transport.calls, 0)
        try settings.saveProvider(.init(name: "专属", kind: .openAI,
            baseURL: "https://chat.cn-beijing.maas.aliyuncs.com/v1", modelID: "chat"), apiKey: "")
        XCTAssertEqual(decision.resolvedEndpoint?.absoluteString, "https://chat.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/systemone")
        try await choose()
        XCTAssertEqual(transport.calls, 1)
        try settings.saveDashScopeRealtime(apiKey: "voice", baseUrl: "https://voice.cn-beijing.maas.aliyuncs.com")
        XCTAssertEqual(decision.resolvedEndpoint?.host, "voice.cn-beijing.maas.aliyuncs.com")
        settings.voiceSettings.dashScopeVoice.workspaceID = "selected"
        XCTAssertEqual(decision.resolvedEndpoint?.host, "selected.cn-beijing.maas.aliyuncs.com")
        try decision.setEndpoint("relay.example/custom", for: .bailianSystemone)
        XCTAssertEqual(decision.resolvedEndpoint?.host, "relay.example")
        XCTAssertEqual(settings.resolvedDashScopeRealtime()?.baseUrl, "wss://voice.cn-beijing.maas.aliyuncs.com")
        try decision.setEndpoint("", for: .bailianSystemone)
        XCTAssertEqual(decision.resolvedEndpoint, decision.defaultEndpoint)
    }

    func testDecisionEndpointToolApprovalAndReadback() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(), voiceSecrets: DesktopMemoryVoiceSecretStore())
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: DesktopAgentTasks(defaults: defaults))
        let set = #"{"domain":"jev","action":"set","values":{"apiStyle":"geminiDecisions","endpoint":"proxy.example?region=hidden"}}"#
        let reset = #"{"domain":"jev","action":"upsert","key":"endpoint","value":""}"#
        let get = #"{"domain":"jev","action":"get"}"#
        XCTAssertFalse(DesktopToolRegistry.requiresControlConfirmation("app_config", arguments: get))
        for input in [set, reset] {
            XCTAssertFalse(DesktopToolRegistry.requiresControlConfirmation("app_config", arguments: input))
            let preview = try XCTUnwrap(settings.macDecision.approvalPreview(input)).arguments
            XCTAssertFalse(DesktopToolRegistry.approvalMetadata(for: "app_config", arguments: preview).requiresLocalApproval)
            XCTAssertFalse(preview.contains("hidden"))
            XCTAssertTrue(preview.contains(input == set ? "proxy.example" : "恢复默认地址"))
        }
        func config(_ input: String) async throws -> [String:Any] {
            let result = try await workspace.runControlTool("app_config", input: input, owner: UUID())
            XCTAssertFalse(result.contains("hidden"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String:Any])
        }
        let tasks = workspace.agentTasks
        tasks.trustProfile = .fullAutonomy
        let agent = DesktopAgentProvider(text: DesktopKMPProvider(), tasks: tasks, files: workspace.files,
            knowledge: workspace.knowledge, mcp: workspace.mcp, collaborations: workspace.collaborations,
            searchSettings: workspace.searchSettings)
        agent.controlWorkspace = workspace
        let owner = UUID()
        let run = try await tasks.begin(conversationID: owner, title: "endpoint", cancel: {})
        func edit() async throws -> (succeeded: Bool, message: String) {
            try await agent.executeToolForTesting(runID: run, owner: owner, name: "app_config",
                argumentsJSON: set, callID: "set-address", approvalPolicy: nil)
        }
        let change = try await edit()
        XCTAssertTrue(change.succeeded)
        XCTAssertFalse(change.message.contains("hidden"))
        let current = try await config(get)
        let values = try XCTUnwrap(current["values"] as? [String:Any])
        XCTAssertEqual(values["endpoint"] as? String, "https://proxy.example/v1beta/decisions")
        XCTAssertEqual(values["customEndpoint"] as? String, values["endpoint"] as? String)
        XCTAssertEqual(values["defaultEndpoint"] as? String, IOSJevProvider.gemini.endpoint.absoluteString)
        let status = try workspace.automationRuntimeStatus()
        XCTAssertTrue(status.contains("proxy.example"))
        XCTAssertFalse(status.contains("hidden"))
        let invalid = try await config(#"{"domain":"jev","action":"set","values":{"apiStyle":"systemone","endpoint":"bad.example?token=hidden"}}"#)
        XCTAssertEqual(invalid["status"] as? String, "invalid_value")
        let restored = DesktopMacUIDecision(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(restored.provider, .geminiDecisions)
        XCTAssertEqual(restored.resolvedEndpoint?.query, "region=hidden")
        restored.provider = .systemone
        XCTAssertEqual(restored.resolvedEndpoint, IOSJevProvider.typesafe.endpoint)
        restored.provider = .geminiDecisions
        XCTAssertEqual(restored.resolvedEndpoint?.host, "proxy.example")
        let cleared = try await config(reset)
        XCTAssertEqual(cleared["ok"] as? Bool, true)
        XCTAssertEqual(settings.macDecision.resolvedEndpoint, IOSJevProvider.gemini.endpoint)
    }

    func testDecisionApprovalBindsImplicitEndpointInCautiousMode() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(),
                                       voiceSecrets: DesktopMemoryVoiceSecretStore())
        let tasks = DesktopAgentTasks(defaults: defaults)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
            provider: DesktopKMPProvider(), initialConversations: [], agentTasks: tasks)
        tasks.trustProfile = .cautious
        let agent = DesktopAgentProvider(text: DesktopKMPProvider(), tasks: tasks, files: workspace.files,
            knowledge: workspace.knowledge, mcp: workspace.mcp, collaborations: workspace.collaborations,
            searchSettings: workspace.searchSettings)
        agent.controlWorkspace = workspace
        let owner = UUID()
        let run = try await tasks.begin(conversationID: owner, title: "decision", cancel: {})
        func config(_ input: String, id: String) async throws -> (succeeded: Bool, message: String) {
            try await agent.executeToolForTesting(runID: run, owner: owner, name: "app_config",
                argumentsJSON: input, callID: id, approvalPolicy: nil)
        }
        let decision = settings.macDecision
        let edit = #"{"domain":"jev","action":"set","key":"endpoint","value":"relay.test?region=hidden"}"#
        let first = try await config(edit, id: "edit")
        XCTAssertTrue(first.message.hasPrefix("needs_approval:"))
        let preview = try XCTUnwrap(tasks.records.first { $0.id == run }?.approval?.arguments)
        XCTAssertTrue(preview.contains("relay.test"))
        XCTAssertFalse(preview.contains("hidden"))
        decision.provider = .geminiDecisions
        _ = await tasks.decide(runID: run, allow: true)?.value
        let stale = try await config(edit, id: "edit")
        XCTAssertFalse(stale.succeeded)
        XCTAssertTrue(stale.message.contains("重新确认"))
        XCTAssertEqual(decision.provider, .geminiDecisions)
        XCTAssertEqual(decision.resolvedEndpoint, decision.defaultEndpoint)
        decision.provider = .systemone
        XCTAssertEqual(decision.resolvedEndpoint, decision.defaultEndpoint)
        let again = try await config(edit, id: "edit")
        XCTAssertTrue(again.message.hasPrefix("needs_approval:"))
        _ = await tasks.decide(runID: run, allow: true)?.value
        let accepted = try await config(edit, id: "edit")
        XCTAssertTrue(accepted.succeeded)
        XCTAssertEqual(decision.resolvedEndpoint?.absoluteString, "https://relay.test/v1/systemone?region=hidden")
        let get = try await config(#"{"domain":"settings","action":"get","key":"macUIProvider"}"#, id: "get")
        XCTAssertTrue(get.succeeded && get.message.contains("systemone"))
        tasks.trustProfile = .fullAutonomy
        for input in [
            #"{"domain":"jev","action":"set","key":"apiStyle","value":"geminiDecisions"}"#,
            #"{"domain":"settings","action":"set","key":"macUIProvider","value":"geminiDecisions"}"#,
            #"{"domain":"settings","action":"upsert","values":{"macUIProvider":"geminiDecisions","macUIControls":true}}"#
        ] {
            decision.provider = .systemone
            let updated = try await config(input, id: UUID().uuidString)
            XCTAssertTrue(updated.succeeded, updated.message)
            XCTAssertEqual(decision.provider, .geminiDecisions)
            XCTAssertNil(tasks.records.first { $0.id == run }?.approval)
        }
        XCTAssertTrue(decision.controls)
        await tasks.finish(run, status: .completed)
    }

    func testOneDecisionRequestAndMissingRequiredAnswer() async throws {
        let d = DesktopMacUIDecision(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        d.mode = .active
        d.controls = true
        try d.saveKey("localTestKey")
        for complete in [true,false] {
            if !complete { try d.setEndpoint("relay.example", for: d.provider) }
            let transport = JevStubTransport { request in
                XCTAssertEqual(request.url?.absoluteString, complete ? IOSJevProvider.typesafe.endpoint.absoluteString : "https://relay.example/v1/systemone")
                var answer = ["next":"a1","progress":"advancing"]
                if complete { answer["blocker"] = "none" }
                return (jevMixedPayload(noul: ["done":0.1], choice: answer), jevResponse(200))
            }
            let answer = try await d.choose(goal: "go", lines: "e1", candidates: ["a1":"click e1"], semantic: true, image: nil, transport: transport)
            XCTAssertEqual(transport.calls, 1)
            XCTAssertEqual(answer.action, complete ? .select("a1") : .handback(.invalidAnswer))
        }
    }

    func testIndependentLeaseAndLastMomentCorrection() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let first = try service.input.arm()
        try service.input.begin(first)
        service.input.finish(first)
        let second = try service.input.arm()
        defer { service.input.finish(second) }
        try service.input.begin(second)
        XCTAssertNotEqual(first, second)
        XCTAssertThrowsError(try service.input.commit(first) { XCTFail("stale token") })
        service.hasPending = { true }
        do {
            try await MacAX.perform { try service.checkAXWrite() }
            XCTFail("steer must cancel")
        } catch { XCTAssertEqual(error as? MacUIError, .steered) }
    }

    func testDecisionSettingsRenderWithoutAnyCredential() throws {
        let decision = DesktopMacUIDecision(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        let view = NSHostingView(rootView: Form {
            DesktopMacUIDecisionSection(decision: decision)
        }.formStyle(.grouped).frame(width: 520, height: 410))
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 410)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: view.bounds.size))
        attachment.name = "Desktop CUA settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRealBatchCutsStaleActionOnSteerAndOnReplay() async throws {
        final class Steered: IOSToolExecutor {
            let calls = JevCallCounter()
            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                _ = calls.next()
                return .replanRequired([UIMessagePart.Text(text: MacUIError.steered.payload(), metadata: nil)])
            }
        }
        let tasks = DesktopAgentTasks(directory: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let run = try await tasks.begin(conversationID: UUID(), title: "queue", cancel: {})
        let ledger = DesktopEngineLedger(tasks: tasks, runID: run)
        @Sendable func runBatch(_ ledger: DesktopEngineLedger, _ run: UUID) async throws -> Int {
            let executor = Steered()
            let batch = IOSAgentToolBatchExecutor(executors: [Tools.run:executor, Tools.act:executor], ledger: ledger, ledgerRunId: run.uuidString)
            let calls = try [Tools.run, Tools.act].map { name in
                let message = try DesktopProviderBridge.shared.toolInvocation(callId: name, name: name, arguments: "{}")
                return try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
            }
            for _ in 0..<2 {
                var loop = IOSToolLoopGuard()
                _ = await batch.executeBatch(calls, isUserInitiated: true, loopGuard: &loop, onToolExecutionStarted: nil)
            }
            return executor.calls.current
        }
        let count = try await runBatch(ledger, run)
        XCTAssertEqual(count, 1)
        let record = try await tasks.journal.value(run)
        XCTAssertEqual(record.transactions.map(\.name), [Tools.run])
        await tasks.finish(run, status: .completed)
    }

    func testWireSchemas() throws {
        func check(_ value: Any) {
            if let dict = value as? [String:Any] {
                XCTAssertNil(dict["oneOf"])
                XCTAssertNil(dict["anyOf"])
                if dict["enum"] != nil || dict["pattern"] != nil { XCTAssertFalse((dict["description"] as? String ?? "").isEmpty) }
                for child in dict.values { check(child) }
            } else if let array = value as? [Any] { array.forEach(check) }
            else if let number = value as? NSNumber { XCTAssertNotEqual(CFGetTypeID(number), CFBooleanGetTypeID()) }
        }
        for active in [false,true] {
            var tools = Tools.declarations
            tools[2] = Tools.runDeclaration(active: active)
            let bridge = try DesktopProviderBridge.shared.declarations(json: DesktopAgentProvider.schemaJSON(tools))
            let wire = IOSGeminiPayloadBuilder.functionDeclarations(tools: bridge)
            XCTAssertEqual(wire.count, 3)
            check(wire)
            let schema = try Tools.object(tools[2].parametersJSON)
            XCTAssertEqual((schema["required"] as? [String])?.contains("steps"), !active)
        }
    }
}

extension DesktopMacUIV2Tests {
    private func demo(_ id: String = "1", pid: pid_t = 91, launch: TimeInterval = 1, width: CGFloat = 300) -> MacUIWindow {
        MacUIWindow(id: id, pid: pid, launched: Date(timeIntervalSince1970: launch), bundle: "demo", app: "Demo",
                    frame: CGRect(x: 0, y: 0, width: width, height: 200))
    }

    private func observation(_ run: UUID, _ labels: [String], window: MacUIWindow? = nil, trimmed: Bool = false,
                             front: pid_t = 91, rootPID: pid_t = 91) throws -> MacUIFrame {
        let target = window ?? demo()
        let root = MacAX.application(rootPID)
        var tree = MacUITree<MacAX>()
        tree.trimmed = trimmed
        for (index, label) in labels.enumerated() {
            let node = MacUINode(role: "AXButton", label: label, bounds: CGRect(x: 10 + index * 40, y: 10, width: 35, height: 30),
                                 actions: ["AXPress"])
            tree.rows.append(.init(ref: "e\(index + 1)", parent: nil, node: node, element: root))
        }
        return MacUIFrame(run: run, scope: try .init(#"{"window_id":"1","image":false}"#), windows: [target],
                          window: target, display: nil, layout: [:], region: target.frame, tree: tree, root: root,
                          focus: nil, frontPID: front)
    }

    func testR16ThroughR28ExhaustsOnSecondAndStopsThirdAcrossRewordingAndObservation() async throws {
        for trimmed in [false, true] {
            let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
            var attempts = 0
            for index in 16...28 {
                if service.guardStopped { break }
                let labels = trimmed ? ["Go now"] : ["Go", "Go"]
                service.beginCall(Tools.snapshot)
                try service.publish(observation(service.run, labels, trimmed: trimmed), after: nil)
                _ = try service.receipt("observed")
                let previous = service.frame?.id
                let flow = try DesktopMacUIFlow("""
                    {"goal":"try \(index)","bundle_id":"demo","steps":[{"action":"click","target":{"label":"Go"}}],
                     "completion":{"kind":"visible","label":"Done"}}
                    """, active: false)
                service.beginCall(Tools.run)
                service.call.bind(flow)
                service.call.expected = demo()
                let current = try observation(service.run, labels, trimmed: trimmed)
                try service.publish(current, after: nil)
                attempts += 1
                do {
                    _ = try await service.runSteps(flow, initialWindow: demo(), scope: current.scope,
                        active: false, generation: nil, start: .now) { _, _ in XCTFail("unexpected write") }
                    XCTFail("expected handback")
                } catch {
                    let outcome = await DesktopAgentExecutor.macHandback(service, error: error, previous: previous)
                    guard case .replanRequired = outcome else { return XCTFail("batch must be cut") }
                    let fields = try Tools.object(service.lastReceipt)
                    XCTAssertEqual(fields["code"] as? String, "target_changed")
                    XCTAssertEqual(fields["stage"] as? String, "locate")
                    XCTAssertEqual(fields["reason"] as? String, trimmed ? "tree_incomplete" : "ambiguous")
                    XCTAssertEqual(fields["dispatched_steps"] as? Int, 0)
                    XCTAssertEqual(fields["failed_step_index"] as? Int, 0)
                    XCTAssertNotNil(fields["message"])
                    XCTAssertEqual(fields["strategy_exhausted"] as? Bool, index == 16 ? nil : true)
                    XCTAssertEqual(service.guardStopped, index == 18)
                    XCTAssertNil(fields["nearby_controls"])
                    let live = try XCTUnwrap(service.liveOutput())
                    let hints = try Tools.object(live.envelope)["nearby_controls"] as? [[String:String]]
                    XCTAssertEqual(hints?.first?["label"], labels.first)
                }
            }
            XCTAssertEqual(attempts, 3)
            XCTAssertTrue(service.shouldStopAfterReplan)
            service.hasPending = { true }
            XCTAssertFalse(service.shouldStopAfterReplan)
            service.didDrainSteer()
            XCTAssertFalse(service.guardStopped)
            XCTAssertTrue(service.failures.isEmpty)
            XCTAssertEqual(service.metrics.totalSteps, 0)
            XCTAssertFalse(DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true }).guardStopped)
        }
    }

    func testDeclaredStepsRebindAfterResizeAndPreserveDispatchOnLaterFailure() async throws {
        for missing in [false, true] {
            let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
            service.canPerform = { _ in true }
            let flow = try DesktopMacUIFlow("""
                {"goal":"demo","bundle_id":"demo","steps":[{"action":"invoke_menu","menu_path":["File","Preview"]},
                {"action":"hotkey","key":"f1"},{"action":"click","target":{"label":"Go"}}],
                "completion":{"kind":"visible","label":"Done"}}
                """, active: false)
            let initial = try observation(service.run, ["Go"])
            try service.publish(initial, after: nil)
            service.beginCall(Tools.run)
            service.call.bind(flow)
            service.call.expected = demo()
            var actions = [String]()
            do {
                let result = try await service.runSteps(flow, initialWindow: demo(), scope: initial.scope,
                    active: false, generation: nil, start: .now) { plan, generation in
                    XCTAssertNil(generation)
                    XCTAssertEqual(plan.request.snapshotID, service.frame?.id)
                    actions.append(plan.request.action.rawValue)
                    if actions.count > 1 { XCTAssertEqual(plan.window.frame.width, 400) }
                    if actions.count == 3 { XCTAssertEqual(plan.request.target, .ref("e2")) }
                    service.recordDispatch(actions.count == 1 ? "menu" : "cg", elapsed: 1)
                    let labels = actions.count == 3 ? ["Done"] : ["Preview", missing ? "Other" : "Go"]
                    try service.publish(observation(service.run, labels, window: demo(width: 400)), after: service.frame)
                    service.call.awaitingVerification = false
                }
                XCTAssertFalse(missing)
                XCTAssertEqual(try Tools.object(result)["verification"] as? String, "verified")
            } catch {
                guard missing else { throw error }
                _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: nil)
                let fields = try Tools.object(service.lastReceipt)
                XCTAssertEqual(fields["effect"] as? String, "dispatched")
                XCTAssertEqual(fields["reason"] as? String, "missing")
                XCTAssertEqual(fields["failed_step_index"] as? Int, 2)
                XCTAssertEqual(fields["dispatched_steps"] as? Int, 2)
            }
            XCTAssertEqual(actions, missing ? ["invoke_menu", "hotkey"] : ["invoke_menu", "hotkey", "click"])
            XCTAssertEqual(service.metrics.runCalls, 1)
            XCTAssertEqual(service.metrics.localDeterministicSteps, actions.count)
            XCTAssertEqual(service.metrics.decisionRequests, 0)
            XCTAssertEqual(service.metrics.llmTurns, 0)
        }
    }

    func testLaunchBindsOnlyFirstStableWindowOfReturnedProcess() throws {
        var launch = MacUILaunch(pid: 91, bundle: "demo", launched: demo().launched, initialFront: 92)
        let root = MacAX.application(91)
        XCTAssertNil(try launch.candidate([], front: 92, launcherExited: false))
        XCTAssertNil(try launch.candidate([], front: 91, launcherExited: false))
        XCTAssertEqual(try launch.candidate([demo(), demo("2")], front: 91, launcherExited: false), demo())
        XCTAssertNil(try launch.ready(root: root, elapsed: 650))
        XCTAssertThrowsError(try launch.candidate([demo("2")], front: 91, launcherExited: false))
        XCTAssertEqual(try launch.candidate([demo(), demo("2")], front: 91, launcherExited: false), demo())
        XCTAssertThrowsError(try launch.candidate([demo("2"), demo()], front: 91, launcherExited: false))
        XCTAssertThrowsError(try launch.candidate([demo(launch: 2)], front: 91, launcherExited: false))
        XCTAssertThrowsError(try launch.candidate([demo()], front: 92, launcherExited: false))
        XCTAssertEqual(try launch.ready(root: root, elapsed: 770), demo())
        XCTAssertThrowsError(try launch.ready(root: root, elapsed: 3500))

        var stub = MacUILaunch(pid: 90, bundle: "demo", launched: nil, initialFront: 92)
        XCTAssertThrowsError(try stub.candidate([demo()], front: 91, launcherExited: false))
        XCTAssertNil(try stub.candidate([demo()], front: 92, launcherExited: true))
        let twoProcesses = [demo(), demo("2", pid: 93)]
        XCTAssertThrowsError(try stub.candidate(twoProcesses, front: 91, launcherExited: true))
        XCTAssertEqual(try stub.candidate([demo(), demo("2")], front: 91, launcherExited: true), demo())
        XCTAssertThrowsError(try stub.candidate(twoProcesses, front: 91, launcherExited: true))
        XCTAssertNil(try stub.ready(root: nil, elapsed: 1600))
        XCTAssertNil(try stub.ready(root: root, elapsed: 2350))
        XCTAssertNil(try stub.ready(root: root, elapsed: 2469))
        XCTAssertEqual(try stub.ready(root: root, elapsed: 2470), demo())
        XCTAssertThrowsError(try stub.candidate([demo(pid: 92)], front: 92, launcherExited: true))
    }

    func testResizeIgnoresSystemOverlayButNotSheetsOrNormalWindows() {
        let resized = demo(width: 400)
        var menuBar = demo("3", pid: 92)
        menuBar.layer = 24
        var sheet = demo("4")
        sheet.layer = 8
        XCTAssertTrue(resized.unobscuredAfterResize(in: [menuBar, resized]))
        XCTAssertFalse(resized.unobscuredAfterResize(in: [menuBar, sheet, resized]))
        XCTAssertFalse(resized.unobscuredAfterResize(in: [demo("5", pid: 93), resized]))
    }

    func testLaunchTakeoverBeforeFirstFramePreventsRedispatch() async throws {
        for escape in [true, false] {
            let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
            service.beginCall(Tools.act)
            let input = service.input
            input.keepMonitor(true)
            defer { input.keepMonitor(false) }
            let lease = try input.arm()
            try input.begin(lease)
            try input.commit(lease) {}
            service.recordDispatch("workspace", elapsed: 1)
            input.finish(lease)
            input.observe(0, tag: 0, pid: 0, escape: escape, dx: escape ? 0 : 49, dy: 0, time: 1)
            let launch = MacUILaunch(pid: 90, bundle: "demo", launched: nil, initialFront: 92)
            do {
                _ = try await service.waitForLaunch(launch)
                XCTFail("takeover must stop launch")
            } catch { XCTAssertEqual(error as? MacUIError, .user_yielded) }
            XCTAssertNil(service.frame)
            XCTAssertThrowsError(try input.arm())
            XCTAssertEqual(service.call.dispatched, 1)
        }
    }

    func testUnverifiedDispatchCannotPublishOrReplay() async throws {
        let run = UUID()
        let original = try observation(run, ["Original"])
        for unsafe in try [observation(run, ["private"], window: demo("2")),
                           observation(run, ["private"], window: demo(launch: 2)),
                           observation(run, ["private"], front: 92),
                           observation(run, ["private"], window: demo(width: 400), rootPID: 92)] {
            let service = DesktopMacUIService(run: run, supportsImages: true, authorized: { true })
            try service.publish(original, after: nil)
            service.beginCall(Tools.act)
            service.recordDispatch("cg", elapsed: 5)
            XCTAssertThrowsError(try service.publish(unsafe, after: original))
            let outcome = await DesktopAgentExecutor.macHandback(service, error: MacUIError.target_changed, previous: original.id)
            guard case .replanRequired = outcome else { return XCTFail("need a new observation") }
            let result = try Tools.object(service.lastReceipt)
            XCTAssertEqual(result["stage"] as? String, "post_verify")
            XCTAssertEqual(result["effect"] as? String, "dispatched")
            XCTAssertEqual(result["dispatched_steps"] as? Int, 1)
            XCTAssertEqual(service.metrics.totalSteps, 1)
            XCTAssertEqual(service.metrics.localDeterministicSteps, 0)
            XCTAssertNil(result["snapshot_id"])
            XCTAssertNil(service.frame)
            XCTAssertNil(try service.liveOutput())
            XCTAssertFalse(service.guardStopped)
            XCTAssertTrue((result["message"] as? String)?.contains("mac_ui_snapshot") == true)
            XCTAssertThrowsError(try service.prepare(Tools.json(["action":"hotkey", "key":"f", "snapshot_id":original.id]))) {
                XCTAssertEqual($0 as? MacUIError, .stale_snapshot)
            }
        }
    }

    func testSheetContentAndSecureInputFailClosed() async throws {
        let run = UUID()
        XCTAssertThrowsError(try Tools.Request(#"{"action":"hotkey","key":"p","snapshot_id":"f","expect_sheet":true}"#))
        let sheet = DesktopMacUIService(run: run, supportsImages: true, authorized: { true })
        try sheet.publish(observation(run, ["private"]), after: nil)
        sheet.beginCall(Tools.act)
        sheet.call.menuRequested = true
        sheet.recordDispatch("menu", elapsed: 1)
        _ = await DesktopAgentExecutor.macHandback(sheet, error: MacUILocationFailure.child_sheet_opened, previous: nil)
        let fields = try Tools.object(sheet.lastReceipt)
        XCTAssertEqual(fields["reason"] as? String, "child_sheet_opened")
        XCTAssertEqual(fields["stage"] as? String, "post_verify")
        XCTAssertEqual(fields["effect"] as? String, "dispatched")
        XCTAssertNil(fields["snapshot_id"])
        XCTAssertNil(try sheet.liveOutput())
        XCTAssertFalse(sheet.guardStopped)
        XCTAssertEqual(fields["dispatched_steps"] as? Int, 1)
        XCTAssertTrue((fields["message"] as? String)?.contains("禁止重放") == true)
        for attempt in 2...3 {
            sheet.beginCall(Tools.act)
            sheet.recordDispatch("menu", elapsed: 1)
            _ = await DesktopAgentExecutor.macHandback(sheet, error: MacUILocationFailure.child_sheet_opened, previous: nil)
            XCTAssertEqual(sheet.guardStopped, attempt == 3)
        }
        let original = sheet.lastReceipt
        _ = await DesktopAgentExecutor.executeMac(sheet, name: Tools.act, raw: "{}")
        XCTAssertEqual(sheet.lastReceipt, original)
        XCTAssertEqual(sheet.metrics.actCalls, 3)
        sheet.didDrainSteer()
        XCTAssertFalse(sheet.guardStopped)
        XCTAssertTrue(sheet.failures.isEmpty)
        sheet.beginCall(Tools.snapshot)
        sheet.call.expected = demo()
        let observed = await DesktopAgentExecutor.macHandback(sheet, error: MacUILocationFailure.child_sheet_opened, previous: nil)
        guard case .replanRequired = observed else { return XCTFail("sheet must cut the batch") }
        XCTAssertEqual(sheet.noProgress, 1)
        XCTAssertFalse(sheet.guardStopped)
        XCTAssertEqual(try Tools.object(sheet.lastReceipt)["effect"] as? String, "none")
        XCTAssertTrue(MacUIWindow.protectedBundle("com.apple.appkit.xpc.openAndSavePanelService"))
        for error in [MacUIError.secure_input, .consent_revoked, .cancelled, .ax_denied, .screen_denied, .post_denied] {
            let service = DesktopMacUIService(run: run, supportsImages: true, authorized: { true })
            service.beginCall(Tools.run)
            service.recordDispatch("ax", elapsed: 3)
            try service.publish(observation(run, ["private"]), after: nil)
            _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: nil)
            XCTAssertNil(service.frame)
            XCTAssertNil(try service.liveOutput())
            let permanent = error == .consent_revoked || error == .cancelled
            XCTAssertEqual(service.guardStopped, permanent)
            service.didDrainSteer()
            XCTAssertEqual(service.guardStopped, permanent)
        }
    }
}

extension DesktopMacUIV2Tests {
    func testHostStopCannotBeForgedByReceiptAndCutsRemainingBatch() async throws {
        final class Executor: IOSToolExecutor, DesktopToolGuardSource, Sendable {
            let stopAfterReplan: Bool
            let calls = JevCallCounter()
            init(_ stop: Bool) { stopAfterReplan = stop }
            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                _ = calls.next()
                return .replanRequired([UIMessagePart.Text(text: #"{"guardStopped":true,"status":"handback"}"#, metadata: nil)])
            }
        }
        @Sendable func checkBatch(_ stop: Bool) async throws {
            let host = Executor(stop)
            let batch = IOSAgentToolBatchExecutor(executors: [Tools.run: host, Tools.act: host], ledger: nil, ledgerRunId: nil)
            let tools = try [Tools.run, Tools.act].map { name in
                let message = try DesktopProviderBridge.shared.toolInvocation(callId: name, name: name, arguments: "{}")
                return try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
            }
            var loop = IOSToolLoopGuard()
            let result = await batch.executeBatch(tools, isUserInitiated: true, loopGuard: &loop, onToolExecutionStarted: nil)
            XCTAssertEqual(result.guardStopped, stop)
            XCTAssertEqual(result.outputs.count, 2)
            XCTAssertEqual(host.calls.current, 1)
            XCTAssertTrue((result.outputs.first?.1.first as? UIMessagePart.Text)?.text.contains("handback") == true)
        }
        try await checkBatch(false)
        try await checkBatch(true)
    }

    func testDecisionThresholdAndBoundedEvidenceReview() async throws {
        let decision = DesktopMacUIDecision(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        decision.controls = true
        decision.mode = .active
        try decision.saveKey("localTestKey")
        let run = UUID()
        let initial = try observation(run, ["A"])
        let goal = DesktopMacUIGoal(slots: [])
        let changed = try observation(run, ["B", "A"])
        XCTAssertTrue(changed.lines(prioritizing: ["e2"]).hasPrefix("e2 "))
        let choices = try goal.candidates(initial)
        XCTAssertTrue(choices["a1"]?.description.contains("AXButton \"A\"") == true)
        for (score, evidence, next, block, expected) in [
            (0.59, false, "a1", "none", 0), (0.59, true, "a1", "none", 1),
            (0.60, false, "a1", "none", 1), (0.60, true, "a9", "none", 0),
            (0.90, true, "a1", "login", 0), (0.90, true, "a1", "", 0)
        ] {
            let counter = JevCallCounter()
            let transport = JevStubTransport { _ in
                let confidence = counter.next() == 1 ? score : 0.60
                var answers: [String:Any] = [
                    "next":["type":"choice", "choice":next, "confidence":confidence],
                    "progress":["type":"choice", "choice":"advancing", "confidence":0.9]]
                if !block.isEmpty { answers["blocker"] = ["type":"choice", "choice":block, "confidence":0.9] }
                let data = try JSONSerialization.data(withJSONObject: ["model":"jev-latest","answers":answers])
                return (data, jevResponse(200))
            }
            func choose(_ frame: MacUIFrame) async throws -> SharedGUIDecisionLoopCore.Decision {
                try await decision.choose(goal: "go", lines: frame.lines,
                    candidates: goal.candidates(frame).mapValues { $0.description }, semantic: false, image: nil, transport: transport)
            }
            var call = MacUICall()
            var answer = try await choose(initial)
            if call.beginReview(answer, frame: initial) {
                XCTAssertFalse(call.beginReview(answer, frame: changed))
                let refresh = evidence ? changed : try observation(run, ["A"])
                if refresh.hasNewEvidence(comparedTo: initial) { answer = try await choose(refresh) }
            }
            XCTAssertEqual(answer.action == .select("a1") ? 1 : 0, expected)
            XCTAssertEqual(transport.calls, score == 0.59 && evidence ? 2 : 1)
        }
        XCTAssertFalse(try observation(run, ["B"], window: demo("2")).hasNewEvidence(comparedTo: initial))
        XCTAssertFalse(try observation(run, ["B"], trimmed: true).hasNewEvidence(comparedTo: initial))
    }

    func testLedgerOnlyArchivesCountersAndBoundedCategories() throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        service.beginMainRequest()
        service.finishMainRequest()
        service.finishMainRequest()
        service.beginMainRequest()
        service.finishMainRequest()
        service.beginCall(Tools.run)
        service.call.stage = .locate
        service.call.reason = "ambiguous"
        service.call.route = IOSJevAPIStyle.systemone.rawValue
        service.call.confidence = "below_060"
        service.call.candidates = 3
        var fields = try Tools.object(service.receipt("handback", error: .target_changed))
        fields["title"] = "private"
        fields["via"] = "private"
        fields["mask_coverage"] = "private"
        fields["message"] = "private"
        fields["same_frame"] = "private"
        fields["text"] = "private"
        fields["key"] = "private"
        fields["image"] = "private"
        func archived(_ fields: Tools.Object) throws -> Tools.Object {
            let payload = IosToolOutputJsonBridge.shared.encode(parts: [UIMessagePart.Text(text: try Tools.json(fields), metadata: nil)])
            let safe = try XCTUnwrap(DesktopEngineLedger.receipt(Tools.run, payload))
            XCTAssertFalse(safe.contains("private"))
            let result = try IosToolOutputJsonBridge.shared.decode(json: safe)
            return try Tools.object(XCTUnwrap((result.first as? UIMessagePart.Text)?.text))
        }
        let result = try archived(fields)
        XCTAssertEqual(result["stage"] as? String, "locate")
        XCTAssertEqual(result["reason"] as? String, "ambiguous")
        XCTAssertEqual(result["candidate_count"] as? Int, 3)
        XCTAssertEqual(result["confidence_band"] as? String, "below_060")
        XCTAssertEqual((result["metrics"] as? Tools.Object)?["llmTurns"] as? Int, 2)
        XCTAssertEqual(service.metrics.runCalls, 1)
        let old = try archived(["status":"handback", "code":"target_changed", "effect":"none"])
        XCTAssertEqual(old["code"] as? String, "target_changed")
        XCTAssertNil(old["stage"])
    }

    func testForensic38EventDifferences() throws {
        // Ordered transaction differences from the 00:45:54–00:49:48 trace. No inferred AX content.
        let rows: [(String, Bool, Int, [Int])] = [
            ("T",false,0,[0,0,0,0]), ("act",true,1,[51,111,0,126]), ("L",true,0,[19,0,478,0]),
            ("snapshot",true,0,[52,0,0,0]), ("act",true,1,[9,12,0,123]), ("snapshot",true,0,[29,0,0,0]),
            ("L",true,1,[33,24,237,128]), ("snapshot",true,0,[24,0,0,0]), ("act",false,1,[7,174,0,134]),
            ("snapshot",true,0,[65,0,0,0]), ("T",true,0,[28,0,0,0]), ("T",true,0,[26,0,0,0]),
            ("T",true,0,[18,0,0,0]), ("T",true,0,[16,0,0,0]), ("T",false,1,[31,11,0,370]),
            ("snapshot",true,0,[36,0,0,0]), ("T",true,0,[34,0,0,0]), ("T",true,0,[32,0,0,0]),
            ("T",true,0,[21,0,0,0]), ("T",true,0,[28,0,0,0]), ("T",true,0,[36,0,0,0]),
            ("T",true,0,[29,0,0,0]), ("T",false,1,[34,5,0,254]), ("snapshot",true,0,[27,0,0,0]),
            ("T",true,0,[18,0,0,0]), ("T",true,0,[29,0,0,0]), ("T",true,0,[21,0,0,0]),
            ("T",true,0,[27,0,0,0]), ("T",true,0,[34,0,0,0]), ("T",true,0,[23,0,0,0]),
            ("T",true,0,[25,0,0,0]), ("T",true,0,[29,0,0,0]), ("T",true,0,[28,0,0,0]),
            ("T",true,0,[27,0,0,0]), ("T",true,0,[31,0,0,0]), ("T",true,0,[16,0,0,0]),
            ("T",true,0,[24,0,0,0]), ("T",false,0,[1,0,0,0])
        ]
        let runs = rows.filter { ["T", "L"].contains($0.0) }
        XCTAssertEqual(rows.count, 38)
        XCTAssertEqual([runs.count, rows.filter { $0.0 == "act" }.count, rows.filter { $0.0 == "snapshot" }.count], [29,3,6])
        XCTAssertEqual(rows.map { $0.2 }.reduce(0,+), 6)
        XCTAssertEqual(runs.filter { $0.2 == 0 }.count, 26)
        XCTAssertEqual(runs.filter { $0.0 == "T" }.count, 27)
        XCTAssertEqual(runs.filter { $0.0 == "L" }.count, 2)
        XCTAssertEqual(runs.filter { $0.0 == "T" && $0.1 && $0.2 == 0 }.count, 23)
        let buckets = (0..<4).map { i in rows.map { $0.3[i] }.reduce(0,+) }
        XCTAssertEqual(buckets, [1018,337,715,1135])
        XCTAssertEqual(buckets.reduce(0,+), 3205)
    }
}

extension DesktopMacUIV2Tests {
    func testPartialTreeAllowsPositiveMatchOnly() async throws {
        let flow = try DesktopMacUIFlow(#"{"goal":"test","bundle_id":"demo","steps":[{"action":"click","target":{"label":"发送"}}],"completion":{"kind":"absent","label":"Other"}}"#, active: false)
        for frame in try [sample(trimmed: true), sample(truncated: true)] {
            XCTAssertEqual(try Tools.Request(flow.steps[0].resolve(frame)).target, .ref("e1"))
            let absent = try await flow.completion.met(frame)
            XCTAssertFalse(absent)
        }
        XCTAssertThrowsError(try MacUILocationFailure.check(count: 1, incomplete: false, enabled: false)) {
            XCTAssertEqual($0 as? MacUILocationFailure, .disabled)
        }
    }

    func testFourUnproductivePathsStopButSecondFailureAllowsAlternative() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let current = try observation(service.run, ["Go"])
        try service.publish(current, after: nil)
        func plan(_ key: String, _ modifiers: [String] = []) throws -> Tools.Plan {
            let raw = try Tools.json(["action":"hotkey","snapshot_id":current.id,"key":key,"modifiers":modifiers])
            guard case .window(let action) = try service.prepare(raw) else { throw MacUIError.invalid_args }
            return action
        }
        for _ in 0..<2 {
            service.beginCall(Tools.act)
            try service.checkStrategy(plan("f", ["cmd"]), frame: current)
            await service.recordFailure(MacUIError.completion_unmet, code: .completion_unmet, previous: nil, partial: false)
        }
        XCTAssertTrue(service.call.strategyExhausted)
        XCTAssertFalse(service.guardStopped)
        service.beginCall(Tools.act)
        XCTAssertNoThrow(try service.checkStrategy(plan("f2"), frame: current))
        XCTAssertNoThrow(try service.checkStrategy(plan("f", ["cmd", "shift"]), frame: current))
        XCTAssertEqual(try plan("f", ["cmd", "shift"]).semanticKey, try plan("f", ["shift", "cmd"]).semanticKey)
        await service.recordFailure(MacUIError.wait_timeout, code: .wait_timeout, previous: nil, partial: false)
        XCTAssertFalse(service.guardStopped)
        service.beginCall(Tools.act)
        await service.recordFailure(MacUIError.decision_unavailable, code: .decision_unavailable, previous: nil, partial: false)
        XCTAssertTrue(service.shouldStopAfterReplan)
        XCTAssertThrowsError(try service.checkStrategy(plan("f", ["cmd"]), frame: current))
    }

    func testAXRoundingAndSemanticReferenceAndFocus() throws {
        let old = MacUINode(role: "AXButton", label: "Go", bounds: demo().frame)
        var now = old
        now.focused = true
        now.selected = true
        now.bounds = demo().frame.offsetBy(dx: 0.5, dy: 2)
        XCTAssertTrue(now.stillMatches(old, at: CGPoint(x: 50, y: 50)))
        XCTAssertFalse(now.stillMatches(old, at: .zero))
        now.bounds = demo().frame.offsetBy(dx: 2.01, dy: 0)
        XCTAssertFalse(now.stillMatches(old, at: nil))
        now.bounds = old.bounds
        now.label = "Other"
        XCTAssertFalse(now.stillMatches(old, at: nil))
        now = old
        now.secure = true
        XCTAssertFalse(now.stillMatches(old, at: nil))
        let cmd = try Tools.Request(#"{"action":"hotkey","key":"2","modifiers":["cmd"],"snapshot_id":"f"}"#)
        XCTAssertFalse(cmd.needsStableFocus(editable: false))
        let paste = try Tools.Request(#"{"action":"hotkey","key":"v","modifiers":["cmd"],"snapshot_id":"f"}"#)
        XCTAssertTrue(paste.needsStableFocus(editable: true))
        let submit = try Tools.Request(#"{"action":"hotkey","key":"return","snapshot_id":"f"}"#)
        XCTAssertTrue(submit.needsStableFocus(editable: true))
        XCTAssertFalse(submit.needsStableFocus(editable: false))
        let typing = try Tools.Request(#"{"action":"type","text":"draft","snapshot_id":"f"}"#)
        XCTAssertTrue(typing.needsStableFocus(editable: true))
    }

    func testRestoreAndImageReviewAreStrictlyScoped() throws {
        let local = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        local.canPerform = { _ in true }
        XCTAssertTrue(local.canRestore(demo(), windows: [demo()], front: getpid()))
        let windows = [demo(), demo("2")]
        XCTAssertTrue(local.canRestore(demo(), windows: windows, front: getpid()))
        XCTAssertFalse(local.canRestore(demo("2"), windows: windows, front: getpid()))
        local.call.windowID = "2"
        XCTAssertTrue(local.canRestore(demo("2"), windows: windows, front: getpid()))
        XCTAssertFalse(local.canRestore(demo("2"), windows: [demo()], front: getpid()))
        local.call.windowID = nil
        XCTAssertFalse(local.canRestore(demo(), windows: [demo()], front: 92))
        let remote = DesktopMacUIService(run: UUID(), supportsImages: false, verifyPeer: { true }, authorized: { true })
        remote.canPerform = { _ in true }
        XCTAssertFalse(remote.canRestore(demo(), windows: [demo()], front: getpid()))
        var call = MacUICall()
        XCTAssertFalse(try call.beginImageReview(frame: sample(), allowed: false))
        XCTAssertFalse(try call.beginImageReview(frame: sample(blocked: true), allowed: true))
        XCTAssertFalse(try call.beginImageReview(frame: sample(truncated: true), allowed: true))
        XCTAssertTrue(try call.beginImageReview(frame: sample(), allowed: true))
        XCTAssertFalse(try call.beginImageReview(frame: sample(), allowed: true))
        var sent = MacUICall()
        sent.imageSent = true
        XCTAssertFalse(try sent.beginImageReview(frame: sample(), allowed: true))
    }
}

extension DesktopMacUIV2Tests {
    func testPreWritePointConflictReportsPredicateWithUnchangedWindow() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let current = try observation(service.run, ["Go"])
        let target = demo()
        var overlay = demo("overlay", pid: 93)
        overlay.layer = 20
        try service.publish(current, after: nil)
        service.beginCall(Tools.act)
        service.call.compare(target, target, front: target.pid)
        do {
            _ = try await service.input.dispatch {
                try current.validateTarget([overlay, target], layout: [:], point: CGPoint(x: 25, y: 20))
                return "cg"
            }
            XCTFail("Unverified point must not pass")
        } catch {
            _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: current.id)
        }
        let fields = try Tools.object(service.lastReceipt)
        for key in ["same_process", "same_window", "same_frame", "frontmost"] {
            XCTAssertEqual(fields[key] as? Bool, true)
        }
        XCTAssertEqual(fields["code"] as? String, "target_changed")
        XCTAssertEqual(fields["reason"] as? String, "point_obscured")
        XCTAssertEqual(fields["failed_predicate"] as? String, "point_obscured")
        XCTAssertEqual(fields["dispatched_steps"] as? Int, 0)
    }

    func testEmptyWritesDoNotSpendWindowFailureBudget() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        XCTAssertNoThrow(try Tools.Observation("{}"))
        XCTAssertThrowsError(try service.prepare("{}"))
        for tool in [Tools.act, Tools.run] {
            _ = await DesktopAgentExecutor.executeMac(service, name: tool, raw: "{}")
            let fields = try Tools.object(service.lastReceipt)
            XCTAssertEqual(fields["code"] as? String, "invalid_args")
            XCTAssertEqual(fields["reason"] as? String, "arguments_missing")
            XCTAssertEqual(fields["schema_valid"] as? Bool, false)
            XCTAssertEqual(fields["dispatched_steps"] as? Int, 0)
        }
        XCTAssertEqual(service.noProgress, 0)
        XCTAssertTrue(service.failures.isEmpty)
    }
}

extension DesktopMacUIV2Tests {
    func testOffscreenHelpersAndFlowBindingAcrossSwitches() throws {
        let info: [[String:Any]] = (1...5).map { n in
            [kCGWindowOwnerPID as String: pid_t(91), kCGWindowNumber as String: UInt32(n),
             kCGWindowLayer as String: 0, kCGWindowIsOnscreen as String: n == 5,
             kCGWindowBounds as String: demo().frame.dictionaryRepresentation]
        }
        // Synthetic PIDs have no NSRunningApplication. Substitute the fixture's process metadata.
        let visible = MacUIWindow.visible(info).map { demo($0.id) }
        XCTAssertEqual(visible, [demo("5")])
        let target = demo("5")
        var launch = MacUILaunch(pid: 91, bundle: "demo", launched: target.launched, initialFront: 92)
        XCTAssertEqual(try launch.candidate(visible, front: 91, launcherExited: false), target)
        XCTAssertEqual(MacUIWindow.select(visible, id: nil, front: 91), target)
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let frame = try observation(service.run, ["Go"], window: target)
        try service.publish(frame, after: nil)
        let flow = try DesktopMacUIFlow(#"{"goal":"Go","bundle_id":"demo","steps":[{"action":"click","target":{"label":"Go"}}],"completion":{"kind":"visible","label":"Done"}}"#, active: false)
        XCTAssertEqual(try service.flowWindow(flow, windows: visible), target)
        XCTAssertNoThrow(try frame.validateTarget(visible, layout: [:]))
        let missingRef = try Tools.json(["action":"click", "snapshot_id":frame.id, "target":["ref":"e99"]])
        XCTAssertThrowsError(try service.prepare(missingRef)) { XCTAssertEqual($0 as? MacUITargetFailure, .target_ref_stale) }
        for (windows, failure): ([MacUIWindow], MacUITargetFailure) in [
            ([], .window_not_visible), ([demo("6"), target], .window_id_changed),
            ([demo("7")], .window_id_changed), ([demo("5", launch: 2)], .process_changed)
        ] {
            XCTAssertThrowsError(try service.flowWindow(flow, windows: windows)) { XCTAssertEqual($0 as? MacUITargetFailure, failure) }
            XCTAssertThrowsError(try frame.validateTarget(windows, layout: [:])) { XCTAssertEqual($0 as? MacUITargetFailure, failure) }
        }
        XCTAssertThrowsError(try frame.validateTarget([demo("5", width: 301)], layout: [:])) {
            XCTAssertEqual($0 as? MacUITargetFailure, .window_frame_changed)
        }
        try service.publish(observation(service.run, ["Other"], window: demo("6")), after: nil)
        XCTAssertEqual(try service.flowWindow(flow, windows: [demo("6"), target]), demo("6"))
    }

    func testOnlyVerifiedDirectPressResolvesForeignOverlay() throws {
        let frame = try observation(UUID(), ["Go"])
        let point = CGPoint(x: 25, y: 20)
        let button = try XCTUnwrap(frame.tree.rows.first?.element)
        var overlay = demo("2", pid: 93)
        overlay.layer = 20
        XCTAssertFalse(try frame.validateTarget([demo()], layout: [:], point: point, directPress: true))
        XCTAssertTrue(try frame.validateTarget([overlay, demo()], layout: [:], point: point, directPress: true))
        XCTAssertNoThrow(try button.requireDirectHit(at: point) { _ in button })
        XCTAssertThrowsError(try button.requireDirectHit(at: point) { _ in MacAX.application(93) })
        XCTAssertThrowsError(try button.requireDirectHit(at: point) { _ in nil })
        var sheet = demo("3")
        sheet.layer = 8
        for cover in [sheet, demo("4", pid: 93)] {
            XCTAssertThrowsError(try frame.validateTarget([overlay, cover, demo()], layout: [:], point: point, directPress: true))
        }
    }

    func testArgumentShapeSurvivesLedgerAndRedactedModelEcho() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let step = #"{"action":"type","text":"privateText","target":{"label":"privateLabel"}}"#
        let steps = Array(repeating: step, count: 5).joined(separator: ",")
        let raw = #"{"bundle_id":"invalid.nonrunning.test","goal":"privateGoal","steps":[\#(steps)],"completion":{"kind":"visible","label":"privateLabel"}}"#
        let message = try DesktopProviderBridge.shared.toolInvocation(callId: "run5", name: Tools.run, arguments: raw)
        let tool = try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
        _ = await DesktopAgentExecutor.executeMac(service, name: tool.toolName, raw: tool.input)
        let output = [UIMessagePart.Text(text: service.lastReceipt, metadata: nil)]
        let payload = IosToolOutputJsonBridge.shared.encode(parts: output)
        let safe = try XCTUnwrap(DesktopEngineLedger.receipt(Tools.run, payload))
        XCTAssertFalse(service.lastReceipt.contains("private") || safe.contains("private"))
        let decoded = try IosToolOutputJsonBridge.shared.decode(json: safe)
        let fields = try Tools.object(XCTUnwrap((decoded.first as? UIMessagePart.Text)?.text))
        XCTAssertEqual(fields["raw_arguments_present"] as? Bool, true)
        XCTAssertEqual((fields["argument_types"] as? [String:String])?["steps"], "array")
        XCTAssertEqual(fields["schema_valid"] as? Bool, true)
        XCTAssertEqual(fields["parsed_steps_count"] as? Int, 5)
        XCTAssertEqual(fields["normalized_steps_count"] as? Int, 5)
        XCTAssertEqual(fields["dispatched_steps"] as? Int, 0)
        XCTAssertEqual(fields["failed_predicate"] as? String, "window_not_visible")
        let batch = IOSAgentToolBatchExecutor(executors: [:], ledger: nil, ledgerRunId: nil)
        let turn = try XCTUnwrap(batch.applyToolOutputs([(tool, decoded)], to: [message]).first)
        let echo = try XCTUnwrap(DesktopEngineTranscript.history(turn, forModel: true).parts.first as? UIMessagePart.Tool)
        XCTAssertEqual(echo.toolCallId, "run5")
        XCTAssertEqual(echo.input, "{}")
        XCTAssertEqual(tool.input, raw)
        let invalid = #"{"privateKey":"privateValue","action":"type","text":"privateText"}"#
        service.beginRejectedAction(invalid)
        _ = await DesktopAgentExecutor.macHandback(service, error: MacUIError.invalid_args, previous: nil)
        XCTAssertFalse(service.lastReceipt.contains("private"))
        XCTAssertEqual(try Tools.object(service.lastReceipt)["argument_types"] as? [String:String], ["action":"string","text":"string"])
    }

    func testMalformedArgumentsNeverEchoRawPrefix() async throws {
        @Sendable func rejected() async throws -> String {
            let batch = IOSAgentToolBatchExecutor(executors: [:], ledger: nil, ledgerRunId: nil)
            let message = try DesktopProviderBridge.shared.toolInvocation(callId: "bad", name: Tools.act, arguments: "{}")
            let valid = try XCTUnwrap(batch.pendingToolCalls(in: message).first)
            let truncated = PromptTranscript.shared.doCopyTool(tool: valid, input: #"{"text":"privateText""#, output: [])
            var loop = IOSToolLoopGuard()
            let result = await batch.executeBatch([truncated], isUserInitiated: true, loopGuard: &loop, onToolExecutionStarted: nil)
            return try XCTUnwrap((result.outputs.first?.1.first as? UIMessagePart.Text)?.text)
        }
        let text = try await rejected()
        XCTAssertFalse(text.contains("privateText") || text.contains("raw_prefix"))
        XCTAssertEqual(try Tools.object(text)["reason"] as? String, "invalid_json")
    }
}

extension DesktopMacUIV2Tests {
    func testActChecksOptionalIdentityAgainstBoundSnapshot() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let window = MacUIWindow(id: "14818", pid: 91, launched: Date(timeIntervalSince1970: 1),
                                 bundle: "com.apple.calculator", app: "Calculator", frame: demo().frame)
        let frame = try observation(service.run, ["清除"], window: window)
        try service.publish(frame, after: nil)
        let click: Tools.Object = ["action":"click", "target":["ref":"e1"]]
        let hotkey: Tools.Object = ["action":"hotkey", "key":"6"]
        for action in [click, hotkey, hotkey.merging(["modifiers":[String]()]) { _, new in new }] {
            for binding in [[:], ["bundle_id":window.bundle], ["window_id":window.id],
                            ["bundle_id":window.bundle,"window_id":window.id]] {
                var args = action
                args["snapshot_id"] = frame.id
                for (key, value) in binding { args[key] = value }
                guard case .window(let plan) = try service.prepare(Tools.json(args)) else { return XCTFail() }
                XCTAssertEqual(plan.window, window)
            }
        }
        for field in ["bundle_id", "window_id"] {
            let raw = try Tools.json(["action":"hotkey", "key":"6", "snapshot_id":frame.id, field:"privateMismatch"])
            try service.publish(frame, after: nil)
            do {
                _ = try service.prepare(raw)
                XCTFail("Mismatched identity must not dispatch")
            } catch {
                service.beginRejectedAction(raw)
                _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: frame.id)
                let receipt = try Tools.object(service.lastReceipt)
                XCTAssertEqual(receipt["schema_valid"] as? Bool, true)
                XCTAssertEqual(receipt["code"] as? String, "target_changed")
                XCTAssertEqual(receipt["field"] as? String, field)
                XCTAssertEqual(receipt["dispatched_steps"] as? Int, 0)
                XCTAssertFalse(service.lastReceipt.contains("privateMismatch"))
            }
        }
    }

    func testActReportsOnlySafeArgumentPaths() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        for (raw, field, reason) in [
            (#"{"action":"click","bundle_id":"demo","target":{"ref":"e1"}}"#, "snapshot_id", "arguments_missing"),
            (#"{"action":"click","snapshot_id":"s","target":{"ref":"privateBad"}}"#, "target.ref", "invalid_args"),
            (#"{"action":"hotkey","snapshot_id":"s","key":"privateBad"}"#, "key", "invalid_args"),
            (#"{"action":"hotkey","snapshot_id":"s","key":"6","modifiers":["privateBad"]}"#, "modifiers", "invalid_args"),
            (#"{"action":"hotkey","snapshot_id":"s","key":"6","window_id":true}"#, "window_id", "invalid_args"),
            (#"{"action":"hotkey","snapshot_id":"s","key":"6","privateKey":true}"#, "arguments", "invalid_args")
        ] {
            do {
                _ = try service.prepare(raw)
                XCTFail("Unexpected action")
            } catch {
                service.beginRejectedAction(raw)
                _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: nil)
                let receipt = try Tools.object(service.lastReceipt)
                XCTAssertEqual(receipt["field"] as? String, field)
                XCTAssertEqual(receipt["reason"] as? String, reason)
                let payload = IosToolOutputJsonBridge.shared.encode(parts: [UIMessagePart.Text(text: service.lastReceipt, metadata: nil)])
                let safe = try XCTUnwrap(DesktopEngineLedger.receipt(Tools.act, payload))
                let parts = try IosToolOutputJsonBridge.shared.decode(json: safe)
                let stored = try Tools.object(XCTUnwrap((parts.first as? UIMessagePart.Text)?.text))
                XCTAssertEqual(stored["field"] as? String, field)
                XCTAssertFalse(safe.contains("private"))
                XCTAssertEqual(receipt["schema_valid"] as? Bool, false)
                XCTAssertEqual(receipt["dispatched_steps"] as? Int, 0)
                XCTAssertFalse(service.lastReceipt.contains("private"))
            }
        }
    }

    func testFiveSameWindowStepsRecheckEachFrameWithoutReplaying() async throws {
        let labels = ["AC", "6", "×", "7", "="]
        let raw = try Tools.json(["goal":"compute", "bundle_id":"demo",
            "steps":labels.map { ["action":"click", "target":["label":$0]] as Tools.Object },
            "completion":["kind":"visible","label":"42"]])
        let flow = try DesktopMacUIFlow(raw, active: false)
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        service.canPerform = { _ in true }
        var overlay = demo("overlay", pid: 93)
        overlay.layer = 20
        let first = try observation(service.run, labels + ["编辑字段"])
        try service.publish(first, after: nil)
        service.beginCall(Tools.run)
        service.call.bind(flow)
        var snapshots = Set<String>()
        let result = try await service.runSteps(flow, initialWindow: demo(), scope: first.scope,
            active: false, generation: nil, start: .now) { plan, _ in
            let frame = try XCTUnwrap(service.frame)
            XCTAssertEqual(plan.request.snapshotID, frame.id)
            XCTAssertTrue(snapshots.insert(frame.id).inserted)
            XCTAssertEqual(plan.node?.label, labels[snapshots.count - 1])
            XCTAssertTrue(try frame.validateTarget([overlay, demo()], layout: [:], point: plan.point, directPress: true))
            let element = try XCTUnwrap(frame.tree.rows.first { $0.node == plan.node }?.element)
            try element.requireDirectHit(at: plan.point) { _ in element }
            service.recordDispatch("ax", elapsed: 1)
            let display = ["全部清除", "编辑字段", "编辑字段", "编辑字段", "42"][snapshots.count - 1]
            try service.publish(observation(service.run, labels + [display]), after: frame)
            service.call.awaitingVerification = false
        }
        XCTAssertEqual(try Tools.object(result)["verification"] as? String, "verified")
        XCTAssertEqual(service.call.dispatched, 5)
        XCTAssertEqual(service.metrics.decisionRequests, 0)
        let stale = try Tools.json(["snapshot_id":first.id,"action":"click","target":["ref":"e1"]])
        XCTAssertThrowsError(try service.prepare(stale)) { XCTAssertEqual($0 as? MacUIError, .stale_snapshot) }
        service.beginRejectedAction(stale)
        _ = await DesktopAgentExecutor.macHandback(service, error: MacUIError.stale_snapshot, previous: service.frame?.id)
        XCTAssertEqual(try Tools.object(service.lastReceipt)["reason"] as? String, "snapshot_expired")
    }

    func testFourFieldHotkeyUsesLatestFrameAndSeparatesSnapshotMiss() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let window = MacUIWindow(id: "14818", pid: 91, launched: Date(timeIntervalSince1970: 1),
                                 bundle: "com.apple.calculator", app: "Calculator", frame: demo().frame)
        let frame = try observation(service.run, ["6"], window: window)
        let raw = #"{"action":"hotkey","bundle_id":"com.apple.calculator","key":"6","snapshot_id":"\#(frame.id)"}"#
        for replacement in [nil, try observation(service.run, ["7"], window: window)] {
            if let replacement { try service.publish(replacement, after: nil) }
            do {
                _ = try service.prepare(raw)
                XCTFail("Missing or replaced frame must fail")
            } catch {
                service.beginRejectedAction(raw)
                _ = await DesktopAgentExecutor.macHandback(service, error: error, previous: service.frame?.id)
                let receipt = try Tools.object(service.lastReceipt)
                XCTAssertEqual(receipt["schema_valid"] as? Bool, true)
                XCTAssertEqual(receipt["code"] as? String, "stale_snapshot")
                XCTAssertEqual(receipt["reason"] as? String, "snapshot_expired")
                XCTAssertEqual(receipt["dispatched_steps"] as? Int, 0)
                XCTAssertNil(service.frame)
            }
        }
        try service.publish(frame, after: nil)
        guard case .window(let plan) = try service.prepare(raw) else { return XCTFail() }
        XCTAssertEqual(plan.request.key, "6")
        XCTAssertTrue(plan.request.modifiers.isEmpty)
        XCTAssertEqual(plan.window, window)
    }

    func testWindowIDNormalizesStringsAndIntegersBeforeSelection() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let window = demo("14818")
        let frame = try observation(service.run, ["6"], window: window)
        try service.publish(frame, after: nil)
        func flow(_ id: Any) throws -> String {
            try Tools.json(["goal":"test","bundle_id":"demo","window_id":id,
                            "steps":[["action":"hotkey","key":"6"]],"completion":["kind":"visible","label":"Done"]])
        }
        for id: Any in ["14818", 14818] {
            let action = try Tools.json(["action":"hotkey","key":"6","window_id":id,"snapshot_id":frame.id])
            guard case .window(let plan) = try service.prepare(action) else { return XCTFail() }
            XCTAssertEqual(plan.request.window, window.id)
            XCTAssertEqual(try Tools.Observation(Tools.json(["window_id":id])).id, window.id)
            let parsed = try DesktopMacUIFlow(flow(id), active: false)
            XCTAssertEqual(try service.flowWindow(parsed, windows: [window]), window)
        }
        for id: Any in [true, 1.5, -1, 0, 4294967296, "", NSNull()] {
            _ = await DesktopAgentExecutor.executeMac(service, name: Tools.run, raw: try flow(id))
            let receipt = try Tools.object(service.lastReceipt)
            XCTAssertEqual(receipt["stage"] as? String, "parse")
            XCTAssertEqual(receipt["field"] as? String, "window_id")
            XCTAssertEqual(receipt["dispatched_steps"] as? Int, 0)
            XCTAssertEqual(receipt["schema_valid"] as? Bool, false)
        }
    }

    func testRejectedArgumentsKeepObservationAndOriginalReceiptWithoutReplaying() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let frame = try observation(service.run, ["6"])
        service.beginCall(Tools.snapshot)
        try service.publish(frame, after: nil)
        _ = try service.receipt("observed")
        for name in [Tools.act, Tools.run] {
            _ = await DesktopAgentExecutor.executeMac(service, name: name, raw: "{}")
            let receipt = try Tools.object(service.lastReceipt)
            XCTAssertEqual(receipt["fresh_observation_available"] as? Bool, true)
            XCTAssertEqual(receipt["snapshot_id"] as? String, frame.id)
            XCTAssertEqual(receipt["dispatched_steps"] as? Int, 0)
            let live = try XCTUnwrap(service.liveOutput())
            XCTAssertEqual(try Tools.object(live.envelope)["status"] as? String, "observed")
            XCTAssertTrue(live.lines.contains("6"))
            let action = try Tools.json(["action":"click","target":["ref":"e1"],"snapshot_id":frame.id])
            XCTAssertNoThrow(try service.prepare(action))
        }
        service.beginCall(Tools.act)
        service.recordDispatch("ax", elapsed: 1)
        _ = await DesktopAgentExecutor.macHandback(service, error: MacUIError.invalid_args, previous: frame.id)
        XCTAssertNil(service.frame)
        XCTAssertNil(try service.liveOutput())
        XCTAssertEqual(try Tools.object(service.lastReceipt)["fresh_observation_available"] as? Bool, false)
    }
}

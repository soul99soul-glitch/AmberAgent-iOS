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

    func testFlowBindingCompletionAndSlots() async throws {
        let f = try sample()
        let flow = try DesktopMacUIFlow(#"{"goal":"test","bundle_id":"demo","steps":[{"action":"click","target":{"label":"发送","role":"button"}}],"completion":{"kind":"selected","label":"发送"}}"#, active: false)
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

    func testOneDecisionRequestAndMissingRequiredAnswer() async throws {
        let d = DesktopMacUIDecision(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        d.mode = .active
        d.controls = true
        try d.saveKey("localTestKey")
        for complete in [true,false] {
            let transport = JevStubTransport { _ in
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

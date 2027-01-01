import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopMacUITests: XCTestCase {
    typealias Tools = DesktopMacUITools

    func testObservationSchemaGeometryAndOwnership() throws {
        let observation = try Tools.Observation("{}")
        XCTAssertFalse(observation.image || observation.display)
        XCTAssertThrowsError(try Tools.Observation(#"{"image":1}"#))
        XCTAssertThrowsError(try Tools.Observation(#"{"scope":"display","window_id":"w1"}"#))
        let names = Set(DesktopToolRegistry.declarations.map(\.name))
        XCTAssertTrue(names.isSuperset(of: [Tools.snapshot, Tools.act]))
        for tool in Tools.declarations {
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8)))
        }
        XCTAssertTrue(DesktopTaintGuard.isUntrustedSource(toolName: Tools.snapshot))
        let rect = CGRect(x: -1440, y: 90, width: 1200, height: 800)
        for (width, height) in [(1200.0,800.0),(2400,1600),(1500,1000)] {
            let normalized = try Tools.Target(["space":"norm", "x":(width / 4) / width, "y":(height / 2) / height])
            let logical = try Tools.Target(["space":"pt","x":300,"y":400])
            XCTAssertEqual(try normalized.point(in: rect), CGPoint(x: -1140, y: 490))
            XCTAssertEqual(try logical.point(in: rect), try normalized.point(in: rect))
        }
        XCTAssertThrowsError(try Tools.Target(["space":"pt","x":1200,"y":0]).point(in: rect))
        XCTAssertThrowsError(try Tools.Target(["space":"norm","x":1,"y":0]))
        XCTAssertThrowsError(try Tools.Target(["ref":"e1","x":1]))
        let window = MacUIWindow(id: "w", pid: 42, launched: nil, bundle: "app.example", app: "App", frame: rect)
        let frame = MacUIFrame(run: UUID(), scope: observation, windows: [window], window: window, display: nil,
                               layout: [:], region: rect, tree: .init(), root: nil, focus: nil)
        XCTAssertThrowsError(try frame.validate(runID: UUID(), snapshot: frame.id))
        let moved = MacUIWindow(id: "w", pid: 42, launched: nil, bundle: "app.example", app: "App", frame: rect.offsetBy(dx: 1, dy: 1))
        XCTAssertThrowsError(try frame.validateTarget([moved], layout: [:]))
        XCTAssertThrowsError(try frame.validateTarget([moved, window], layout: [:], point: CGPoint(x:-1140,y:490)))
    }

    func testTreeSkipsLayoutDuplicatesAndSecrets() {
        let region = CGRect(x:0,y:0,width:100,height:100)
        let tree = MacUITree<Int>.read(root: 0, region: region, inspect: { i in
            MacUINode(role: "AXGroup", label: i == 1 ? "" : "\(i)", bounds: region, hidden: i == 3, secure: i == 4)
        }, children: { [0:[1,2,3,4],1:[2],2:[5],3:[6],4:[7]][$0] ?? [] })
        XCTAssertEqual(tree.rows.map(\.element), [2,5])
        XCTAssertEqual(tree.rows.last?.parent, "e1")
        XCTAssertEqual(tree.masks, [region])
        let deep = MacUITree<Int>.read(root: 0, region: region, inspect: { _ in MacUINode(role:"AXGroup") }, children: { [$0+1] })
        XCTAssertTrue(deep.truncated)
    }
}

extension DesktopMacUITests {
    func testEscapeAndMotionReleaseOnceAndLatch() throws {
        for escape in [true, false] {
            let input = DesktopMacUIInput()
            let id = try input.arm()
            defer { input.finish(id) }
            XCTAssertThrowsError(try DesktopMacUIInput().arm())
            try input.begin(id)
            var events: [Int] = []
            try input.commit(id, down: 1, release: { events.append(-1) }) { events.append(1) }
            try input.commit(id, down: 2, release: { events.append(-2) }) { events.append(2) }
            input.observe(id, tag: id, pid: Int64(getpid()), escape: true, dx: 100, dy: 0, time: 0)
            input.observe(id, tag: 0, pid: 0, escape: false, dx: 45, dy: 0, time: 1)
            input.observe(id, tag: 0, pid: 0, escape: false, dx: -24, dy: 0, time: 1.2)
            XCTAssertFalse(input.yielded)
            input.observe(id, tag: id, pid: 0, escape: escape, dx: escape ? 0 : -24, dy: 0, time: 1.32)
            XCTAssertTrue(input.yielded)
            XCTAssertThrowsError(try input.commit(id, up: 2) { events.append(3) })
            input.cancel(.cancelled)
            input.finish(id)
            XCTAssertEqual(events, [1,2,-2,-1])
            XCTAssertThrowsError(try input.arm()) { XCTAssertEqual($0 as? MacUIError, .user_yielded) }
        }
    }

    func testTapLossAndCancellationDontReleaseAlreadyLiftedKeys() throws {
        for reason in [MacUIError.monitor_unavailable, .cancelled] {
            let input = DesktopMacUIInput()
            let id = try input.arm()
            try input.begin(id)
            var released = [Int]()
            try input.commit(id, down: 1, release: { released.append(1) }) {}
            try input.commit(id, up: 1) { released.append(1) }
            try input.commit(id, down: 2, release: { released.append(2) }) {}
            input.cancel(reason)
            input.finish(id)
            XCTAssertEqual(released, [1,2])
            XCTAssertThrowsError(try input.check()) { XCTAssertEqual($0 as? MacUIError, reason) }
        }
    }

    func testHostRiskAndRedaction() throws {
        let window = MacUIWindow(id:"1",pid:43,launched:nil,bundle:"com.apple.TextEdit",app:"文本编辑",
                                 frame:CGRect(x:0,y:0,width:800,height:560))
        let draft = try Tools.Request(#"{"snapshot_id":"s1","action":"type","target":{"ref":"e1"},"text":"周五前更新草稿"}"#)
        let type = Tools.Plan(request:draft, window:window, node:MacUINode(role:"AXTextArea",editable:true),point:nil,end:nil)
        let send = try Tools.Request(#"{"snapshot_id":"s1","action":"hotkey","key":"return","modifiers":["cmd"]}"#)
        let key = Tools.Plan(request:send,window:window,node:nil,point:nil,end:nil)
        XCTAssertEqual(type.level,.l2)
        XCTAssertEqual(key.level,.l3)
        XCTAssertFalse(type.summary.contains(draft.text))
        XCTAssertFalse(DesktopToolRegistry.l2ReversibleWriteTools.contains(Tools.act))
        var policy = DesktopApprovalPolicy(autoApproveOrdinary: true, autoApproveHighRisk: true,
                                           allowedTools: DesktopToolRegistry.l2ReversibleWriteTools)
        policy.followsMacProfile = true
        XCTAssertTrue(policy.autoApproves(Tools.act, hostRisk: type.level))
        XCTAssertFalse(policy.autoApproves(Tools.act, hostRisk: key.level))
        XCTAssertFalse(policy.autoApproves(Tools.act))
        let card = DesktopToolApproval(id:"call",name:Tools.act,arguments:"{}",reason:type.summary,hostRisk:type.level,hostSummary:type.summary)
        XCTAssertEqual(card.metadata.riskLevel, .l2)
        XCTAssertNil(card.metadata.diffPreview)
        XCTAssertFalse(DesktopNotificationAction.approvalBody(card).contains(draft.text))
        XCTAssertThrowsError(try Tools.Request(#"{"snapshot_id":"s1","action":"type","text":"x","risk":"L2"}"#))
        XCTAssertThrowsError(try Tools.Request(#"{"snapshot_id":"s1","action":"scroll","target":{"ref":"e1"},"dy":true}"#))
        XCTAssertThrowsError(try Tools.Request(#"{"snapshot_id":"s1","action":"hotkey","key":"s","modifiers":["cmd","cmd"]}"#))
        XCTAssertThrowsError(try DesktopMacUIService.checkAccess(false))
    }

    func testApprovalNeedsExactPairedProofAndDenialNeedsNoBiometrics() async throws {
        let tasks = DesktopAgentTasks(directory: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let transport = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(tasks: tasks, transportProvider: { transport },
                                           deviceIdProvider: { "mac" }, verifyPeer: { $0 == "phone" })
        for approve in [true, false] {
            let run = try await tasks.begin(conversationID: UUID(), title: "操作", cancel: {})
            let card = DesktopToolApproval(id: "call", name: Tools.act, arguments:"{}", reason:"提交",
                                           hostRisk:.l3,hostSummary:"文本编辑 · 提交")
            try await tasks.requestApproval(runID: run, approval: card)
            XCTAssertFalse(tasks.canExtendApproval(try XCTUnwrap(bridge.waitingRun(for: DesktopCloudMacBridge.canonicalApprovalId(runID:run,toolCallId:"call")))))
            var decision = DesktopSSEApprovalResolvedPayload(runId: run.uuidString, ownerDeviceId: "mac",
                id: DesktopCloudMacBridge.canonicalApprovalId(runID: run, toolCallId: "call"),
                status:"approved",actorDeviceId:"phone",toolCallId:"call")
            var premature = decision
            premature.biometricVerified = true
            premature.trustedForeground = true
            let unreported = await bridge.applyCloudApprovalResolution(premature)
            XCTAssertFalse(unreported)
            bridge.reportApproval(try XCTUnwrap(tasks.records.first(where: { $0.id == run })))
            await bridge.reconcile()
            let reports = await transport.reportedApprovals
            XCTAssertEqual(reports.last?.detail, card.hostSummary)
            for variant in 0...7 {
                var bad = decision
                bad.trustedForeground = true; bad.biometricVerified = true
                switch variant {
                case 0: bad.biometricVerified = nil
                case 1: bad.trustedForeground = false
                case 2: bad.actorDeviceId = "mac"
                case 3: bad.actorDeviceId = "unpaired"
                case 4: bad.toolCallId = "other"
                case 5: bad.statusOnly = true
                case 6: bad.expiresAtMs = 1
                default: bad.runId = nil
                }
                let applied = await bridge.applyCloudApprovalResolution(bad)
                XCTAssertFalse(applied)
                XCTAssertNil(tasks.decision(runID:run,toolID:"call"))
            }
            if approve { decision.trustedForeground = true; decision.biometricVerified = true }
            else { decision.status = "denied" }
            let accepted = await bridge.applyCloudApprovalResolution(decision)
            XCTAssertTrue(accepted)
            XCTAssertEqual(tasks.decision(runID:run,toolID:"call"), approve)
            XCTAssertFalse(tasks.approvedMacUIHere(run, call: "call"))
            let service = DesktopMacUIService(run: run, supportsImages: false, authorized: { true })
            // A remote approval never disables the live handoff monitor.
            let lease = try service.input.arm()
            try service.input.begin(lease)
            service.input.observe(lease, tag: 0, pid: 0, escape: false, dx: 48, dy: 0, time: 1)
            service.input.finish(lease)
            XCTAssertThrowsError(try service.input.check())
            XCTAssertTrue(service.input.yielded)
            await tasks.finish(run,status:.completed)
        }
        bridge.stopBoardReporting()
    }

    func testLedgerNeverArchivesFrameAndReplaysOnlyIdenticalAction() async throws {
        let tasks = DesktopAgentTasks(directory:nil,defaults:UserDefaults(suiteName:UUID().uuidString)!)
        let run = try await tasks.begin(conversationID:UUID(),title:"操作",cancel:{})
        let ledger = DesktopEngineLedger(tasks:tasks,runID:run)
        let receipt = IosToolOutputJsonBridge.shared.encode(parts: [UIMessagePart.Text(text: #"{"status":"dispatched"}"#, metadata: nil)])
        for name in [Tools.snapshot,Tools.act] {
            let id = run.uuidString
            _ = await ledger.recordToolCallPrepared(runId:id,toolCallId:name,toolName:name,argsDigest:"a",effectClass:name == Tools.act ? .sideEffect : .pure)
            let started = await ledger.recordToolCallStarted(runId:id,toolCallId:name,toolName:name,argsDigest:"a",effectClass:name == Tools.act ? .sideEffect : .pure)
            XCTAssertTrue(started)
            let saved = await ledger.recordToolCallTerminal(runId:id,toolCallId:name,outcome:"completed",
                resultPayload:name == Tools.snapshot ? "sensitive-image-data" : receipt)
            XCTAssertTrue(saved)
        }
        let record = try await tasks.journal.value(run)
        XCTAssertNil(record.transactions.first?.resultPayload)
        let replay = try await tasks.journal.prepare(run,callID:Tools.act,name:Tools.act,argsDigest:"a",effect:"sideEffect")
        XCTAssertEqual(replay, .replay(try XCTUnwrap(receipt)))
        let changed = try await tasks.journal.prepare(run,callID:Tools.act,name:Tools.act,argsDigest:"b",effect:"sideEffect")
        guard case .blocked = changed else { return XCTFail("审批不可转移到新参数") }
        await tasks.finish(run,status:.completed)
    }
}

extension DesktopMacUITests {
    func testImageOnlySnapshotAndCanonicalHistory() throws {
        let bridge = DesktopProviderBridge.shared
        let tools = try bridge.declarations(json: DesktopAgentProvider.schemaJSON(Tools.declarations))
        XCTAssertEqual(Set(tools.map(\.name)), [Tools.snapshot, Tools.act, Tools.run])
        let region = CGRect(x:-1440,y:90,width:1200,height:800)
        let ctx = try XCTUnwrap(CGContext(data:nil, width:1500,height:1000,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let frame = MacUIFrame(run:UUID(), scope:try Tools.Observation(#"{"image":true,"scope":"display"}"#),
            windows:[],window:nil,display:3,layout:[3:region],region:region,tree:.init(),root:nil,focus:nil,
            image:try XCTUnwrap(ctx.makeImage()),scale:2)
        let (text, image) = try frame.output(front:nil,warnings:["ax_denied"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
        XCTAssertEqual((json["image"] as? [String:Any])?["width_px"] as? Int,1500)
        XCTAssertEqual(json["warnings"] as? [String],["ax_denied"])
        let invocation = try bridge.toolInvocation(callId:"shot",name:Tools.snapshot,arguments:"{}")
        let call = try XCTUnwrap(invocation.parts.first as? UIMessagePart.Tool)
        let result = PromptTranscript.shared.doCopyTool(tool:call,input:"{}",
            output:[UIMessagePart.Text(text:text,metadata:nil), UIMessagePart.Image(url:try XCTUnwrap(image),metadata:nil)])
        let raw = UIMessage(id:invocation.id, role:invocation.role, parts:[result], annotations:invocation.annotations,
                            createdAt:invocation.createdAt,finishedAt:nil,modelId:nil,usage:nil,translation:nil)
        let live = DesktopEngineTranscript.history(raw,keepingSnapshot:frame.id,forModel:true)
        XCTAssertEqual((live.parts.first as? UIMessagePart.Tool)?.output.count,2)
        let persisted = try bridge.projectMessages(messages:[DesktopEngineTranscript.history(raw)])
        XCTAssertFalse(persisted.contains("base64") || persisted.contains(frame.id))
        let action = try bridge.toolInvocation(callId:"write",name:Tools.act,arguments:#"{"text":"privateDraft"}"#)
        XCTAssertFalse(try bridge.projectMessages(messages:[DesktopEngineTranscript.history(action)]).contains("privateDraft"))
    }
}

extension DesktopMacUITests {
    func testPostedMouseDestinationAndLocalDecisionsDoNotStealControl() async throws {
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let run = try await tasks.begin(conversationID: UUID(), title: "控制", cancel: {})
        let service = DesktopMacUIService(run: run, supportsImages: false, authorized: { true })
        let input = service.input
        let id = try input.arm()
        try input.begin(id)
        try input.commit(id) {}
        input.observe(id, tag: id, pid: Int64(getpid()), escape: false, dx: -810, dy: 412, time: 0)
        try input.check()
        input.finish(id)
        input.observe(id, tag: 0, pid: 0, escape: false, dx: -810, dy: 412, time: 1)
        try input.check()
        for allow in [true, false] {
            let call = UUID().uuidString
            try await tasks.requestApproval(runID: run, approval: .init(id: call, name: Tools.act, arguments: "{}", reason: "操作", hostRisk: .l3))
            let applied = await tasks.decide(runID: run, toolID: call, allow: allow)?.value
            XCTAssertEqual(applied, true)
            XCTAssertEqual(tasks.approvedMacUIHere(run, call: call), allow)
            let position = CGPoint(x: allow ? 90 : 210, y: 50)
            input.observe(id, tag: 0, pid: 0, escape: false, dx: position.x, dy: position.y, time: 2)
            try input.check()
        }
        XCTAssertFalse(tasks.decidedMacUIHere(run, call: "unrelated"))
        let next = try input.arm()
        try input.begin(next)
        input.observe(next, tag: 0, pid: 0, escape: false, dx: -210, dy: -50, time: 3)
        input.finish(next)
        XCTAssertThrowsError(try input.check())
        XCTAssertTrue(input.yielded)
        await tasks.finish(run, status: .cancelled)
    }

    func testPartialDispatchStopsRealBatchAndCannotReplay() async throws {
        final class Interrupted: IOSToolExecutor {
            func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
                let input = DesktopMacUIInput()
                do {
                    let id = try input.arm()
                    defer { input.finish(id) }
                    try input.begin(id)
                    _ = try await input.dispatch {
                        try input.commit(id) {}
                        throw MacUIError.target_changed
                    }
                    return .failed("未发生中断")
                } catch {
                    return DesktopAgentExecutor.macUIFailure(error, yielded: input.yielded)
                }
            }
        }
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let run = try await tasks.begin(conversationID: UUID(), title: "控制", cancel: {})
        let ledger = DesktopEngineLedger(tasks: tasks, runID: run)
        let arguments = #"{"snapshot_id":"s","action":"hotkey","key":"return"}"#
        // Keep the non-Sendable KMP messages in the batch executor's isolation domain.
        @Sendable func execute(_ ledger: DesktopEngineLedger, run: UUID) async throws -> String? {
            let batch = IOSAgentToolBatchExecutor(executors: [Tools.act: Interrupted()], ledger: ledger, ledgerRunId: run.uuidString)
            let calls = try ["first", "second"].map { call in
                let message = try DesktopProviderBridge.shared.toolInvocation(callId: call, name: Tools.act, arguments: arguments)
                return try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
            }
            var loop = IOSToolLoopGuard()
            let result = await batch.executeBatch(calls, isUserInitiated: true, loopGuard: &loop, onToolExecutionStarted: nil)
            return result.toolOutcomeUnknown?.toolCallId
        }
        let stoppedCall = try await execute(ledger, run: run)
        XCTAssertEqual(stoppedCall, "first")
        let record = try await tasks.journal.value(run)
        XCTAssertEqual(record.transactions.map(\.state), ["outcome_unknown"])
        let repeated = try await tasks.journal.prepare(run, callID: "first", name: Tools.act,
                                                       argsDigest: chatInputDigest(for: arguments), effect: "sideEffect")
        guard case .blocked = repeated else { return XCTFail("不可重放部分投递") }
        guard case .outcomeUnknown = DesktopAgentExecutor.macUIFailure(MacUIError.outcome_unknown, yielded: false),
              case .filled(let stopped) = DesktopAgentExecutor.macUIFailure(MacUIError.outcome_unknown, yielded: true),
              stopped.contains("user_yielded"),
              case .filled = DesktopAgentExecutor.macUIFailure(MacUIError.target_changed, yielded: false)
        else { return XCTFail("未知结果、接管与投递前拒绝必须分开处理") }
        await tasks.finish(run, status: .outcomeUnknown)
    }

    func testDeliveryRevocationUsesControlError() async {
        let service = DesktopMacUIService(run: UUID(), supportsImages: true, verifyPeer: { false }, authorized: { true })
        do {
            try await service.checkModelDelivery()
            XCTFail("撤权后不可交付画面")
        } catch {
            XCTAssertTrue(error is CancellationError)
            XCTAssertEqual(service.deliveryFailure, .consent_revoked)
        }
    }

    func testOnlyMatchingCloudPollCanCloseExpiredOrCancelledApproval() async throws {
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let transport = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(tasks: tasks, transportProvider: { transport }, deviceIdProvider: { "mac" })
        for status in ["expired", "cancelled"] {
            let run = try await tasks.begin(conversationID: UUID(), title: "控制", cancel: {})
            let card = DesktopToolApproval(id: "call", name: Tools.act, arguments: "{}", reason: "操作", hostRisk: .l3)
            try await tasks.requestApproval(runID: run, approval: card)
            let id = DesktopCloudMacBridge.canonicalApprovalId(runID: run, toolCallId: card.id)
            let closed = DesktopSSEApprovalResolvedPayload(runId: run.uuidString, ownerDeviceId: "mac",
                id: id, status: status, toolCallId: card.id, statusOnly: true)
            let notReported = await bridge.consumeResolution(closed, fromPoll: true)
            XCTAssertEqual(notReported, .stale)
            bridge.reportApproval(try XCTUnwrap(bridge.waitingRun(for: id)))
            await bridge.reconcile()
            let echo = await bridge.consumeResolution(closed)
            XCTAssertEqual(echo, .stale)
            var wrong = closed
            wrong.runId = UUID().uuidString
            let mismatch = await bridge.consumeResolution(wrong, fromPoll: true)
            XCTAssertEqual(mismatch, .stale)
            await transport.setDecision(closed)
            await bridge.reconcile()
            XCTAssertEqual(tasks.decision(runID: run, toolID: card.id), false)
            XCTAssertNil(bridge.waitingRun(for: id))
            await tasks.finish(run, status: .cancelled)
        }
        bridge.stopBoardReporting()
    }
}

extension DesktopMacUITests {
    func testOnlyOldSuccessfulSnapshotCollapsesForModel() throws {
        let bridge = DesktopProviderBridge.shared
        let input = #"{"image":true}"#
        let message = try bridge.toolInvocation(callId: "shot", name: Tools.snapshot, arguments: input)
        let call = try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
        for text in ["此工具尚未暴露，请先通过tool_search发现后再调用。", "用户拒绝了这一次工具调用。",
                     #"{"ok":false,"snapshot_id":"old","code":"other"}"#, #"{"ok":true}"#,
                     #"{"ok":true,"snapshot_id":"old","nodes":["privateAX"]}"#] {
            let part = PromptTranscript.shared.doCopyTool(tool: call, input: input, output: [UIMessagePart.Text(text: text, metadata: nil)])
            let raw = UIMessage(id: message.id, role: message.role, parts: [part], annotations: message.annotations,
                                createdAt: message.createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)
            let live = DesktopEngineTranscript.history(raw, keepingSnapshot: "new", forModel: true)
            let tool = try XCTUnwrap(live.parts.first as? UIMessagePart.Tool)
            let old = text.contains("privateAX")
            XCTAssertEqual(tool.input, old ? "{}" : input)
            XCTAssertEqual((tool.output.first as? UIMessagePart.Text)?.text, old ? "窗口观察已结束" : text)
            let saved = try bridge.projectMessages(messages: [DesktopEngineTranscript.history(raw)])
            XCTAssertFalse(saved.contains("privateAX"))
        }
    }

    func testCUADiscoveryAndGeminiWireCoordinates() throws {
        let tools = try DesktopProviderBridge.shared.declarations(json: DesktopAgentProvider.schemaJSON(Tools.declarations))
        let catalog = try DesktopProviderBridge.shared.declarations(json: DesktopAgentProvider.schemaJSON(DesktopToolRegistry.declarations))
        for query in ["本机 CUA", "mac_ui", "桌面操作", "打开应用"] {
            let exposure = IosToolExposureBridge(tools: catalog)
            let payload = exposure.executeToolSearch(argumentsJson: try Tools.json(["query":query]))
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            let expanded = try XCTUnwrap(result["expanded_tools"] as? [String])
            XCTAssertTrue(Set(expanded).isSuperset(of: [Tools.snapshot, Tools.act]), query)
            XCTAssertTrue(Set(exposure.visibleTools().map(\.name)).isSuperset(of: [Tools.snapshot, Tools.act]))
        }
        let wire = IOSGeminiPayloadBuilder.functionDeclarations(tools: tools)
        typealias Object = [String: Any]
        func properties(_ name: String) throws -> Object {
            let row = try XCTUnwrap(wire.first { $0["name"] as? String == name })
            let params = try XCTUnwrap(row["parameters"] as? Object)
            return try XCTUnwrap(params["properties"] as? Object)
        }
        func assertHints(_ fields: Object, _ name: String, _ choices: [String]) throws {
            let description = try XCTUnwrap((fields[name] as? Object)?["description"] as? String)
            let words = Set(description.components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-").inverted))
            XCTAssertTrue(words.isSuperset(of: choices), "\(name): \(description)")
        }
        let snapshot = try properties(Tools.snapshot)
        try assertHints(snapshot, "scope", ["window", "display"])
        XCTAssertTrue(Set(snapshot.keys).isSuperset(of: ["image", "window_id", "display_id"]))
        let act = try properties(Tools.act)
        try assertHints(act, "action", ["click", "double_click", "right_click", "drag", "scroll", "type", "hotkey", "focus_app", "open_app"])
        try assertHints(act, "key", ["a-z", "0-9", "return", "tab", "space", "delete", "left", "right", "up", "down"])
        try assertHints(act, "modifiers", ["cmd", "shift", "ctrl", "option"])
        for key in ["target", "to"] {
            let obj = try XCTUnwrap(act[key] as? Object)
            let fields = try XCTUnwrap(obj["properties"] as? Object)
            XCTAssertEqual(Set(fields.keys), ["ref", "space", "x", "y"])
            try assertHints(fields, "space", ["pt", "norm"])
        }
        XCTAssertNotNil(act["app_name"])
        XCTAssertThrowsError(try Tools.Target(["ref":"e1", "x":0, "y":0, "space":"pt"]))
    }

    func testWindowOrderLaunchAndObservationFallback() throws {
        let box = CGRect(x: -720, y: 50, width: 600, height: 500)
        func window(_ id: String, _ bundle: String, _ pid: pid_t) -> MacUIWindow {
            MacUIWindow(id: id, pid: pid, launched: Date(), bundle: bundle, app: "App", frame: box)
        }
        let first = window("1","example",42), second = window("2","example",42)
        let windows = [window("0","app.amber.macos",getpid()), window("3","com.apple.SecurityAgent",43), first, second]
        XCTAssertEqual(MacUIWindow.select(windows, id: nil, front: getpid()), first)
        XCTAssertEqual(MacUIWindow.select(windows, id: nil, front: nil, bundle: "example"), first)
        XCTAssertEqual(MacUIWindow.select(windows, id: "2", front: nil, bundle: "example"), second)
        XCTAssertNil(MacUIWindow.select(windows, id: "3", front: getpid()))
        XCTAssertNil(MacUIWindow.select(windows, id: "4", front: nil, bundle: "example"))
        let obs = try Tools.Observation("{}")
        XCTAssertTrue(obs.wantsImage(empty: true, supported: true))
        XCTAssertFalse(obs.wantsImage(empty: false, supported: true))
        XCTAssertFalse(obs.wantsImage(empty: true, supported: false))
        XCTAssertFalse(try Tools.Observation(#"{"image":false}"#).wantsImage(empty: true, supported: true))
        let frame = MacUIFrame(run: UUID(), scope: obs, windows: [first, second], window: first, display: nil,
                               layout: [:], region: box, tree: .init(), root: nil, focus: nil)
        let output = try frame.output(front: nil, warnings: []).0
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual((json["windows"] as? [[String: Any]])?.first?["bounds_pt"] as? [Int], [-720,50,600,500])
        let open = try Tools.Request(#"{"action":"open_app","app_name":"小米办公 pro"}"#)
        XCTAssertEqual(DesktopMacUIService.appKey(try XCTUnwrap(open.appName)), "小米办公pro")
        XCTAssertNoThrow(try Tools.Request(#"{"action":"open_app","bundle_id":"example","snapshot_id":"s"}"#))
        for raw in [#"{"action":"open_app"}"#, #"{"action":"open_app","app_name":"a","bundle_id":"b"}"#,
                    #"{"action":"open_app","app_name":"/tmp/a.app"}"#, #"{"action":"focus_app","bundle_id":"example"}"#] {
            XCTAssertThrowsError(try Tools.Request(raw))
        }
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        XCTAssertThrowsError(try service.prepare(#"{"action":"open_app","bundle_id":"com.apple.SecurityAgent"}"#)) {
            XCTAssertEqual($0 as? MacUIError, .unsupported_action)
        }
    }

    func testIncompleteNodeIsNotEvidenceOfRedaction() {
        let window = MacUINode(role: "AXWindow")
        XCTAssertTrue(window.labelAttributes.isEmpty)
        XCTAssertEqual(MacAX.application(getpid()).attributes(window.labelAttributes)?.count, 0)
        let box = CGRect(x: 0, y: 0, width: 100, height: 40)
        func read(_ node: MacUINode) -> MacUITree<Int> {
            MacUITree.read(root: 0, region: box, inspect: {
                $0 == 1 ? node : MacUINode(role: "AXStaticText", label: "42")
            }, children: { $0 == 0 ? [1, 2] : [] })
        }
        for role in ["AXButton", ""] {
            let tree = read(MacUINode(role: role, incomplete: true))
            XCTAssertEqual(tree.rows.map(\.element), [2])
            XCTAssertTrue(tree.truncated)
            XCTAssertTrue(tree.masks.isEmpty)
            XCTAssertFalse(tree.blockImage)
        }
        var secure = MacUINode(role: "AXTextField", bounds: box, secure: true, incomplete: true)
        XCTAssertEqual(read(secure).masks, [box])
        secure.focused = true
        XCTAssertTrue(read(secure).blockImage)
        secure.focused = false
        secure.bounds = nil
        XCTAssertTrue(read(secure).blockImage)
    }

    func testDeepStaticAXValueIsReadOnlyForNonEditableNonSecureText() {
        let tree = MacUITree<Int>.read(root: 0, region: .zero, inspect: { i in
            var node = MacUINode(role: i == 15 ? "AXStaticText" : "AXGroup")
            node.readLabel { $0 == "AXValue" ? "静态文本" : "" }
            return node
        }, children: { $0 < 15 ? [$0+1] : [] })
        XCTAssertEqual(tree.rows.map(\.node.label), ["静态文本"])
        for var node in [MacUINode(role: "AXStaticText", secure: true), MacUINode(role: "AXStaticText", editable: true),
                         MacUINode(role: "AXTextField", editable: true)] {
            node.readLabel { key in
                XCTAssertNotEqual(key, "AXValue")
                return nil
            }
            XCTAssertTrue(node.label.isEmpty)
        }
    }

    func testObservationIgnoresMotionAndHandoffHasVisibleClosingTurn() async throws {
        let service = DesktopMacUIService(run: UUID(), supportsImages: false, authorized: { true })
        let input = service.input
        let id = try input.arm()
        input.finish(id)
        let own = MacUIWindow(id: "self", pid: getpid(), launched: nil, bundle: "app.amber.macos", app: "Amber", frame: .zero)
        do {
            _ = try await service.snapshot(Tools.Observation(#"{"window_id":"self"}"#), visibleWindows: {
                input.observe(id, tag: 0, pid: 0, escape: false, dx: 900, dy: 0, time: 1)
                return [own]
            })
            XCTFail("不可读取 Amber 自身")
        } catch { XCTAssertEqual(error as? MacUIError, .unsupported_action) }
        XCTAssertFalse(input.yielded)
        let lease = try input.arm()
        try input.begin(lease)
        input.observe(lease, tag: 0, pid: 0, escape: true, dx: 0, dy: 0, time: 2)
        input.finish(lease)
        try service.checkClosingTurn()
        XCTAssertThrowsError(try service.prepare(#"{"action":"open_app","app_name":"Test"}"#)) {
            XCTAssertEqual($0 as? MacUIError, .user_yielded)
        }
        XCTAssertThrowsError(try service.checkClosingTurn())
        let generation = DesktopGeneration()
        let sink = DesktopEngineTranscript(input: [], responseID: UUID(), generation: generation)
        let call = try DesktopProviderBridge.shared.toolInvocation(callId: "a", name: Tools.act, arguments: "{}")
        sink.update([call], yielded: true)
        guard case .transcript(let turns) = generation.drain().last else { return XCTFail("缺少暂停提示") }
        XCTAssertEqual(turns.last?.text, MacUIError.user_yielded.message)
        let closing = try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([
            DesktopMessage(role: .assistant, text: "你已接管，我就停在这里。")
        ]))
        sink.update(closing, yielded: true)
        guard case .transcript(let final) = generation.drain().last else { return XCTFail("缺少模型收尾") }
        XCTAssertEqual(final.map(\.text), ["你已接管，我就停在这里。"])
    }

    func testHandoffProviderFailureDoesNotExposeEngineMessage() throws {
        let generation = DesktopGeneration()
        let sink = DesktopEngineTranscript(input: [], responseID: UUID(), generation: generation)
        let failure = "[engine] provider error: internal detail"
        let messages = try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([
            DesktopMessage(role: .assistant, text: failure)
        ]))
        sink.update(messages, yielded: true, providerFailed: true)
        guard case .transcript(let turns) = generation.drain().last else { return XCTFail("缺少接管提示") }
        XCTAssertEqual(turns.map(\.text), [MacUIError.user_yielded.message])
        XCTAssertNil(turns.last?.canonicalJSON)
        sink.update(messages, providerFailed: true)
        guard case .transcript(let normal) = generation.drain().last else { return XCTFail("缺少普通错误") }
        XCTAssertEqual(normal.map(\.text), [failure])
    }

    func testAppLookupUsesRegionalNamesAndRunningBundleFilename() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appendingPathComponent("Opaque.app")
        let contents = app.appendingPathComponent("Contents")
        for (language, name) in [("zh-Hans", "办公"), ("zh_CN", "办公专业版")] {
            let resources = contents.appendingPathComponent("Resources/\(language).lproj")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(["CFBundleDisplayName": name])
                .write(to: resources.appendingPathComponent("InfoPlist.strings"))
        }
        try PropertyListEncoder().encode(["CFBundleIdentifier": "test.opaque", "CFBundlePackageType": "APPL"])
            .write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertTrue(DesktopMacUIService.matchesApplication(app, key: "办公"))
        XCTAssertTrue(DesktopMacUIService.matchesApplication(app, key: "办公专业版"))
        let finder = dir.appendingPathComponent("Finder.app")
        XCTAssertTrue(DesktopMacUIService.matchesApplication(finder, key: "finder", localizedName: "访达"))
        XCTAssertTrue(DesktopMacUIService.matchesApplication(finder, key: "访达", localizedName: "访达"))
        XCTAssertFalse(DesktopMacUIService.matchesApplication(finder, key: "find", localizedName: "访达"))
    }

    func testFullAutonomyAppliesOnlyToLocalMacActionsWithHostRisk() {
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let owner = UUID()
        tasks.trustProfile = .fullAutonomy
        let local = tasks.effectivePolicy(for: owner, policy: nil)
        let remote = tasks.delegatedPolicy(for: owner)
        for level in [DesktopToolRiskLevel.l2, .l3] {
            XCTAssertTrue(tasks.autoApproves(Tools.act, policy: local, hostRisk: level, localMacAction: true))
        }
        XCTAssertFalse(tasks.autoApproves(Tools.act, policy: local, localMacAction: true))
        XCTAssertFalse(tasks.autoApproves(Tools.act, policy: remote, hostRisk: .l3))
        XCTAssertFalse(tasks.autoApproves(Tools.act, policy: remote, hostRisk: .l3, localMacAction: true))
        let daily = DesktopApprovalPolicy(autoApproveOrdinary: true, autoApproveHighRisk: false)
        XCTAssertFalse(daily.autoApproves(Tools.act, hostRisk: .l3, localMacAction: true))
        XCTAssertTrue(daily.autoApproves(Tools.act, hostRisk: .l2, localMacAction: true))
        let cautious = DesktopApprovalPolicy(autoApproveOrdinary: false, autoApproveHighRisk: false)
        XCTAssertFalse(cautious.autoApproves(Tools.act, hostRisk: .l2, localMacAction: true))
    }
}

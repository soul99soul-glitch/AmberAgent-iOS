import XCTest
@preconcurrency import GatewayCore
@preconcurrency import GatewayTransport
@testable import AmberMac

/// The Amber end of phone requests. The daemon has already authenticated the phone; these are the app's own rules.
@MainActor final class DesktopGatewayControlTests: XCTestCase {
    private func make() async throws -> (DesktopGatewayControl, DesktopAgentTasks, DesktopGatewayReporter, GatewayPaths, UUID) {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("agc-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let paths = GatewayPaths(stateDir: dir)
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: "amber.control.\(UUID().uuidString)")!)
        await tasks.waitUntilLoaded()
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { true }, process: nil)
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: nil)
        let conversation = UUID()
        tasks.unattendedConversations[conversation] = "每日汇总"
        reporter.runStarted(runID: UUID(), conversationID: conversation, taskName: "每日汇总")
        return (control, tasks, reporter, paths, conversation)
    }

    private func sessionKey(_ paths: GatewayPaths) async -> String {
        let deadline = Date().addingTimeInterval(2)
        var key: String?
        while key == nil, deadline.timeIntervalSince(Date()) > 0 {
            Spool(dir: paths.spoolDir).drain { if $0.kind == .runStart { key = "amber:" + $0.sessionId } }
            if key == nil { try? await Task.sleep(for: .milliseconds(20)) }
        }
        return key ?? ""
    }

    private func waitingRun(_ tasks: DesktopAgentTasks, conversation: UUID, tool: String) async throws -> UUID {
        let id = try await tasks.begin(conversationID: conversation, title: "x", cancel: {})
        try await tasks.requestApproval(runID: id, approval: DesktopToolApproval(id: "call-1", name: tool, arguments: "{}", reason: ""))
        return id
    }

    func testVerifiedGatewayL3RequiresPairedAppAndMatchingActor() async throws {
        let (control, tasks, _, paths, conversation) = try await make()
        let key = await sessionKey(paths)
        let id = try await waitingRun(tasks, conversation: conversation, tool: "terminal_exec")
        let headers = ["x-amber-surface": "app", "x-amber-trusted-foreground": "true", "x-amber-biometric-verified": "true"]
        for (field, code) in [("x-amber-surface", "native_app_required"),
                              ("x-amber-trusted-foreground", "foreground_required"),
                              ("x-amber-biometric-verified", "biometric_required")] {
            let denied = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: true,
                deviceId: "ios", approvalProof: .init(platform: .ios, headers: headers.filter { $0.key != field })))
            XCTAssertEqual(denied.status, 403)
            XCTAssertEqual(denied.code, code)
            XCTAssertEqual(tasks.records.first?.status, .waiting)
        }
        let raw = #"{"decision":"approve","actorDeviceId":"ios","actorPlatform":"ios","trustedForeground":true,"biometricVerified":true}"#
        let canonical = DesktopCloudMacBridge.canonicalApprovalId(runID: id, toolCallId: "call-1")
        let mismatch = await control.handle(.init(action: .resolveApproval, deviceId: "other", rawBody: raw,
            approvalId: canonical, approvalProof: .init(platform: .ios, headers: headers)))
        XCTAssertEqual(mismatch.code, "approval_actor_mismatch")
        let result = await control.handle(.init(action: .resolveApproval, deviceId: "ios", rawBody: raw,
            approvalId: canonical, approvalProof: .init(platform: .ios, headers: headers)))
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(tasks.decision(runID: id, toolID: "call-1"), true)
        let another = try await waitingRun(tasks, conversation: conversation, tool: "terminal_exec")
        let legacy = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: true,
            deviceId: "ios", approvalProof: .init(platform: .ios, headers: headers)))
        XCTAssertEqual(legacy.status, 200)
        XCTAssertEqual(tasks.decision(runID: another, toolID: "call-1"), true)
        XCTAssertEqual(DesktopCloudClient.responseError(status: 403, data: Data(#"{"code":"biometric_required","requiresLocalApproval":true}"#.utf8)),
                       .server("请先通过生物识别验证。"))
    }

    func testPhoneApprovalAnswersTheExactPendingCall() async throws {
        let (control, tasks, _, paths, conversation) = try await make()
        let key = await sessionKey(paths)
        let run = try await waitingRun(tasks, conversation: conversation, tool: "workspace_file_write")
        let decision = Task { await tasks.awaitDecision(runID: run, toolID: "call-1") }

        let stale = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-0", allow: true))
        XCTAssertEqual(stale.status, 409)
        let unknown = await control.handle(.init(action: .decide, sessionKey: "amber:nope", toolCallId: "call-1", allow: true))
        XCTAssertEqual(unknown.status, 409)

        let ok = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: true))
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(tasks.records.first { $0.id == run }?.status, .running, "written before the phone gets 200")
        let allowed = await decision.value
        XCTAssertTrue(allowed)
        let again = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: true))
        XCTAssertEqual(again.status, 409, "one decision per call")
    }

    func testHighRiskIsNeverApprovedFromThePhoneButCanBeDenied() async throws {
        let (control, tasks, _, paths, conversation) = try await make()
        let key = await sessionKey(paths)
        let run = try await waitingRun(tasks, conversation: conversation, tool: "terminal_exec")
        let cli = await control.handle(.init(action: .resolveApproval, deviceName: "amber CLI",
            rawBody: #"{"decision":"approve"}"#, approvalId: "call-1"))
        XCTAssertEqual(cli.status, 403)
        XCTAssertEqual(cli.requiresLocalApproval, true)
        let refused = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: true))
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(tasks.records.first { $0.id == run }?.status, .waiting)
        let decision = Task { await tasks.awaitDecision(runID: run, toolID: "call-1") }
        let denied = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-1", allow: false))
        XCTAssertEqual(denied.status, 200)
        let allowed = await decision.value
        XCTAssertFalse(allowed)
    }

    func testRemoteScheduleManagementNeverGrantsAutoApproval() async throws {
        let (_, tasks, reporter, paths, _) = try await make()
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil), defaults: UserDefaults(suiteName: "amber.control.s.\(UUID().uuidString)")!,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed) },
            activity: NoActivity(), timerEnabled: false)
        var existing = DesktopScheduledTask(name: "清理", prompt: "x", schedule: .daily(hour: 3, minute: 0))
        existing.approval.autoApproveHighRisk = true
        let seeded = await scheduler.save(task: existing)
        XCTAssertNil(seeded)
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: scheduler)

        let list = await control.handle(.init(action: .listSchedules))
        XCTAssertEqual(list.schedules?.map(\.name), ["清理"])
        XCTAssertEqual(list.schedules?.first?.autoApprovesHighRisk, true, "shown so the phone can warn")
        XCTAssertEqual(list.schedules?.first?.rule, "每天 03:00")

        let created = await control.handle(.init(action: .createSchedule, draft: .init(name: " 周报 ", prompt: "写周报", rule: .weekly, hour: 17, minute: 30, weekdays: [6])))
        XCTAssertEqual(created.status, 200)
        let task = try XCTUnwrap(scheduler.tasks.first { $0.name == "周报" })
        XCTAssertEqual(task.schedule, .weekly(days: [6], hour: 17, minute: 30))
        XCTAssertEqual(task.approval, DesktopUnattendedApproval(), "remote creation never chooses an approval policy")
        XCTAssertTrue(task.enabled)
        XCTAssertNotNil(task.nextRunAt)

        let incomplete = await control.handle(.init(action: .createSchedule, draft: .init(name: "x", prompt: "y", rule: .daily)))
        XCTAssertEqual(incomplete.status, 400)
        let tooFrequent = await control.handle(.init(action: .createSchedule, draft: .init(name: "x", prompt: "y", rule: .interval, intervalMinutes: 5)))
        XCTAssertEqual(tooFrequent.status, 400)

        let huge = await control.handle(.init(action: .createSchedule, draft: .init(name: "x", prompt: "y", rule: .interval, intervalMinutes: Int.max)))
        XCTAssertEqual(huge.status, 400, "rejected instead of overflowing the date math")
        let past = await control.handle(.init(action: .createSchedule, draft: .init(name: "旧", prompt: "y", rule: .once, at: Date().addingTimeInterval(-60))))
        XCTAssertEqual(past.status, 400)
        let unknownRun = await control.handle(.init(action: .runSchedule, scheduleId: UUID().uuidString))
        XCTAssertEqual(unknownRun.status, 404)

        let off = await control.handle(.init(action: .setScheduleEnabled, scheduleId: task.id.uuidString, enabled: false))
        XCTAssertEqual(off.schedule?.enabled, false)
        XCTAssertEqual(scheduler.tasks.first { $0.id == task.id }?.enabled, false)
        let missing = await control.handle(.init(action: .setScheduleEnabled, scheduleId: UUID().uuidString, enabled: true))
        XCTAssertEqual(missing.status, 404)

        let blockedAutoRun = await control.handle(.init(action: .runSchedule, scheduleId: existing.id.uuidString))
        XCTAssertEqual(blockedAutoRun.status, 403, "tasks with unattended auto-approval cannot be run remotely (Pass 2 P1-6)")

        let run = await control.handle(.init(action: .runSchedule, scheduleId: task.id.uuidString))
        XCTAssertEqual(run.status, 200)
        XCTAssertEqual(run.schedule?.running, true)
        let twice = await control.handle(.init(action: .runSchedule, scheduleId: task.id.uuidString))
        XCTAssertEqual(twice.status, 409)
        await scheduler.flush()
    }

    private final class NoActivity: DesktopScheduleActivity {
        func begin() {}
        func end() {}
    }

    func testAQuittingSecondListenerDoesNotDeleteTheSocketAndTheFirstRebinds() async throws {
        let (control, _, _, paths, _) = try await make()
        control.start()
        defer { control.stop() }
        let other = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "other"), respond: { _ in nil })
        try other.start()
        other.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.amberSocket.path), "the other process removed its own socket")
        control.ensureListening()
        let request = try GatewayJSON.encoder().encode(AmberControl.Request(action: .decide, sessionKey: "amber:x", toolCallId: "c", allow: false))
        let socket = paths.amberSocket.path
        let reply = await Task.detached { UnixSocketClient.request(request, to: socket, timeout: 3) }.value
        XCTAssertNotNil(reply, "Amber answers again after rebinding")

        let intruder = UnixSocketServer(path: paths.amberSocket.path, queue: DispatchQueue(label: "intruder"), respond: { _ in nil })
        try intruder.start()
        control.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.amberSocket.path), "stop never removes a socket another server owns")
        intruder.stop()
    }

    func testLocalRuntimeStatusAndScopedEventsLeavePhoneTimelineIntact() async throws {
        let (control, _, _, paths, _) = try await make()
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.status.\(UUID())")!,
                                       credentials: DesktopMemoryCredentials())
        var provider = try XCTUnwrap(settings.selectedProvider)
        provider.modelID = "diagnostic-model"
        try settings.saveProvider(provider, apiKey: "fixture-only")
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(),
                                         provider: DesktopKMPProvider(), initialConversations: [])
        control.workspace = workspace
        let request = try GatewayJSON.encoder().encode(AmberControl.Request(action: .runtimeStatus))
        let data = await control.handle(request)
        let response = try GatewayJSON.decoder().decode(AmberControl.Response.self, from: XCTUnwrap(data))
        XCTAssertEqual(response.runtimeStatus?.model, "diagnostic-model")
        XCTAssertEqual(response.runtimeStatus?.mcpServers, workspace.mcp.store.servers.count)
        XCTAssertFalse(String(decoding: try XCTUnwrap(data), as: UTF8.self).contains("fixture-only"))

        let coordinator = DesktopMacDialogueCoordinator(fileURL: paths.stateDir.appendingPathComponent("events.json"))
        control.dialogue = coordinator
        _ = try coordinator.submit(deviceId: "phone", requestId: "one", text: "手机", kind: "message")
        let receipt = try coordinator.submit(deviceId: "amber-cli", requestId: "two", text: "本机", kind: "message").receipt
        let id = try XCTUnwrap(receipt.workItemIds.first)
        let local = await control.handle(.init(action: .dialogueEvents, deviceId: "amber-cli", dialogueVersion: "1", workItemId: id))
        let phone = await control.handle(.init(action: .dialogueEvents, deviceId: "phone", dialogueVersion: "1"))
        func messages(_ reply: AmberControl.Response) throws -> [String] {
            let page = try JSONDecoder().decode(DesktopDialoguePage.self, from: Data(XCTUnwrap(reply.rawJSON).utf8))
            return page.items.filter { $0.kind == "user_message" }.map(\.text)
        }
        XCTAssertEqual(try messages(local), ["本机"])
        XCTAssertEqual(try messages(phone), ["手机"])
        let page = try JSONDecoder().decode(DesktopDialoguePage.self, from: Data(XCTUnwrap(local.rawJSON).utf8))
        XCTAssertEqual(page.items.first?.role, "external_agent")
    }

    func testBundledCLIInlineProtocolAndSocketIdentity() async throws {
        let (control, _, _, paths, _) = try await make()
        let coordinator = DesktopMacDialogueCoordinator()
        control.dialogue = coordinator
        control.start()
        defer { control.stop() }
        let executable = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "amber-gateway"))
        let output = try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.standardOutput = pipe
            process.executableURL = executable
            process.environment = [GatewayPaths.stateDirEnv: paths.stateDir.path]
            process.arguments = ["ask", "收到吗", "--intent", "notify", "--sender-id", "test",
                "--sender-name", "测试来源", "--trace-id", "one", "--json", "--timeout", "5"]
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, pipe.fileHandleForReading.readDataToEndOfFile())
        }.value
        XCTAssertEqual(output.0, 0)
        struct Reply: Decodable { let external_agent: AmberControl.ExternalAgent }
        let ack = try JSONDecoder().decode(Reply.self, from: output.1).external_agent
        XCTAssertEqual(ack.trace_id, "one")
        XCTAssertEqual(ack.intent, .ack)
        XCTAssertEqual(ack.expect_reply, false)
        XCTAssertEqual(ack.reply_mode, "inline_only")
        let letter = try XCTUnwrap(coordinator.externalLetters.first)
        XCTAssertEqual(letter.sender, "测试来源")
        XCTAssertTrue(letter.pending)
        XCTAssertFalse(letter.senderID.hasPrefix("local:"))
    }

    func testSocketRoundTripAndGarbage() async throws {
        let (control, _, _, paths, _) = try await make()
        control.start()
        defer { control.stop() }
        let request = try GatewayJSON.encoder().encode(AmberControl.Request(action: .decide, sessionKey: "amber:x", toolCallId: "c", allow: false))
        let socket = paths.amberSocket.path
        let reply = await Task.detached { UnixSocketClient.request(request, to: socket, timeout: 3) }.value
        let decoded = try GatewayJSON.decoder().decode(AmberControl.Response.self, from: try XCTUnwrap(reply))
        XCTAssertEqual(decoded.status, 409)
        let attributes = try FileManager.default.attributesOfItem(atPath: socket)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let garbage = await control.handle(Data("nope".utf8))
        XCTAssertEqual(try GatewayJSON.decoder().decode(AmberControl.Response.self, from: try XCTUnwrap(garbage)).status, 400)
    }

    func testRiskMatrixPluginSideEffectsOldRunIsolationAndAuditRecords() async throws {
        let (control, tasks, reporter, paths, conversation) = try await make()
        let key1 = await sessionKey(paths)
        let run1 = try await waitingRun(tasks, conversation: conversation, tool: "plugin__feishu_bot__send_message")

        // High-risk plugin write tool cannot be approved on the phone (403), but can be denied (200)
        let refusedPlugin = await control.handle(.init(action: .decide, sessionKey: key1, toolCallId: "call-1", allow: true, deviceName: "iPhone"))
        XCTAssertEqual(refusedPlugin.status, 403)
        XCTAssertEqual(tasks.records.first { $0.id == run1 }?.status, .waiting)

        // Simulate Run 1 expiring / finishing before any valid decision arrives, then Run 2 starting in the same conversation
        await tasks.finish(run1, status: .failed, error: "审批等待超时")
        reporter.runFinished(conversationID: conversation, succeeded: false)

        let run2SessionID = UUID()
        reporter.runStarted(runID: run2SessionID, conversationID: conversation, taskName: "每日汇总")
        let key2 = "amber:" + run2SessionID.uuidString.lowercased()
        let run2 = try await waitingRun(tasks, conversation: conversation, tool: "workspace_file_write")

        // Old run's sessionKey (key1) with matching toolCallId ("call-1") must return 409 and never approve Run 2
        let expiredRunAttempt = await control.handle(.init(action: .decide, sessionKey: key1, toolCallId: "call-1", allow: true, deviceName: "iPhone"))
        XCTAssertEqual(expiredRunAttempt.status, 409)
        XCTAssertEqual(tasks.records.first { $0.id == run2 }?.status, .waiting, "old run approval must never affect a newer run")

        // Current run (key2) with ordinary risk tool is approved (200)
        let waitRun2 = Task { await tasks.awaitDecision(runID: run2, toolID: "call-1") }
        let approvedRun2 = await control.handle(.init(action: .decide, sessionKey: key2, toolCallId: "call-1", allow: true, deviceName: "iPhone"))
        XCTAssertEqual(approvedRun2.status, 200)
        let decisionValue = await waitRun2.value
        XCTAssertTrue(decisionValue)

        // Verify audit.jsonl contains run, tool, toolCallId, and decision for both rejected high-risk and approved ordinary risk
        let auditRaw = try String(contentsOf: paths.audit, encoding: .utf8)
        let lines = auditRaw.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String]
        }
        let highRiskAudit = try XCTUnwrap(lines.first { $0["outcome"] == "rejected_high_risk" })
        XCTAssertEqual(highRiskAudit["run"], run1.uuidString.lowercased())
        XCTAssertEqual(highRiskAudit["tool"], "plugin__feishu_bot__send_message")
        XCTAssertEqual(highRiskAudit["toolCallId"], "call-1")
        XCTAssertEqual(highRiskAudit["decision"], "allow")

        let approvedAudit = try XCTUnwrap(lines.first { $0["outcome"] == "approved" })
        XCTAssertEqual(approvedAudit["run"], run2.uuidString.lowercased())
        XCTAssertEqual(approvedAudit["tool"], "workspace_file_write")
        XCTAssertEqual(approvedAudit["toolCallId"], "call-1")
        XCTAssertEqual(approvedAudit["decision"], "allow")
        XCTAssertEqual(approvedAudit["device"], "iPhone")
    }

    func testStaticRiskLevelsAndStructured403RequiresLocalApproval() async throws {
        // Static L1/L2/L3 classification (no auto-learning; unknown tools fail closed to L3)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "workspace_file_read"), .l1)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "search_web"), .l1)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "history_search"), .l1)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "workspace_file_write"), .l2)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "workspace_file_edit"), .l2)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "agent_soul_update"), .l2)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "terminal_exec"), .l3)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "workspace_artifact_delete"), .l3)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "plugin__feishu_bot__send_message"), .l3)
        XCTAssertTrue(DesktopToolRegistry.approvalMetadata(for: "unknown_future_tool", arguments: "{}").requiresLocalApproval)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "unknown_future_tool"), .l3)

        // Secret redaction & truncation on structured preview
        let longSecretArgs = #"{"command":"curl -H 'Authorization: Bearer secret_token_1234567890' https://example.com && echo "# + String(repeating: "a", count: 500) + #""}"#
        let meta = DesktopToolRegistry.approvalMetadata(for: "terminal_exec", arguments: longSecretArgs, targetDevice: "MacBook-Pro")
        XCTAssertEqual(meta.riskLevel, .l3)
        XCTAssertEqual(meta.targetDevice, "MacBook-Pro")
        XCTAssertTrue(meta.requiresLocalApproval)
        XCTAssertFalse(meta.diffPreview?.contains("secret_token_1234567890") ?? true)
        XCTAssertLessThanOrEqual(meta.diffPreview?.count ?? 0, DesktopToolRegistry.diffPreviewLimit)

        // High-risk remote approval returns 403 with requiresLocalApproval = true & riskLevel = "L3"
        for tool in ["terminal_exec", "unknown_future_tool"] {
            let (control, tasks, _, paths, conversation) = try await make()
            let key = await sessionKey(paths)
            let run = try await tasks.begin(conversationID: conversation, title: "清理脚本", cancel: {})
            try await tasks.requestApproval(
                runID: run,
                approval: DesktopToolApproval(id: "call-l3", name: tool, arguments: #"{"command":"rm -rf /tmp/demo"}"#, reason: "执行")
            )
            let refused = await control.handle(.init(action: .decide, sessionKey: key, toolCallId: "call-l3", allow: true, deviceName: "iPhone"))
            XCTAssertEqual(refused.status, 403)
            XCTAssertEqual(refused.requiresLocalApproval, true)
            XCTAssertEqual(refused.riskLevel, "L3")
            XCTAssertNotNil(refused.targetDevice)
            XCTAssertEqual(refused.targetSummary, "\(tool): rm -rf /tmp/demo")
            XCTAssertEqual(tasks.records.first { $0.id == run }?.status, .waiting)
        }
    }
}

@MainActor final class DesktopBackgroundModeTests: XCTestCase {
    func testLaunchOverridesAndPreferenceAreIndependentOfClosePreference() async throws {
        let name = "amber.background.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func mode(_ args: [String] = [], _ environment: [String: String] = [:]) -> DesktopBackgroundMode {
            DesktopBackgroundMode(defaults: defaults, arguments: args, environment: environment) { false }
        }
        XCTAssertFalse(mode().startsInBackground)
        mode().setKeepsRunning(false)
        XCTAssertTrue(mode(["--headless"]).startsInBackground)
        XCTAssertTrue(mode(["--background"]).startsInBackground)
        XCTAssertTrue(mode([], ["AMBER_HEADLESS": "1"]).startsInBackground)
        XCTAssertFalse(mode().silentLaunch)
        mode().setSilentLaunch(true)
        XCTAssertTrue(mode().startsInBackground)
        XCTAssertFalse(mode(["--show-window"]).startsInBackground)
        let background = mode()
        background.setKeepsRunning(false)
        XCTAssertFalse(background.keepRunningOnClose)
        XCTAssertTrue(background.keepsRunning)
        XCTAssertFalse(mode(["--show-window"]).keepsRunning)
    }
}

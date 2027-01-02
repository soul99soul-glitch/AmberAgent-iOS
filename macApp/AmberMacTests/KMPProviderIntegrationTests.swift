import Foundation
import XCTest
@preconcurrency import Shared
@preconcurrency import GatewayCore
@preconcurrency import GatewayTransport
@testable import AmberMac

@MainActor
final class KMPProviderIntegrationTests: XCTestCase {
    private let fixtureKey = "amber-mac-integration-only"

    func testEmptyInputIsRejectedBeforeEnteringKotlinAccumulator() throws {
        let configuration = DesktopProviderConfiguration(name: "Unused", kind: .openAI,
            baseURL: "https://example.com/v1", modelID: "unused")
        XCTAssertThrowsError(try DesktopKMPProvider().start(configuration: configuration, apiKey: "unused",
            messages: [], responseID: UUID()))
    }

    private func configuration(kind: DesktopProviderKind, model: String = "mock-success") throws -> DesktopProviderConfiguration {
        guard let base = ProcessInfo.processInfo.environment["AMBER_MAC_PROVIDER_TEST_URL"],
              base.hasPrefix("http://127.0.0.1:"), !base.contains("$(") else {
            throw XCTSkip("Run macApp/scripts/test-provider.sh to start the local provider fixture.")
        }
        return DesktopProviderConfiguration(name: "Local protocol fixture", kind: kind,
            baseURL: base + "/v1", modelID: model)
    }

    private func magpie(_ node: String) throws -> (DesktopProviderConfiguration, String) {
        var config = try configuration(kind: .openAI)
        let root = String(config.baseURL.dropLast(3)) + "/magpie/" + config.id.uuidString
        config.isMagpieGateway = true
        config.lanPrimaryURL = root + "/" + node
        config.lanBackupURL = root + "/backup/v1"
        return (try DesktopMagpieRoutes.normalized(config), root)
    }

    private func checkCalls(_ root: String, _ expected: [String]) async throws {
        let url = try XCTUnwrap(URL(string: root + "/calls"))
        let (data, _) = try await URLSession.shared.data(from: url)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), expected)
    }

    func testMagpieStreamSwitchesBeforeFirstByteOnly() async throws {
        for node in ["502", "503", "504", "disconnect", "headers-only", "partial", "tool", "400", "401", "403", "429"] {
            let (config, root) = try magpie(node)
            let run = try DesktopKMPProvider().start(configuration: config, apiKey: fixtureKey,
                messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: UUID())
            let events = try await collect(run)
            let retry = ["502", "503", "504", "disconnect", "headers-only"].contains(node)
            try await checkCalls(root, retry ? [node, "backup"] : [node])
            XCTAssertEqual(events.contains { if case .complete = $0 { true } else { false } }, retry, node)
            if retry { XCTAssertEqual(snapshots(events).last?.text, "你好，Amber", node) }
            else { XCTAssertTrue(events.contains { if case .failed = $0 { true } else { false } }, node) }
        }
    }

    func testMagpiePrimary502Backup503ThenTunnel200() async throws {
        let (config, root) = try magpie("502")
        let bridge = DesktopProviderBridge.shared
        let provider = try XCTUnwrap(try bridge.configurationWithAuth(kind: "openai", id: config.id.uuidString,
            name: config.name, baseUrl: config.baseURL, apiKey: fixtureKey, authMode: "apiKey") as? ProviderSetting.OpenAI)
        let input = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .user, text: "Hello")]))
        // Simulate the tunnel with a third loopback path. Production tunnel validation still requires HTTPS.
        let next = [config.baseURL: root + "/503/v1", root + "/503/v1": root + "/tunnel/v1"]
        let transport = DesktopMagpieOpenAI { @Sendable failed, resume in _ = resume(next[failed]) }
        let chunk = try await transport.generateText(providerSetting: provider, messages: input, params: bridge.params(modelID: config.modelID))
        XCTAssertEqual(chunk.id, "tunnel")
        try await checkCalls(root, ["502", "503", "tunnel"])
    }

    func testMagpieCatalogAndEngineBlockingFailover() async throws {
        let (config, root) = try magpie("502")
        let request = DesktopCatalogRequest()
        request.fetch(configuration: config, apiKey: fixtureKey, catalog: DesktopKMPModelCatalog())
        await request.waitUntilIdle()
        XCTAssertEqual(request.models.map(\.modelID), ["group/fixture"])
        XCTAssertEqual(request.status, "已通过本机同步 1 个模型。")
        let bridge = DesktopProviderBridge.shared
        let provider = try bridge.configurationWithAuth(kind: "openai", id: config.id.uuidString, name: config.name,
            baseUrl: config.baseURL, apiKey: fixtureKey, authMode: "apiKey")
        let input = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .user, text: "Hello")]))
        let transport = DesktopEngineTransport(magpie: try DesktopMagpieRoutes(config, key: fixtureKey))
        let chunk = try await transport.generateText(providerSetting: provider, messages: input, params: bridge.params(modelID: config.modelID))
        XCTAssertEqual(chunk.id, "backup")
        try await checkCalls(root, ["502", "backup"])
    }

    func testMagpieAgentStreamSwitchesToBackup() async throws {
        let (config, root) = try magpie("502")
        let bridge = DesktopProviderBridge.shared
        let provider = try bridge.configurationWithAuth(kind: "openai", id: config.id.uuidString, name: config.name,
            baseUrl: config.baseURL, apiKey: fixtureKey, authMode: "apiKey")
        let input = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .user, text: "Hello")]))
        let transport = DesktopEngineTransport(magpie: try DesktopMagpieRoutes(config, key: fixtureKey))
        let result = await IOSAgentToolEngine(provider: transport, executors: [:]).run(
            providerSetting: provider, messages: input, params: bridge.params(modelID: config.modelID))
        XCTAssertNil(result.providerFailureMessage)
        XCTAssertEqual(result.messages.last?.role, .assistant)
        try await checkCalls(root, ["502", "backup"])
    }

    func testMagpieBlockingPartialResponseCannotReplay() async throws {
        let (config, root) = try magpie("partial")
        let bridge = DesktopProviderBridge.shared
        let provider = try bridge.configurationWithAuth(kind: "openai", id: config.id.uuidString, name: config.name,
            baseUrl: config.baseURL, apiKey: fixtureKey, authMode: "apiKey")
        let input = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .user, text: "Hello")]))
        let transport = DesktopEngineTransport(magpie: try DesktopMagpieRoutes(config, key: fixtureKey))
        do {
            _ = try await transport.generateText(providerSetting: provider, messages: input, params: bridge.params(modelID: config.modelID))
            XCTFail("Expected an incomplete body to surface the transport error")
        } catch {}
        try await checkCalls(root, ["partial"])
    }

    func testOpenAIStreamsOrderedSnapshotsThroughRealKMP() async throws {
        let provider = DesktopKMPProvider()
        let responseID = UUID()
        let run = try provider.start(configuration: configuration(kind: .openAI), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: responseID)
        let events = try await collect(run)
        let snapshots = snapshots(events)
        XCTAssertEqual(snapshots.last?.text, "你好，Amber")
        XCTAssertEqual(snapshots.last?.reasoning, "先确认顺序。")
        assertOrderedPrefixes(snapshots.map(\.text))
        XCTAssertTrue(events.contains { if case .complete = $0 { true } else { false } })
        XCTAssertFalse(events.contains { if case .failed = $0 { true } else { false } })
        try assertCanonicalSnapshots(events, responseID: responseID)
    }

    func testClaudeStreamsOrderedSnapshotsThroughRealKMP() async throws {
        let provider = DesktopKMPProvider()
        let responseID = UUID()
        let run = try provider.start(configuration: configuration(kind: .claude), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: responseID)
        let events = try await collect(run)
        let values = snapshots(events)
        XCTAssertEqual(values.last?.text, "你好，Amber")
        assertOrderedPrefixes(values.map(\.text))
        XCTAssertTrue(events.contains { if case .complete = $0 { true } else { false } })
        XCTAssertFalse(events.contains { if case .failed = $0 { true } else { false } })
        try assertCanonicalSnapshots(events, responseID: responseID)
    }

    func testHTTPFailureDoesNotExposeEchoedCredential() async throws {
        let provider = DesktopKMPProvider()
        let run = try provider.start(configuration: configuration(kind: .openAI, model: "mock-error"), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: UUID())
        let events = try await collect(run)
        let failures = events.compactMap { event -> String? in
            if case .failed(let message) = event { return message }
            return nil
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertFalse(failures.joined().contains(fixtureKey))
        XCTAssertFalse(failures.joined().contains("Authorization"))
        XCTAssertFalse(events.contains { if case .complete = $0 { true } else { false } })
    }

    func testCancellationPreservesAcceptedPartialAndRejectsLateChunks() async throws {
        let provider = DesktopKMPProvider()
        let responseID = UUID()
        let run = try provider.start(configuration: configuration(kind: .openAI, model: "mock-cancel"), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: responseID)
        let events = try await collect(run, cancelAfterPartial: true)
        XCTAssertEqual(snapshots(events).last?.text, "partial")
        XCTAssertTrue(events.contains { if case .cancelled = $0 { true } else { false } })
        XCTAssertFalse(events.contains { if case .complete = $0 { true } else { false } })
        try assertCanonicalSnapshots(events, responseID: responseID)
        let lastSnapshot = try XCTUnwrap(events.lastIndex { if case .snapshot = $0 { true } else { false } })
        let cancelled = try XCTUnwrap(events.firstIndex { if case .cancelled = $0 { true } else { false } })
        XCTAssertLessThan(lastSnapshot, cancelled)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(run.drain().isEmpty)
    }

    func testStreamErrorPreservesTheAcceptedPartialBeforeFailure() async throws {
        let provider = DesktopKMPProvider()
        let responseID = UUID()
        let run = try provider.start(configuration: configuration(kind: .openAI, model: "mock-stream-error"), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: responseID)
        let events = try await collect(run)
        XCTAssertEqual(snapshots(events).last?.text, "partial")
        XCTAssertTrue(events.contains { if case .failed = $0 { true } else { false } })
        XCTAssertFalse(events.contains { if case .complete = $0 { true } else { false } })
        try assertCanonicalSnapshots(events, responseID: responseID)
        let lastSnapshot = try XCTUnwrap(events.lastIndex { if case .snapshot = $0 { true } else { false } })
        let failed = try XCTUnwrap(events.firstIndex { if case .failed = $0 { true } else { false } })
        XCTAssertLessThan(lastSnapshot, failed)
    }

    func testBurstSnapshotBaselineIsOptIn() async throws {
        guard ProcessInfo.processInfo.environment["AMBER_MAC_PERFORMANCE_BENCHMARK"] == "1" else {
            throw XCTSkip("Set AMBER_MAC_PERFORMANCE_BENCHMARK=1 to run the provider burst baseline.")
        }
        for count in [1_000, 5_000] {
            let provider = DesktopKMPProvider()
            let responseID = UUID()
            let start = Date()
            let run = try provider.start(configuration: configuration(kind: .openAI, model: "mock-burst-\(count)"), apiKey: fixtureKey,
                messages: [DesktopMessage(role: .user, text: "Say hello")], responseID: responseID)
            let events = try await collect(run, maxWaitMilliseconds: 60_000)
            let elapsedMilliseconds = Int(Date().timeIntervalSince(start) * 1_000)
            let payloads = snapshotPayloads(events)
            XCTAssertTrue(events.contains { if case .complete = $0 { true } else { false } })
            XCTAssertFalse(events.contains { if case .failed = $0 { true } else { false } })
            let latest = try XCTUnwrap(payloads.last)
            let canonical = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(latest.utf8)) as? [String: Any])
            let usage = try XCTUnwrap(canonical["usage"] as? [String: Any])
            let text = snapshots(events).last?.text
            XCTAssertEqual(text?.count, count)
            XCTAssertEqual(usage["completionTokens"] as? Int, count)
            XCTAssertEqual(canonical["id"] as? String, responseID.uuidString.lowercased())
            print("PERF provider_burst chunks=\(count) snapshots=\(payloads.count) elapsed_ms=\(elapsedMilliseconds) final_text_chars=\(text?.count ?? -1) usage_completion=\(usage["completionTokens"] ?? "nil")")
        }
    }

    func testAgentProviderSubagentOnlyScopeRejectsHiddenWorkspaceWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amber-agent-scope-" + UUID().uuidString, isDirectory: true)
        let suite = "amber-agent-scope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let credentials = DesktopMemoryCredentials()
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }

        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("agent-runs"), defaults: defaults)
        await tasks.waitUntilLoaded()
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("workspaces"))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge"))
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials))
        let text = DesktopKMPProvider()
        let collaborations = DesktopCollaborations(settings: settings, provider: text)
        let search = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        let provider = DesktopAgentProvider(text: text, tasks: tasks, files: files, knowledge: knowledge, mcp: mcp,
            collaborations: collaborations, searchSettings: search)
        let owner = UUID()
        let context = DesktopRunContext(conversationID: owner, toolsEnabled: false, subagentsEnabled: true,
            persistTurns: { _ in true })
        let run = try provider.start(configuration: configuration(kind: .openAI, model: "mock-agent-scope"), apiKey: fixtureKey,
            messages: [DesktopMessage(role: .user, text: "尝试写文件，然后给出最终答复")], responseID: UUID(), context: context)

        let events = try await collect(run)
        let messages = events.flatMap { event -> [DesktopMessage] in
            if case .transcript(let values) = event { return values }
            return []
        }
        XCTAssertEqual(messages.last(where: { $0.role == .assistant })?.text, "scope-safe")
        let record = try XCTUnwrap(tasks.records.first { $0.conversationID == owner })
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        XCTAssertNil(record.approval)
        XCTAssertTrue(record.transactions.allSatisfy { $0.name != "workspace_file_write" || $0.outcome == "failed" })
        let ownerFiles = try await files.list(conversationID: owner)
        XCTAssertTrue(ownerFiles.isEmpty)
    }

    /// Scheduled run end to end: DesktopWorkspace.runScheduled → real DesktopAgentProvider/engine → loopback fixture.
    private func scheduledWorkspace(approval: DesktopUnattendedApproval, modelID: String = "mock-scheduled-write",
                                    extraTools: [DesktopToolDeclaration] = []) throws
        -> (DesktopWorkspace, DesktopWorkspaceFiles, DesktopScheduledTask, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amber-scheduled-e2e-" + UUID().uuidString, isDirectory: true)
        let defaults = UserDefaults(suiteName: "amber-scheduled-e2e.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var config = try XCTUnwrap(settings.selectedProvider)
        config.kind = .openAI
        config.baseURL = try configuration(kind: .openAI).baseURL
        config.modelID = modelID
        try settings.saveProvider(config, apiKey: fixtureKey)
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("agent-runs"), defaults: defaults)
        // The conversation-level switches say "approve everything"; the task's own policy must win.
        tasks.autoApprove = true
        tasks.autoApproveHighRisk = true
        let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("workspaces"))
        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge"))
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials))
        let text = DesktopKMPProvider()
        let collaborations = DesktopCollaborations(settings: settings, provider: text)
        let search = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        let plugins = extraTools.isEmpty ? nil : DesktopPluginStore(directory: root.appendingPathComponent("plugins"),
            defaults: defaults, credentials: credentials)
        plugins?.activeToolDeclarations = extraTools
        let provider = DesktopAgentProvider(text: text, tasks: tasks, files: files, knowledge: knowledge, mcp: mcp,
            collaborations: collaborations, searchSettings: search, plugins: plugins)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(), provider: provider,
            initialConversations: [], files: files, agentTasks: tasks, knowledge: knowledge, mcp: mcp, collaborations: collaborations,
            searchSettings: search)
        var task = DesktopScheduledTask(name: "写摘要", prompt: "写一份摘要文件", schedule: .daily(hour: 9, minute: 0))
        task.approval = approval
        return (workspace, files, task, root)
    }

    func testComposerSteersStreamingRequestInPlaceWithToolsOff() async throws {
        let (workspace, _, _, root) = try scheduledWorkspace(approval: .init(), modelID: "mock-interjection")
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.agentTasks.toolsEnabled = false
        workspace.agentTasks.subagentsEnabled = false
        workspace.createConversation()
        let inputs = ["steer-one", "steer-two", "steer-three"]
        workspace.draft = inputs[0]
        workspace.send()
        let token = try XCTUnwrap(workspace.selectedConversationActiveTasks.first?.token)
        for _ in 0..<250 where workspace.selectedConversation?.messages.last?.text != "partial" {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "partial", workspace.errorMessage ?? "")
        for text in inputs.dropFirst() {
            workspace.draft = text
            workspace.send()
        }
        XCTAssertEqual(workspace.selectedConversationActiveTasks.map(\.token), [token])
        XCTAssertEqual(workspace.selectedQueuedMessages.map(\.kind), [.supplement, .supplement])
        for _ in 0..<250 where workspace.isGenerating { try await Task.sleep(for: .milliseconds(20)) }
        _ = await workspace.flush()
        XCTAssertFalse(workspace.isGenerating)
        let messages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertEqual(messages.map(\.text), inputs + ["steer-one,steer-two,steer-three"], workspace.errorMessage ?? "")
        XCTAssertEqual(messages.map(\.role), [.user, .user, .user, .assistant])
        XCTAssertEqual(Set(messages.map(\.id)).count, 4)
        XCTAssertEqual(workspace.agentTasks.records.map(\.status), [.completed])
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
    }

    func testComposerSupplementDuringToolApprovalReachesNextRequestOnce() async throws {
        try await checkSupplementDuringApproval(allow: true)
    }

    func testComposerSupplementDoesNotBypassToolDenial() async throws {
        try await checkSupplementDuringApproval(allow: false)
    }

    private func checkSupplementDuringApproval(allow: Bool) async throws {
        let (workspace, files, _, root) = try scheduledWorkspace(approval: .init(), modelID: "mock-interjection-tool")
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.agentTasks.toolsEnabled = true
        workspace.agentTasks.autoApprove = false
        workspace.agentTasks.autoApproveHighRisk = false
        workspace.createConversation()
        workspace.draft = "steer-one"
        workspace.send()
        for _ in 0..<250 where !workspace.agentTasks.records.contains(where: { $0.status == .waiting }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let task = try XCTUnwrap(workspace.agentTasks.records.first { $0.status == .waiting })
        XCTAssertEqual(task.approval?.name, "workspace_file_write")
        workspace.draft = "steer-two"
        workspace.send()
        XCTAssertEqual(workspace.selectedConversationActiveTasks.count, 1)
        XCTAssertEqual(workspace.agentTasks.records.first?.status, .waiting)
        workspace.agentTasks.decide(runID: task.id, allow: allow)
        for _ in 0..<250 where workspace.isGenerating { try await Task.sleep(for: .milliseconds(20)) }
        _ = await workspace.flush()
        XCTAssertFalse(workspace.isGenerating)
        let messages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.text), ["steer-one", "steer-two"])
        XCTAssertEqual(messages.flatMap(\.tools).map(\.id), ["scheduled-write-call"])
        let outcome = allow ? "completed" : "denied"
        XCTAssertEqual(messages.last?.text, "\(outcome):steer-one,steer-two", workspace.errorMessage ?? "")
        let calls = try XCTUnwrap(workspace.agentTasks.records.first).transactions.filter { $0.name == "workspace_file_write" }
        XCTAssertEqual(calls.map(\.state), ["finished"])
        XCTAssertEqual(calls.map(\.outcome), [outcome])
        let owner = try XCTUnwrap(task.conversationID)
        let listing = try await files.list(conversationID: owner)
        XCTAssertEqual(listing.map(\.id), allow ? ["summary.txt"] : [])
        if allow {
            let data = try await files.read(conversationID: owner, path: "summary.txt")
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "scheduled")
        }
        XCTAssertEqual(workspace.agentTasks.records.map(\.status), [.completed])
        XCTAssertTrue(workspace.selectedQueuedMessages.isEmpty)
    }

    func testMacRunTaskExposesTerminalAndFilesAndWaitsForL3Approval() async throws {
        let extraTools = (1...41).map {
            DesktopToolDeclaration(name: "plugin__fixture__tool_\($0)", description: "Fixture tool",
                parametersJSON: #"{"type":"object","properties":{}}"#, needsApproval: false)
        }
        let (workspace, _, _, root) = try scheduledWorkspace(approval: .init(), modelID: "mock-device-terminal", extraTools: extraTools)
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.agentTasks.toolsEnabled = true
        let coordinator = DesktopMacDialogueCoordinator(fileURL: root.appendingPathComponent("dialogue.json"))
        workspace.attachMacDialogue(coordinator)
        let (_, receipt) = try coordinator.submit(deviceId: "cloud", requestId: "delegated-tools", text: "检查主机", kind: "message")
        let workItemId = try XCTUnwrap(receipt.workItemIds.first)
        for _ in 0..<200 {
            if workspace.agentTasks.records.contains(where: { $0.status == .waiting })
                || coordinator.workItem(workItemId)?.lifecycle == .completed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waiting = try XCTUnwrap(workspace.agentTasks.records.first { $0.status == .waiting })
        let approval = try XCTUnwrap(waiting.approval)
        XCTAssertEqual(approval.name, "terminal_exec")
        XCTAssertTrue(DesktopToolRegistry.approvalMetadata(for: approval.name, arguments: approval.arguments).requiresLocalApproval)
        workspace.agentTasks.decide(runID: waiting.id, allow: true)
        await workspace.dialogueRunTasks[workItemId]?.value
        XCTAssertEqual(coordinator.workItem(workItemId)?.lifecycle, .completed)
        let record = try XCTUnwrap(workspace.agentTasks.records.first { $0.id == waiting.id })
        XCTAssertTrue(record.transactions.contains { $0.name == "terminal_exec" && $0.outcome == "completed" && $0.autoApproved != true })
    }

    func testMacRunTaskWithToolsDisabledSettlesAsFailure() async throws {
        let (workspace, _, _, root) = try scheduledWorkspace(approval: .init(), modelID: "mock-device-terminal")
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.agentTasks.toolsEnabled = false
        let coordinator = DesktopMacDialogueCoordinator(fileURL: root.appendingPathComponent("dialogue.json"))
        workspace.attachMacDialogue(coordinator)
        let (_, receipt) = try coordinator.submit(deviceId: "cloud", requestId: "delegated-no-tools", text: "检查主机", kind: "message")
        let workItemId = try XCTUnwrap(receipt.workItemIds.first)
        await workspace.dialogueRunTasks[workItemId]?.value
        XCTAssertEqual(coordinator.workItem(workItemId)?.lifecycle, .failed)
        let result = try XCTUnwrap(coordinator.page(after: 0, limit: 50).items.first { $0.kind == "task_result" })
        XCTAssertTrue(result.text.contains("工具"))
        let executor = DesktopDeviceToolExecutor(consentStore: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let payload = await executor.buildMacTaskFinalResultPayload(callId: "call-mac", workItemId: workItemId,
            succeeded: result.outcome == "completed", summary: result.text, durationMs: 0)
        XCTAssertEqual(payload.status, "error")
        XCTAssertEqual(payload.result.objectValue?["summary"]?.stringValue, result.text)
    }

    func testScheduledRunAutoApprovesAllowListedToolWithItsOwnPolicy() async throws {
        let (workspace, files, task, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval(
            autoApproveOrdinary: true, allowedTools: ["workspace_file_write"]))
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try await withTimeout { await workspace.runScheduled(task) }
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        let owner = try XCTUnwrap(record.conversationID)
        let written = try await files.list(conversationID: owner)
        XCTAssertEqual(written.map(\.id), ["summary.txt"])
        XCTAssertEqual(record.autoApprovedTools, ["workspace_file_write"])
        let reply = workspace.conversations.first { $0.id == owner }?.messages.last
        XCTAssertTrue(reply?.text.hasPrefix("scheduled-result:") == true, reply?.text ?? "")
    }

    func testScheduledRunDeniesToolOutsideAllowListDespiteGlobalAutoApprove() async throws {
        let (workspace, files, task, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval(
            autoApproveOrdinary: true, autoApproveHighRisk: true, allowedTools: ["workspace_file_list"]))
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try await withTimeout { await workspace.runScheduled(task) }
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        let owner = try XCTUnwrap(record.conversationID)
        let written = try await files.list(conversationID: owner)
        XCTAssertTrue(written.isEmpty)
        XCTAssertTrue(record.autoApprovedTools.isEmpty)
        let reply = workspace.conversations.first { $0.id == owner }?.messages.last?.text ?? ""
        XCTAssertTrue(reply.contains("不在定时任务允许的工具范围内"), reply)
        XCTAssertNil(workspace.agentTasks.records.first { $0.conversationID == owner }?.approval)
    }

    func testScheduledRunWithoutAutoApproveWaitsForApprovalAndContinuesWhenAllowed() async throws {
        let (workspace, files, task, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval())
        defer { try? FileManager.default.removeItem(at: root) }
        let running = Task { await workspace.runScheduled(task) }
        var waiting: DesktopAgentTask?
        for _ in 0..<400 where waiting == nil {
            waiting = workspace.agentTasks.records.first { $0.status == .waiting }
            if waiting == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let run = try XCTUnwrap(waiting, "the global auto-approve switch must not let the scheduled write through")
        XCTAssertEqual(run.approval?.name, "workspace_file_write")
        workspace.agentTasks.decide(runID: run.id, allow: true)
        let record = try await withTimeout { await running.value }
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        let written = try await files.list(conversationID: try XCTUnwrap(record.conversationID))
        XCTAssertEqual(written.map(\.id), ["summary.txt"])
        XCTAssertTrue(record.autoApprovedTools.isEmpty)
    }

    /// Chat approval does not transfer to the newly created unattended task.
    func testScheduleCreateFromManagedChatPreservesTaskPolicy() async throws {
        let (workspace, _, _, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval(), modelID: "mock-schedule-create")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil),
            defaults: UserDefaults(suiteName: "amber.chat-schedule.\(UUID().uuidString)")!,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed) },
            timerEnabled: false)
        try XCTUnwrap(workspace.agentProvider).scheduler = scheduler
        workspace.agentTasks.toolsEnabled = true
        workspace.createConversation()
        workspace.draft = "每天早上九点帮我汇总新文件"
        workspace.send()
        for _ in 0..<400 where scheduler.tasks.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(workspace.agentTasks.records.contains { $0.status == .waiting })
        let task = try XCTUnwrap(scheduler.tasks.first,
            "error=\(workspace.errorMessage ?? "-") output=\(workspace.selectedConversation?.messages.last?.text ?? "-") runs=\(workspace.agentTasks.records.map(\.status))")
        XCTAssertEqual(task.name, "晨间汇总")
        XCTAssertEqual(task.schedule, .daily(hour: 9, minute: 0))
        XCTAssertEqual(task.approval, DesktopUnattendedApproval())
        for _ in 0..<200 where workspace.isGenerating { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(workspace.selectedConversation?.messages.last?.text.hasPrefix("schedule-result:") == true)
    }

    /// Opt-in live check against the real gateway daemon on this Mac (AMBER_MAC_GATEWAY_LIVE=1): the run shows up in
    /// the daemon's registry as an amber session, waits for approval with the call recorded, then completes.
    func testScheduledRunIsReportedToTheLiveGateway() async throws {
        guard ProcessInfo.processInfo.environment["AMBER_MAC_GATEWAY_LIVE"] == "1" else { throw XCTSkip("Set AMBER_MAC_GATEWAY_LIVE=1 with the gateway enabled.") }
        let paths = GatewayPaths.resolve()
        guard paths.daemonRunning else { throw XCTSkip("Mac Gateway daemon is not running.") }
        let (workspace, _, task, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval())
        defer { try? FileManager.default.removeItem(at: root) }
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { true })
        workspace.gatewayReporter = reporter
        workspace.agentTasks.onUnattendedApproval = { reporter.approval(conversationID: $0, $1) }
        let running = Task { await workspace.runScheduled(task) }
        var waiting: DesktopAgentTask?
        for _ in 0..<400 where waiting == nil {
            waiting = workspace.agentTasks.records.first { $0.status == .waiting }
            if waiting == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let run = try XCTUnwrap(waiting)
        func session() -> SessionRecord? {
            RegistryStore(url: paths.registry).load().sessions.values.first { $0.agent == .amber && $0.title == task.name && $0.isOpen }
        }
        var live: SessionRecord?
        for _ in 0..<100 where live?.waitingToolCallId == nil { live = session(); try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(live?.state, .waiting)
        XCTAssertEqual(live?.waitingTool, "workspace_file_write")
        XCTAssertEqual(live?.waitingToolCallId, run.approval?.id)
        let key = try XCTUnwrap(live?.key)
        // Answer as the phone would: through the daemon's control socket path into this app's control socket.
        let control = DesktopGatewayControl(paths: paths, tasks: workspace.agentTasks, reporter: reporter, scheduler: nil)
        control.start()
        defer { control.stop() }
        let request = try GatewayJSON.encoder().encode(AmberControl.Request(action: .decide, sessionKey: key,
            toolCallId: try XCTUnwrap(run.approval?.id), allow: true, deviceName: "live test"))
        let socket = paths.amberSocket.path
        let reply = await Task.detached { UnixSocketClient.request(request, to: socket, timeout: 3) }.value
        XCTAssertEqual(try GatewayJSON.decoder().decode(AmberControl.Response.self, from: try XCTUnwrap(reply)).status, 200)
        let record = try await withTimeout { await running.value }
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        var final: SessionRecord?
        for _ in 0..<100 where final?.state != .completed {
            final = RegistryStore(url: paths.registry).load().sessions[key]
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(final?.state, .completed)
        print("GATEWAY_LIVE session=\(key) final=\(final?.state.rawValue ?? "nil")")
    }

    /// Opt-in manual phone check (AMBER_MAC_GATEWAY_PHONE=1): a run waits until the paired phone approves it via
    /// the real daemon, within 3 minutes. The app's control socket answers like the shipped app.
    func testScheduledRunWaitsForThePhoneToApprove() async throws {
        guard ProcessInfo.processInfo.environment["AMBER_MAC_GATEWAY_PHONE"] == "1" else { throw XCTSkip("Set AMBER_MAC_GATEWAY_PHONE=1 to approve from a paired phone.") }
        let paths = GatewayPaths.resolve()
        guard paths.daemonRunning else { throw XCTSkip("Mac Gateway daemon is not running.") }
        let (workspace, files, task, root) = try scheduledWorkspace(approval: DesktopUnattendedApproval())
        defer { try? FileManager.default.removeItem(at: root) }
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { true })
        workspace.gatewayReporter = reporter
        workspace.agentTasks.onUnattendedApproval = { reporter.approval(conversationID: $0, $1) }
        let control = DesktopGatewayControl(paths: paths, tasks: workspace.agentTasks, reporter: reporter, scheduler: nil)
        control.start()
        defer { control.stop() }
        print("GATEWAY_PHONE waiting for approval on the phone…")
        let record = try await withTimeout(seconds: 180) { await workspace.runScheduled(task) }
        XCTAssertEqual(record.status, .completed, record.error ?? "")
        let written = try await files.list(conversationID: try XCTUnwrap(record.conversationID))
        XCTAssertEqual(written.map(\.id), ["summary.txt"], "the write ran only after the phone approved it")
        print("GATEWAY_PHONE completed")
    }

    /// Opt-in manual phone check (AMBER_MAC_GATEWAY_SCHEDULES=1): serves the control socket with a throwaway scheduler
    /// holding one task, and passes once the phone has switched it off and created a task named 手机新建.
    func testPhoneManagesSchedulesThroughTheLiveGateway() async throws {
        guard ProcessInfo.processInfo.environment["AMBER_MAC_GATEWAY_SCHEDULES"] == "1" else { throw XCTSkip("Set AMBER_MAC_GATEWAY_SCHEDULES=1 to manage tasks from a paired phone.") }
        let paths = GatewayPaths.resolve()
        guard paths.daemonRunning else { throw XCTSkip("Mac Gateway daemon is not running.") }
        let tasks = DesktopAgentTasks(defaults: UserDefaults(suiteName: "amber.phone-schedules.\(UUID().uuidString)")!)
        let scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: nil),
            defaults: UserDefaults(suiteName: "amber.phone-schedules.s.\(UUID().uuidString)")!,
            runner: { _, slot in
                try? await Task.sleep(for: .seconds(3))
                return DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed)
            }, timerEnabled: false)
        var seeded = DesktopScheduledTask(name: "每日汇总", prompt: "汇总新文件", schedule: .daily(hour: 9, minute: 0))
        seeded.approval.autoApproveOrdinary = true
        _ = await scheduler.save(task: seeded)
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { false })
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: scheduler)
        control.start()
        defer { control.stop() }
        print("GATEWAY_SCHEDULES ready")
        for _ in 0..<360 {
            if scheduler.tasks.contains(where: { $0.name == "手机新建" }), scheduler.tasks.first(where: { $0.id == seeded.id })?.enabled == false { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let created = try XCTUnwrap(scheduler.tasks.first { $0.name == "手机新建" })
        XCTAssertEqual(created.approval, DesktopUnattendedApproval())
        XCTAssertEqual(scheduler.tasks.first { $0.id == seeded.id }?.enabled, false)
        XCTAssertNotNil(scheduler.tasks.first { $0.id == seeded.id }?.lastRun, "run now from the phone")
        print("GATEWAY_SCHEDULES done rule=\(created.schedule)")
    }

    private func withTimeout<T: Sendable>(seconds: Double = 15, _ body: @escaping @MainActor () async -> T) async throws -> T {
        let work = Task { @MainActor in await body() }
        let watchdog = Task { try await Task.sleep(for: .seconds(seconds)); work.cancel() }
        let value = await work.value
        watchdog.cancel()
        return value
    }

    private func collect(_ run: DesktopGeneration, cancelAfterPartial: Bool = false,
                         maxWaitMilliseconds: Int = 8_000) async throws -> [DesktopProviderEvent] {
        var events: [DesktopProviderEvent] = []
        var finished = false
        let consumer = Task { @MainActor in
            for await _ in run.signals {
                events.append(contentsOf: run.drain())
                if cancelAfterPartial, snapshots(events).contains(where: { $0.text == "partial" }) {
                    run.cancel()
                }
            }
            events.append(contentsOf: run.drain())
            finished = true
        }
        defer { consumer.cancel(); run.cancel() }
        for _ in 0..<(maxWaitMilliseconds / 20) {
            if finished { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(finished, "The KMP provider did not publish a terminal event within eight seconds.")
        return events
    }

    private func snapshots(_ events: [DesktopProviderEvent]) -> [(text: String, reasoning: String)] {
        events.compactMap { event in
            if case .snapshot(let text, let reasoning, _, _, _) = event { return (text, reasoning) }
            return nil
        }
    }

    private func snapshotPayloads(_ events: [DesktopProviderEvent]) -> [String] {
        events.compactMap { event in
            if case .snapshot(_, _, let canonicalJSON, _, _) = event { return canonicalJSON }
            return nil
        }
    }

    private func assertCanonicalSnapshots(_ events: [DesktopProviderEvent], responseID: UUID) throws {
        var count = 0
        for event in events {
            guard case .snapshot(_, _, let payload, _, _) = event else { continue }
            let json = try XCTUnwrap(payload)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            XCTAssertEqual(root["id"] as? String, responseID.uuidString.lowercased())
            XCTAssertNotNil(root["parts"] as? [Any])
            count += 1
        }
        XCTAssertGreaterThan(count, 0)
    }

    private func assertOrderedPrefixes(_ values: [String], file: StaticString = #filePath, line: UInt = #line) {
        for (before, after) in zip(values, values.dropFirst()) {
            XCTAssertTrue(after.hasPrefix(before), "A snapshot arrived out of order.", file: file, line: line)
        }
    }
}

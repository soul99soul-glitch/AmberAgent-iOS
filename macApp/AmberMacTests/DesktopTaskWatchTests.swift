#if DEBUG && canImport(Shared) && !AMBER_MAC_PREVIEW
import XCTest
import SwiftUI
import CryptoKit
@preconcurrency import Shared
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor final class DesktopTaskWatchTests: XCTestCase {
    private typealias Receipt = DesktopWatchReceipt
    private let job = DesktopWatchBinding(requirement: "跟进这次 Synara 开发", hubID: "codex:hub", workItemID: "work:1",
        threadIDs: ["codex:a", "codex:b"], targetVersion: "abc123", regression: "切换会话", observationSeconds: 60)

    @MainActor private final class Synara: DesktopWatchSource {
        var now = Date(timeIntervalSince1970: 1800000000)
        var offline = false
        var reads = 0
        var value = Receipt(workItemID: "work:1", ownerDeviceID: "mac", revision: 1, hub: .running,
                            threads: ["codex:a": .running, "codex:b": .running], attempt: "build-1")
        var requests: [Receipt.Request] = []
        var notes: [String?] = []
        func receipt(for job: DesktopWatchBinding) -> Receipt? {
            reads += 1
            return offline ? nil : value
        }
        func enqueue(_ request: Receipt.Request, for watch: DesktopTaskWatch) {
            requests.append(request)
            notes.append(watch.supplement)
        }
        func advance(_ update: (inout Receipt) -> Void) {
            value.revision += 1
            value.acknowledgedRequestID = requests.last?.id
            value.next = nil
            update(&value)
        }
        func proof(version: String = "abc123", regression: String = "切换会话", passed: Bool = true,
                   seconds: Double = 60, errors: Int = 0, attempt: String = "build-1") -> Receipt.Evidence {
            .init(attempt: attempt, installedVersion: version, regression: regression, passed: passed,
                  launchedAt: now.addingTimeInterval(-seconds), observedThrough: now, relatedErrors: errors)
        }
    }

    private final class Model: IOSAgentTextProvider, @unchecked Sendable {
        let lock = NSLock()
        var binding: String
        var ordinary = false
        var resumed = false
        var ask = false
        var write = false
        var resumingQuestion = false
        var workFragment: String?
        private var holdingReport = false
        func holdReport(_ value: Bool) { lock.withLock { holdingReport = value } }
        var mcpServer: UUID?
        var mcpTool = "synara_read_task"
        var mcpWork: String?
        var foregroundPlan: [(String, String)] = []
        private var foregroundStep = 0
        var customHandler: (@Sendable ([String], [String], Int) async throws -> UIMessage?)?
        var holdChat = false
        private var waitingOnChat = false
        var chatPending: Bool { lock.withLock { waitingOnChat } }
        func releaseChat() { lock.withLock { holdChat = false } }
        var waitCount = 1
        private var sentCalls = 0
        private var didDiscover = false
        var backgroundCatalog: [String] = []
        var backgroundTaskWatchSchema: String?
        private var requests: [[String]] = []
        var calls: [[String]] { lock.withLock { requests } }
        init(_ job: DesktopWatchBinding) throws {
            binding = String(decoding: try JSONEncoder().encode(job), as: UTF8.self)
        }
        func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
            let users = messages.filter { $0.role == .user }.flatMap { $0.parts.compactMap { ($0 as? UIMessagePart.Text)?.text } }
            let callNumber = lock.withLock { requests.append(users); return requests.count }
            let first = callNumber == 1
            let bridge = DesktopProviderBridge.shared
            let answer: UIMessage
            if let customHandler, let scripted = try await customHandler(users, params.tools.map(\.name), callNumber) {
                answer = scripted
            } else if !foregroundPlan.isEmpty, users.contains(where: { $0.contains("聊聊周末") }) {
                if lock.withLock({ foregroundStep == 1 && holdChat }) {
                    lock.withLock { waitingOnChat = true }
                    while lock.withLock({ holdChat }) { try await Task.sleep(for: .milliseconds(10)) }
                }
                let index = lock.withLock { let i = foregroundStep; foregroundStep += 1; return i }
                if foregroundPlan.indices.contains(index) {
                    let call = foregroundPlan[index]
                    answer = try bridge.toolInvocation(callId: "chat-\(index)", name: call.0, arguments: call.1)
                } else {
                    answer = try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant,
                        text: "周末去散步吧。")])).first)
                }
            } else if let server = mcpServer, users.contains(where: { $0.contains("核对 Synara") }),
               !users.contains(where: { $0.contains("主聊测试") }) {
                let step = lock.withLock { () -> Int in
                    if !didDiscover { didDiscover = true; return 0 }
                    sentCalls += 1
                    return sentCalls
                }
                if step == 0 {
                    answer = try bridge.toolInvocation(callId: "find", name: "tool_search",
                                                       arguments: #"{"query":"mcp_call_tool","limit":3}"#)
                } else if step <= waitCount {
                    XCTAssertTrue(params.tools.contains { $0.name == "mcp_call_tool" })
                    let assignment = mcpWork ?? users.first { $0.contains("核对 Synara") } ?? ""
                    answer = try bridge.toolInvocation(callId: "remote-\(step)", name: "mcp_call_tool",
                        arguments: #"{"server_id":"\#(server.uuidString)","name":"\#(mcpTool)","work_text":"\#(assignment)","arguments":{"threadId":"test"}}"#)
                } else {
                    answer = try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "核对结束。")])).first)
                }
            } else if let fragment = workFragment, first {
                answer = try bridge.toolInvocation(callId: "move", name: "task_watch",
                    arguments: try DesktopJSON.encode(["action": "background", "text": fragment]))
            } else if let fragment = workFragment {
                let chat = users.contains { $0.contains("聊聊周末") }
                if !chat {
                    XCTAssertTrue(users.contains { $0.contains(fragment) })
                    while lock.withLock({ holdingReport }) { try await Task.sleep(for: .milliseconds(10)) }
                }
                answer = try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant,
                    text: chat ? "周末去散步吧。" : "报告整理好了。")])).first)
            } else if write && calls.count == 2 {
                lock.withLock {
                    backgroundCatalog = params.tools.map(\.name)
                    backgroundTaskWatchSchema = params.tools.first(where: { $0.name == "task_watch" })?.description_
                }
                answer = try bridge.toolInvocation(callId: "write", name: "workspace_file_write",
                    arguments: #"{"path":"approved.txt","content":"only once"}"#)
            } else if ask && (calls.count == 2 || (first && resumingQuestion)) {
                answer = try bridge.toolInvocation(callId: "choice", name: "ask_user", arguments: #"{"question":"只批准当前步骤？"}"#)
            } else if resumed {
                answer = try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "恢复后的结果")])).first)
            } else if first && ordinary {
                let request = try XCTUnwrap(users.last { !$0.contains("[引用索引") })
                answer = try bridge.toolInvocation(callId: "move", name: "task_watch",
                    arguments: try DesktopJSON.encode(["action": "background", "text": request]))
            } else if first {
                XCTAssertTrue(params.tools.contains { $0.name == "task_watch" })
                answer = try bridge.toolInvocation(callId: "handoff", name: "task_watch",
                    arguments: #"{"action":"start","binding":\#(binding)}"#)
            } else {
                if users.last?.contains("等我停止") == true || (ordinary && !ask && calls.count == 2) { try await Task.sleep(for: .seconds(30)) }
                answer = try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "收到")])).first)
            }
            return MessageChunk(id: UUID().uuidString, model: "mock", choices: [
                UIMessageChoice(index: 0, delta: nil, message: answer, finishReason: answer.parts.contains { $0 is UIMessagePart.Tool } ? "tool_calls" : "stop")
            ], usage: nil)
        }
    }

    @MainActor private final class Fixture {
        let root: URL
        let defaults: UserDefaults
        let source: Synara
        let tasks: DesktopAgentTasks
        let service: DesktopTaskWatches
        let workspace: DesktopWorkspace
        let model: Model
        let channel: Channel
        let scheduler: DesktopScheduler
        let origin: UUID

        init(_ job: DesktopWatchBinding, root: URL, source: Synara, origin: UUID = UUID(),
             plain: Bool = false) throws {
            self.root = root
            self.source = source
            self.origin = origin
            defaults = UserDefaults(suiteName: "watch.tests.\(UUID())")!
            let credentials = DesktopMemoryCredentials()
            let settings = DesktopSettings(defaults: defaults, credentials: credentials)
            var config = try XCTUnwrap(settings.selectedProvider)
            config.models = [DesktopModelConfiguration(modelID: "mock")]
            config.selectedModelID = config.models[0].id
            config.baseURL = "https://example.invalid/v1"
            try settings.saveProvider(config, apiKey: "test")
            tasks = DesktopAgentTasks(directory: root.appendingPathComponent("journal"), defaults: defaults)
            tasks.toolsEnabled = !plain
            let files = DesktopWorkspaceFiles(directory: root.appendingPathComponent("workspaces"),
                                               locationsFile: root.appendingPathComponent("locations.json"))
            let text = DesktopKMPProvider()
            let channel = Channel(root: root)
            self.channel = channel
            let manager = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials),
                                            transportFactory: { _ in channel })
            let provider = DesktopAgentProvider(text: text, tasks: tasks, files: files,
                knowledge: DesktopKnowledgeStore(directory: root.appendingPathComponent("knowledge")),
                mcp: manager,
                collaborations: DesktopCollaborations(settings: settings, provider: text),
                searchSettings: DesktopSearchSettings(defaults: defaults, credentials: credentials))
            model = try Model(job)
            provider.testTransport = model
            let chat = DesktopConversation(id: origin, title: "主聊")
            workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([chat]),
                provider: plain ? Plain() : provider, initialConversations: [chat], files: files, agentTasks: tasks, mcp: manager)
            workspace.maxConcurrentTasks = 1
            workspace.maxTotalConcurrentTasks = 1
            let schedules = root.appendingPathComponent("schedules")
            scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: schedules), defaults: defaults,
                runner: { _, _ in fatalError("A watch must never spawn a schedule") }, clock: { source.now }, timerEnabled: false)
            workspace.scheduler = scheduler
            provider.controlWorkspace = workspace
            provider.scheduler = scheduler
            service = DesktopTaskWatches(directory: schedules, deviceID: "mac", tasks: tasks, source: source, clock: { source.now })
            workspace.attachTaskWatches(service)
        }

        func prepareMCP(_ name: String) async throws {
            let server = DesktopMCPServer(name: "Synara", transport: .stdio, command: "/test", arguments: ["mcp", "serve"])
            try workspace.mcp.store.upsert(server)
            try await workspace.mcp.connect(id: server.id)
            model.mcpServer = server.id
            model.mcpTool = name
        }

        func send(_ text: String) {
            workspace.draft = text
            workspace.send()
        }
    }

    private final class Plain: DesktopTextProvider {
        func start(configuration: DesktopProviderConfiguration, apiKey: String,
                   messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration { DesktopGeneration() }
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage],
                   responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration { DesktopGeneration() }
    }

    private func fixture(plain: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amber-watch-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture(job, root: root, source: Synara(), plain: plain)
        await fixture.scheduler.waitUntilLoaded()
        await fixture.tasks.waitUntilLoaded()
        return fixture
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(4)
        while !condition() && Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testAutomaticHandoffReleasesOnlySlotAndThreeMainTurnsStayIsolated() async throws {
        let f = try await fixture()
        f.send(job.requirement)
        try await wait { f.workspace.activeTasks.isEmpty && !f.service.watches.isEmpty }
        let watch = try XCTUnwrap(f.service.watches.first)
        XCTAssertEqual(f.model.calls.count, 1, "no model polling after takeover")
        XCTAssertNotEqual(watch.sessionID, f.origin)
        XCTAssertTrue(f.workspace.canStartNewTaskImmediately(in: f.origin))
        XCTAssertEqual(f.workspace.selectedConversation?.messages.map(\.role), [.user])
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == watch.id })?.conversationID, watch.sessionID)
        try f.service.control(.supplement, id: watch.id, text: "只在后台保留")
        await f.workspace.insights.waitUntilLoaded(f.origin)
        try await wait { f.workspace.canStartNewTopic }
        f.workspace.startNewTopic()
        for turn in 1...3 {
            f.send("另一个话题 \(turn)")
            try await wait { f.workspace.activeTasks.isEmpty && f.model.calls.count == turn + 1 }
            let userTurns = try XCTUnwrap(f.model.calls.last).filter { !$0.contains("[引用索引") }
            XCTAssertEqual(userTurns.filter { $0.hasPrefix("另一个话题") }, (1...turn).map { "另一个话题 \($0)" })
            XCTAssertFalse(f.model.calls.last?.contains(where: { $0.contains("只在后台保留") || $0.contains(self.job.requirement) }) ?? true)
            XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
            XCTAssertNil(f.workspace.selectedSupplementRunID)
            XCTAssertEqual(f.service.watches.first?.supplement, "只在后台保留")
        }
        XCTAssertTrue(f.service.hasActive)
        XCTAssertTrue(f.source.requests.isEmpty)
    }

    func testStopMainGenerationDoesNotStopBackground() async throws {
        let f = try await fixture()
        let watch = try await f.service.start(job, origin: f.origin)
        // Use a non-tool second turn to keep the foreground generation in flight.
        f.send(job.requirement)
        try await wait { f.workspace.activeTasks.isEmpty && !f.model.calls.isEmpty }
        f.send("等我停止")
        try await wait { f.model.calls.count == 2 }
        f.workspace.stop()
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertTrue(f.service.hasActive)
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == watch.id })?.status, .running)
        f.source.advance { $0.hub = .finished }
        let gateway = f.root.appendingPathComponent("registry.json")
        var registry = Registry()
        var event = GatewayEvent(agent: .codex, kind: .promptSubmit, sessionId: "unrelated", timestamp: f.source.now, origin: .host)
        event.host = "Synara"
        _ = registry.ingest(event, config: GatewayConfig(), now: f.source.now, presence: { Presence(screenLocked: false, idleSeconds: 0) })
        try GatewayJSON.encoder().encode(registry).write(to: gateway)
        let events = DesktopScheduleTriggers(scheduler: f.scheduler, registryURL: gateway)
        events.registryChanged()
        XCTAssertEqual(f.service.watches.first?.phase, .working)
        var hub = GatewayEvent(agent: .codex, kind: .promptSubmit, sessionId: "hub", timestamp: f.source.now, origin: .host)
        hub.host = "Synara"
        _ = registry.ingest(hub, config: GatewayConfig(), now: f.source.now, presence: { Presence(screenLocked: false, idleSeconds: 0) })
        registry.sessions[job.hubID]?.state = .completed
        try GatewayJSON.encoder().encode(registry).write(to: gateway)
        try FileManager.default.setAttributes([.modificationDate: f.source.now], ofItemAtPath: gateway.path)
        events.registryChanged()
        XCTAssertEqual(f.service.watches.first?.phase, .children)
    }

    func testTargetedStopIgnoresLateApprovalAndEventsWithoutCancellingOriginal() async throws {
        let f = try await fixture()
        f.source.value.next = .init(id: "install", action: .update, requiresApproval: false)
        let watch = try await f.service.start(job, origin: f.origin)
        try await wait { f.tasks.records.first?.approval != nil }
        let call = try XCTUnwrap(f.tasks.records.first?.approval?.id)
        let pending = f.tasks.decide(runID: watch.id, toolID: call, allow: true)
        try f.service.control(.stop, id: watch.id)
        _ = await pending?.value
        f.source.advance { $0.next = .init(id: "repair", action: .repair, requiresApproval: false) }
        f.service.tick(event: true)
        try await wait { f.tasks.records.first?.status == .cancelled }
        XCTAssertEqual(f.service.watches.first?.phase, .stopped)
        XCTAssertEqual(f.source.value.hub, .running)
        XCTAssertTrue(f.source.requests.isEmpty)
        XCTAssertNil(f.service.nextCheck)
    }

    func testSelfUpdateRestartReusesTaskIDAndNeverRedispatchesUnknownRequest() async throws {
        let f = try await fixture()
        f.source.value.next = .init(id: "only-dispatch", action: .dispatch, requiresApproval: false)
        let item = try await f.service.start(job, origin: f.origin)
        XCTAssertEqual(f.source.requests.map(\.id), ["only-dispatch"])
        f.service.shutdown()
        f.tasks.cancelAll(except: [item.id])
        f.source.offline = true
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        await next.scheduler.waitUntilLoaded()
        await next.service.restore()
        XCTAssertTrue(next.scheduler.tasks.isEmpty)
        XCTAssertTrue(next.scheduler.unreadableFiles.isEmpty)
        XCTAssertEqual(next.service.watches.first?.id, item.id)
        XCTAssertEqual(next.service.watches.first?.sessionID, item.sessionID)
        XCTAssertEqual(next.service.watches.first?.phase, .offline)
        next.source.offline = false
        next.service.tick(event: true)
        XCTAssertEqual(next.source.requests.count, 1)
        next.source.advance { $0.hub = .finished }
        next.service.tick(event: true)
        XCTAssertEqual(next.service.watches.first?.phase, .children)
        XCTAssertEqual(next.source.requests.count, 1)
    }

    func testHubEndsBeforeChildrenFailureRepairBuildUpdateAndRevalidation() async throws {
        let f = try await fixture()
        let watch = try await f.service.start(job, origin: f.origin)
        func step(_ update: (inout Receipt) -> Void) {
            f.source.advance(update)
            f.service.tick(event: true)
            f.service.tick(event: true)
        }
        step { $0.hub = .finished }
        XCTAssertEqual(f.service.watches.first?.phase, .children)
        try await wait { f.workspace.selectedConversation?.messages.count == 1 }
        step {
            $0.threads["codex:a"] = .failed
            $0.next = .init(id: "r", action: .repair, requiresApproval: false)
        }
        XCTAssertEqual(f.service.watches.first?.phase, .failed)
        try await wait { f.service.watches.first?.pendingNotice == nil }
        XCTAssertEqual(f.source.requests.map(\.action), [.repair])
        try f.service.control(.supplement, id: watch.id, text: "检查回归路径")
        step {
            $0.threads = ["codex:a": .finished, "codex:b": .finished]
            $0.attempt = "build-2"
            $0.next = .init(id: "b", action: .build, requiresApproval: false)
        }
        XCTAssertEqual(f.source.notes.last!, "检查回归路径")
        XCTAssertEqual(f.service.watches.first?.phase, .acceptance)
        step { $0.next = .init(id: "u", action: .update, requiresApproval: false) }
        try await wait { f.tasks.records.first?.approval != nil }
        let record = try XCTUnwrap(f.tasks.records.first)
        let approval = try XCTUnwrap(record.approval)
        XCTAssertFalse(f.tasks.canExtendApproval(record))
        XCTAssertEqual(record.id, watch.id)
        XCTAssertTrue(approval.arguments.contains(job.targetVersion))
        XCTAssertEqual(f.source.requests.map(\.action), [.repair, .build])
        XCTAssertNil(f.tasks.decide(runID: watch.id, toolID: "other", allow: true))
        let allowed = await f.tasks.decide(runID: watch.id, toolID: approval.id, allow: true)?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.source.requests.count == 3 }
        step {
            $0.evidence = f.source.proof()
            $0.next = .init(id: "v", action: .verify, requiresApproval: false)
        }
        XCTAssertEqual(f.service.watches.first?.phase, .acceptance, "old build evidence must not carry over")
        step { $0.evidence = f.source.proof(attempt: "build-2") }
        XCTAssertEqual(f.source.requests.map(\.action), [.repair, .build, .update, .verify])
        XCTAssertEqual(f.service.watches.first?.phase, .verified)
        f.source.now.addTimeInterval(16)
        f.scheduler.tick()
        try await wait { f.service.watches.first?.pendingNotice == nil }
        let messages = try XCTUnwrap(f.workspace.selectedConversation?.messages)
        XCTAssertTrue(messages.allSatisfy { $0.role == .assistant && $0.state == .complete })
        XCTAssertEqual(messages.filter { $0.text.contains("均已通过") }.count, 1)
        XCTAssertTrue(f.model.calls.isEmpty)
        XCTAssertTrue(f.workspace.activeTasks.isEmpty)
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
    }

    func testMissingOrMismatchedEvidenceNeverCompletes() {
        let s = Synara()
        s.value.hub = .finished
        s.value.threads = ["codex:a": .finished, "codex:b": .finished]
        func phase(_ evidence: Receipt.Evidence?) -> DesktopTaskWatch.Phase {
            s.value.evidence = evidence
            return s.value.phase(for: job, now: s.now)
        }
        for proof in [nil, s.proof(version: "wrong"), s.proof(regression: "unrelated"),
                      s.proof(seconds: 59), s.proof(attempt: "old")] {
            XCTAssertEqual(phase(proof), .acceptance)
        }
        XCTAssertEqual(phase(s.proof(errors: 1)), .failed)
        XCTAssertEqual(phase(s.proof(passed: false)), .failed)
        XCTAssertEqual(phase(s.proof()), .verified)
        s.value.threads["codex:b"] = nil
        XCTAssertEqual(phase(s.proof()), .children)
        s.value.threads["codex:a"] = .permission
        XCTAssertEqual(phase(s.proof()), .permission)
    }

    func testNoChangeEventsAndBackoffHaveZeroModelCallsAndZeroBubbles() async throws {
        let f = try await fixture()
        let watch = try await f.service.start(job, origin: f.origin)
        let reads = f.source.reads
        f.scheduler.tick()
        XCTAssertEqual(f.source.reads, reads)
        for delay in [15, 30, 60, 120, 240, 300] {
            XCTAssertEqual(f.service.nextCheck, f.source.now.addingTimeInterval(Double(delay)))
            f.source.now.addTimeInterval(Double(delay))
            f.scheduler.tick()
        }
        for _ in 0..<10 { f.service.tick(event: true) }
        XCTAssertEqual(f.model.calls.count, 0)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.count, 0)
        XCTAssertNil(f.service.watches.first?.pendingNotice)
        XCTAssertEqual(f.service.watches.first, watch)
        XCTAssertTrue(f.source.requests.isEmpty)
        let duplicate = try await f.service.start(job, origin: f.origin)
        XCTAssertEqual(duplicate.id, watch.id)
        XCTAssertEqual(f.tasks.records.count, 1)
    }

    func testPauseResumeSourceCancellationAndOwnerConflict() async throws {
        let f = try await fixture()
        let item = try await f.service.start(job, origin: f.origin)
        try f.service.control(.pause, id: item.id)
        f.source.advance { $0.hub = .finished }
        f.service.tick(event: true)
        XCTAssertEqual(f.service.watches.first?.phase, .working)
        XCTAssertNil(f.service.nextCheck)
        try f.service.control(.resume, id: item.id)
        XCTAssertEqual(f.service.watches.first?.phase, .children)
        f.source.advance { $0.hub = .cancelled }
        f.service.tick(event: true)
        XCTAssertEqual(f.service.watches.first?.phase, .cancelled)
        XCTAssertThrowsError(try f.service.control(.resume, id: item.id))
        let other = try await fixture()
        other.source.value = .init(workItemID: job.workItemID, ownerDeviceID: "another", revision: 1,
                                   hub: .running, threads: [:])
        do {
            _ = try await other.service.start(job, origin: other.origin)
            XCTFail("must not take someone else's work")
        } catch { XCTAssertTrue(error.localizedDescription.contains("负责人")) }
        XCTAssertTrue(other.service.watches.isEmpty)
        XCTAssertTrue(other.source.requests.isEmpty)
    }

    func testHandoffFailureSurfacesOnceWithoutReplay() async throws {
        let f = try await fixture()
        f.source.offline = true
        f.send(job.requirement)
        try await wait { !f.model.calls.isEmpty && f.workspace.activeTasks.isEmpty }
        XCTAssertEqual(f.model.calls.count, 1)
        XCTAssertTrue(f.tasks.errorMessage?.contains("接管未确认") == true)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.map(\.role), [.user])
        XCTAssertEqual(f.tasks.records.first(where: { $0.executionSource == .chat })?.status, .failed)
        XCTAssertTrue(f.service.watches.isEmpty)
        XCTAssertTrue(f.source.requests.isEmpty)
    }

    func testWatchCardRendersAndGatewayNeverInfersAcceptanceFromSessionEnd() async throws {
        let f = try await fixture()
        var records: [SessionRecord] = []
        let gateway = DesktopSynaraWatchSource(deviceID: "mac") { records }
        XCTAssertNil(gateway.receipt(for: job))
        var registry = Registry()
        for id in ["hub", "a", "b"] {
            var event = GatewayEvent(agent: .codex, kind: .promptSubmit, sessionId: id, timestamp: f.source.now, origin: .host)
            event.host = "Synara"
            _ = registry.ingest(event, config: GatewayConfig(), now: f.source.now, presence: { Presence(screenLocked: false, idleSeconds: 0) })
            var record = try XCTUnwrap(registry.sessions["codex:" + id])
            record.state = .completed
            records.append(record)
        }
        f.source.value = try XCTUnwrap(gateway.receipt(for: job))
        let watch = try await f.service.start(job, origin: f.origin)
        XCTAssertEqual(watch.phase, .acceptance)
        let row = try XCTUnwrap(f.workspace.inspectorRuns.first { $0.id == watch.id })
        let view = DesktopInspectorTaskRow(item: row, workspace: f.workspace, focus: {}).frame(width: 310).padding()
        let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
        XCTAssertGreaterThan(image.size.height, 90)
        let attachment = XCTAttachment(image: image)
        attachment.name = "watch-card"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testNoSuccessfulReportUntilPendingActionAcknowledgedAndNoStaleReplay() async throws {
        let f = try await fixture()
        f.source.value.next = .init(id: "verify", action: .verify, requiresApproval: false)
        _ = try await f.service.start(job, origin: f.origin)
        f.source.advance {
            $0.hub = .finished
            $0.threads = ["codex:a": .finished, "codex:b": .finished]
            $0.evidence = f.source.proof()
            $0.acknowledgedRequestID = nil
        }
        f.service.tick(event: true)
        XCTAssertEqual(f.service.watches.first?.phase, .acceptance)
        f.source.value.revision = 1
        f.source.value.acknowledgedRequestID = "verify"
        f.service.tick(event: true)
        XCTAssertEqual(f.service.watches.first?.phase, .acceptance)
        f.source.value.revision = 3
        f.service.tick(event: true)
        XCTAssertEqual(f.service.watches.first?.phase, .verified)
        XCTAssertEqual(f.source.requests.count, 1)
    }

    func testScopedApprovalDenialAndBudgetDoNotRetryOrBlockChat() async throws {
        let f = try await fixture()
        f.source.value.next = .init(id: "u", action: .update, requiresApproval: true)
        let watch = try await f.service.start(job, origin: f.origin)
        try await wait { f.tasks.records.first?.approval != nil }
        XCTAssertTrue(f.workspace.canStartNewTaskImmediately(in: f.origin))
        _ = await f.tasks.decide(runID: watch.id, allow: false)?.value
        try await wait { f.service.watches.first?.denied == "u" }
        f.service.tick(event: true)
        XCTAssertTrue(f.source.requests.isEmpty)
        XCTAssertNil(f.tasks.records.first?.approval)
        for i in 1...3 {
            f.source.advance {
                $0.threads["codex:a"] = .failed
                $0.next = .init(id: "repair-\(i)", action: .repair, requiresApproval: false)
            }
            f.service.tick(event: true)
        }
        XCTAssertEqual(f.source.requests.map(\.id), ["repair-1", "repair-2"])
        f.source.now.addTimeInterval(86401)
        f.scheduler.tick()
        XCTAssertEqual(f.service.watches.first?.phase, .expired)
    }

    func testBusyMainChatDelaysFinalBriefWithoutSteeringOrFocusing() async throws {
        let f = try await fixture()
        f.send(job.requirement)
        try await wait { !f.service.watches.isEmpty && f.workspace.activeTasks.isEmpty }
        f.send("等我停止")
        try await wait { f.model.calls.count == 2 }
        let token = try XCTUnwrap(f.workspace.activeTasks.keys.first)
        let count = f.workspace.selectedConversation?.messages.count
        f.source.advance {
            $0.hub = .finished
            $0.threads = ["codex:a": .finished, "codex:b": .finished]
            $0.evidence = f.source.proof()
        }
        f.service.tick(event: true)
        try await wait { f.tasks.records.contains { $0.executionSource == .background && $0.status == .completed } }
        XCTAssertEqual(f.workspace.activeTasks.keys.first, token)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.count, count)
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
        f.workspace.stop()
        try await wait { !f.workspace.chatSyncBusy(f.origin) }
        f.workspace.draft = "尚未发送"
        f.source.now.addTimeInterval(16)
        f.scheduler.tick()
        try await wait { f.service.watches.first?.pendingNotice == nil }
        XCTAssertEqual(f.workspace.selectedID, f.origin)
        XCTAssertEqual(f.workspace.draft, "尚未发送")
        XCTAssertEqual(f.model.calls.count, 2)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.last?.role, .assistant)
        XCTAssertTrue(f.workspace.selectedConversation?.messages.last?.text.contains("均已通过") == true)
    }
    func testOrdinaryTaskMovesDuringToolLoopAndOnlyReceivesTargetedSupplement() async throws {
        let f = try await fixture()
        f.model.ordinary = true
        f.send("普通耗时")
        try await wait { f.workspace.activeTasks.isEmpty && f.model.calls.count == 2 }
        let task = try XCTUnwrap(f.tasks.records.first(where: { $0.background != nil }))
        XCTAssertNotEqual(task.conversationID, f.origin)
        XCTAssertEqual(f.workspace.inspectorRuns.first?.id, task.id)
        XCTAssertTrue(f.workspace.canStartNewTaskImmediately(in: f.origin))
        try await f.workspace.controlBackground(task.id, action: .pause)
        XCTAssertTrue(f.tasks.records.first(where: { $0.id == task.id })?.background?.paused == true)
        f.send("另聊")
        try await wait { f.workspace.activeTasks.isEmpty && f.model.calls.count == 3 }
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
        try await f.workspace.controlBackground(task.id, action: .resume)
        try await f.workspace.controlBackground(task.id, action: .supplement, text: "定向消息")
        try await wait { f.model.calls.count == 4 }
        XCTAssertTrue(f.model.calls.last?.contains("定向消息") == true)
        XCTAssertFalse(f.model.calls.last?.contains("另聊") == true)
        try await wait { f.workspace.backgroundGenerations.isEmpty }
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == task.id })?.status, .completed)
        XCTAssertEqual(f.tasks.records.filter { $0.background != nil }.count, 1)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("定向消息") } == true)
    }

    func testMidStreamTransferKeepsOriginalRunAndScopedStop() async throws {
        let f = try await fixture()
        f.send(job.requirement)
        try await wait { !f.service.watches.isEmpty && f.workspace.activeTasks.isEmpty }
        f.send("等我停止")
        try await wait { f.model.calls.count == 2 }
        let token = try XCTUnwrap(f.workspace.activeTasks.keys.first)
        let original = try XCTUnwrap(f.workspace.activeTasks[token]?.run)
        let first = try XCTUnwrap(f.workspace.activeTasks[token]?.initialAssistantID)
        let visible = DesktopMessage(id: first, role: .assistant, text: "这条已交付。", state: .complete)
        f.workspace.apply([.transcript([visible, DesktopMessage(role: .assistant, text: "", state: .streaming)])],
                          for: f.origin, token: token)
        let id = try await f.workspace.detachToBackground(token)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.first(where: { $0.id == first })?.text, visible.text)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains(where: { $0.state == .streaming }) == true)
        XCTAssertTrue(f.workspace.backgroundGenerations[id] === original)
        XCTAssertEqual(f.model.calls.count, 2)
        XCTAssertTrue(f.workspace.activeTasks.isEmpty)
        f.workspace.stop()
        XCTAssertNotNil(f.workspace.backgroundGenerations[id])
        try await f.workspace.controlBackground(id, action: .stop)
        try await wait { f.workspace.backgroundGenerations[id] == nil }
        XCTAssertTrue(f.service.hasActive)
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == id })?.status, .cancelled)
    }
    func testOrdinaryRestartKeepsOriginalJournalAndDoesNotReissueUnknownTools() async throws {
        let f = try await fixture()
        let origin = f.origin
        let session = UUID()
        let id = try await f.tasks.begin(conversationID: session, title: "接续普通任务", source: .background, cancel: {})
        let work = DesktopBackgroundWork(origin: origin, request: "继续汇总", deadline: Date().addingTimeInterval(3600),
                                         maxRounds: 10, tools: true, checkpoint: "已经完成第一步")
        _ = try await f.tasks.journal.change(id) { $0.background = work }
        let unknown = try await f.tasks.begin(conversationID: UUID(), title: "回执未知", source: .background, cancel: {})
        _ = try await f.tasks.journal.change(unknown) {
            $0.background = work
            $0.transactions = [.init(id: "unsure", name: "terminal_exec", argsDigest: "digest", effect: "sideEffect", state: "started")]
        }
        let next = try Fixture(job, root: f.root, source: f.source, origin: origin)
        next.model.resumed = true
        await next.workspace.restoreBackgroundTasks()
        try await wait { next.tasks.records.first(where: { $0.id == id })?.status == .completed }
        XCTAssertEqual(next.model.calls.count, 1)
        XCTAssertEqual(next.tasks.records.first(where: { $0.id == id })?.conversationID, session)
        XCTAssertEqual(next.tasks.records.first(where: { $0.id == unknown })?.status, .outcomeUnknown)
        XCTAssertTrue(next.workspace.activeTasks.isEmpty)
    }

    @MainActor private final class Channel: IOSMcpHTTPTransport {
        var root: URL
        var messages: [[String: String]] = []
        var beforeRead: (() async throws -> Void)?
        var workerState = "working"
        var suppliesOwnership = false
        var rejectSend = false
        var malformedReply = false
        var failNextRead = false
        var proof: DesktopWatchAcceptance?
        var cursors: [String] = []
        var reads = 0
        var version = 1
        var sends: [String] = []
        var project = "project"
        var includeReadOnlyHints = false
        var afterSend: (@MainActor (String) -> Void)?
        init(root: URL) { self.root = root }
        func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            let result: [String: Any]
            switch payload["method"] as? String {
            case "initialize":
                result = ["protocolVersion": "2025-11-25", "capabilities": [:], "serverInfo": ["name": "test", "version": "1"]]
            case "tools/list":
                if includeReadOnlyHints {
                    result = ["tools": [
                        ["name": "synara_overview", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]],
                        ["name": "synara_read_task", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]],
                        ["name": "synara_wait_for_task", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]],
                        ["name": "synara_send_message", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": false]],
                        ["name": "synara_unknown_tool", "inputSchema": ["type": "object"]]
                    ]]
                } else {
                    result = ["tools": ["synara_read_task", "synara_wait_for_task", "synara_send_message"].map { ["name": $0, "inputSchema": ["type": "object"]] }]
                }
            case "tools/call":
                let params = try XCTUnwrap(payload["params"] as? [String: Any])
                let args = try XCTUnwrap(params["arguments"] as? [String: Any])
                let toolName = params["name"] as? String ?? ""
                var body: [String: Any]
                if toolName == "synara_overview" || toolName == "synara_unknown_tool" {
                    reads += 1
                    body = ["tool": toolName, "projects": [["id": project]]]
                } else if toolName == "synara_send_message" {
                    let id = try XCTUnwrap(args["threadId"] as? String)
                    let key = try XCTUnwrap(args["requestId"] as? String)
                    XCTAssertEqual(id, "codex:hub")
                    if rejectSend { throw IOSMcpClientError.rpcError("denied") }
                    XCTAssertFalse(sends.contains(key))
                    sends.append(key)
                    afterSend?(key)
                    let messageID = "external:\(UUID()):message"
                    if !malformedReply {
                        messages.append(["messageId": messageID, "role": "user", "text": args["message"] as? String ?? ""])
                    }
                    body = malformedReply ? [:] : ["threadId": id, "messageId": messageID]
                } else {
                    let id = try XCTUnwrap(args["threadId"] as? String)
                    XCTAssertTrue(["synara_read_task", "synara_wait_for_task"].contains(toolName))
                    let hub = id == "codex:hub"
                    reads += 1
                    try await beforeRead?()
                    if failNextRead { failNextRead = false; throw IOSMcpClientError.invalidResponse }
                    if let cursor = args["cursor"] as? String { cursors.append(cursor) }
                    let end = (args["cursor"] as? String).flatMap(Int.init) ?? messages.count
                    let start = max(0, end - (args["messageLimit"] as? Int ?? 1))
                    let rows: [[String: Any]] = messages[start..<end].map { ["messageId": $0["messageId"]!, "role": $0["role"]!,
                                                               "text": $0["text"]!, "truncated": false] }
                    body = ["threadId": id, "projectId": project, "status": hub ? "idle" : workerState,
                            "latestTurnState": "completed", "archived": false, "envMode": "worktree",
                            "worktreePath": root.appendingPathComponent(id).path,
                            "updatedAt": Date(timeIntervalSince1970: Double(1798500000 + version * 1000 + reads)).ISO8601Format(),
                            "messages": hub ? rows : []]
                    if hub && start > 0 { body["nextCursor"] = String(start) }
                    if !hub {
                        body["creationSource"] = "synara_mcp"
                        if suppliesOwnership {
                            body["sourceThreadId"] = "codex:hub"
                            body["workItemId"] = "work:1"
                        }
                    }
                }
                let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
                result = ["content": [["type": "text", "text": text]]]
            default: throw IOSMcpClientError.invalidResponse
            }
            return IOSMcpHTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject:
                ["jsonrpc": "2.0", "id": payload["id"]!, "result": result]))
        }
        func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            IOSMcpHTTPResponse(status: 202)
        }
    }

    private func paired(_ f: Fixture, ownership: Bool = true) async throws
        -> (Channel, DesktopMCPManager, DesktopSynaraWatchMCP, DesktopWatchBinding) {
        let channel = Channel(root: f.root)
        channel.suppliesOwnership = ownership
        let store = DesktopMCPStore(defaults: f.defaults, credentials: DesktopMemoryCredentials())
        let server = DesktopMCPServer(name: "synara-external", transport: .stdio, command: "/test", arguments: ["mcp", "serve"])
        try store.upsert(server)
        let manager = DesktopMCPManager(store: store, transportFactory: { _ in channel })
        try await manager.connect(id: server.id)
        let external = DesktopSynaraWatchMCP(manager: manager, deviceID: "mac", clock: { f.source.now },
                                              verification: { _, _ in channel.proof })
        f.service.external = external
        var binding = job
        binding.mcpServerID = server.id
        binding.projectID = channel.project
        return (channel, manager, external, binding)
    }

    func testPairedMCPClaimRepairAndAcceptanceRequireMatchingInstalledBytes() async throws {
        let f = try await fixture()
        let (channel, manager, external, binding) = try await paired(f)
        let item = try await f.service.start(binding, origin: f.origin)
        try await wait { f.tasks.records.first?.approval != nil }
        XCTAssertTrue(channel.sends.isEmpty)
        _ = await f.tasks.decide(runID: item.id, allow: true)?.value
        try await wait { channel.sends.count == 1 }
        f.service.tick(event: true)
        try await wait { f.service.watches.first?.awaitingReceipt == nil && f.service.watches.first?.phase == .children }
        for _ in 0..<130 {
            channel.messages.append(["role": "assistant", "text": "progress", "messageId": UUID().uuidString])
        }
        let second = DesktopSynaraWatchMCP(manager: manager, deviceID: "second")
        let other = try await second.read(item)
        XCTAssertEqual(other.ownerDeviceID, "mac")
        XCTAssertFalse(channel.cursors.isEmpty)
        XCTAssertNil(other.next)
        channel.workerState = "error"
        channel.version = 2
        f.service.tick(event: true)
        let changed = try await external.read(item)
        XCTAssertEqual(changed.next?.action, .repair)
        try await wait { f.tasks.records.first?.approval?.reason.contains("修复") == true }
        XCTAssertEqual(f.service.watches.first?.phase, .failed, f.service.watches.first?.summary ?? "")
        XCTAssertNil(f.service.errorMessage)
        _ = await f.tasks.decide(runID: item.id, allow: true)?.value
        try await wait { channel.sends.count == 2 }
        channel.workerState = "idle"
        channel.version = 3
        f.service.tick(event: true)
        try await wait { f.service.watches.first?.phase == .acceptance }
        let current = try XCTUnwrap(f.service.watches.first)
        let attempt = try await external.read(current).attempt
        let folder = f.root.appendingPathComponent("codex:a/.amber-watch")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("target version".utf8)
        let fakeHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let fakeReport: [String: Any] = ["workItemID": job.workItemID, "threadIDs": job.threadIDs, "attempt": attempt,
            "buildSHA256": fakeHash, "testsPassed": true, "evidence": try JSONSerialization.jsonObject(with:
                JSONEncoder().encode(f.source.proof(attempt: attempt)))]
        let file = folder.appendingPathComponent("installed")
        try JSONSerialization.data(withJSONObject: fakeReport).write(to: folder.appendingPathComponent("receipt.json"))
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let last = f.root.appendingPathComponent("codex:b/.amber-watch")
        try FileManager.default.createDirectory(at: last.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: last)
        let untrusted = try await external.read(current)
        XCTAssertEqual(untrusted.attempt, attempt)
        XCTAssertNil(untrusted.evidence)
        XCTAssertEqual(untrusted.next?.action, .verify)
        func hostProof(_ executable: URL, _ hash: String, passed: Bool = true) -> DesktopWatchAcceptance {
            .init(binding: binding, installedExecutable: executable, buildSHA256: hash,
                  runningPID: ProcessInfo.processInfo.processIdentifier, runningSHA256: hash,
                  testsPassed: passed, evidence: f.source.proof(attempt: attempt))
        }
        channel.proof = hostProof(file, fakeHash)
        let sameTree = try await external.read(current)
        XCTAssertNil(sameTree.evidence)
        let outside = f.root.appendingPathComponent("text-only")
        try FileManager.default.copyItem(at: file, to: outside)
        channel.proof = hostProof(outside, fakeHash)
        let plain = try await external.read(current)
        XCTAssertNil(plain.evidence)
        let installed = try XCTUnwrap(Bundle.main.executableURL)
        let sha = SHA256.hash(data: try Data(contentsOf: installed)).map { String(format: "%02x", $0) }.joined()
        channel.proof = hostProof(installed, fakeHash)
        let stale = try await external.read(current)
        XCTAssertNil(stale.evidence)
        channel.proof = hostProof(installed, sha, passed: false)
        let failure = try await external.read(current)
        XCTAssertEqual(failure.phase(for: binding, now: f.source.now), .failed)
        XCTAssertEqual(failure.next?.action, .repair)
        channel.proof = hostProof(installed, sha)
        f.service.tick(event: true)
        try await wait { f.service.watches.first?.phase == .verified }
        XCTAssertEqual(channel.sends.count, 2)
        XCTAssertTrue(f.model.calls.isEmpty)
        channel.project = "wrong"
        do { _ = try await external.read(item); XCTFail("wrong project") } catch {}
        await manager.shutdown()
    }
    func testBackgroundQuestionBlocksOnlyItsSessionAndResumesOnce() async throws {
        let f = try await fixture()
        f.model.ordinary = true
        f.model.ask = true
        f.send("整理这次请求")
        try await wait { f.tasks.records.contains { $0.background != nil && $0.status == .waiting } }
        let record = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(record.approval?.id, "choice")
        XCTAssertFalse(f.tasks.canExtendApproval(record))
        XCTAssertTrue(f.workspace.canStartNewTaskImmediately(in: f.origin))
        f.send("主聊继续")
        try await wait { f.workspace.activeTasks.isEmpty && f.model.calls.count == 3 }
        XCTAssertEqual(f.tasks.records.first { $0.id == record.id }?.status, .waiting)
        try await f.workspace.controlBackground(record.id, action: .supplement, text: "定向问答补充")
        let allowed = await f.tasks.decide(runID: record.id, toolID: "choice", allow: true, answer: "同意这一步")?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.workspace.backgroundGenerations.isEmpty && f.model.calls.count == 4 }
        XCTAssertEqual(f.model.calls.last?.filter { $0 == "定向问答补充" }.count, 1)
        let resolved = try await f.tasks.journal.value(record.id)
        XCTAssertEqual(resolved.transactions.first { $0.id == "choice" }?.outcome, "completed")
        XCTAssertFalse(f.model.calls.last?.contains("主聊继续") == true)
        XCTAssertNil(f.tasks.decide(runID: record.id, toolID: "choice", allow: true, answer: "late"))
    }

    func testRevokedBackgroundOutputDoesNotDeliverCachedTailOrReceiveOrdinaryInput() async throws {
        let f = try await fixture(plain: true)
        f.send("整理这份文档")
        let active = try XCTUnwrap(f.workspace.composerFollowupTask)
        f.workspace.apply([.snapshot(text: "已展示", reasoning: "")], for: f.origin, token: active.token)
        let id = try await f.workspace.detachToBackground(active.token)
        XCTAssertNil(f.workspace.composerFollowupTask)
        f.send("新的主聊消息")
        XCTAssertNotEqual(f.workspace.composerFollowupTask?.token, active.token)
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
        f.workspace.backgroundResults[id] = [DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "已展示，不能发出的正文")]
        active.run.permitsAutonomyOutput = { !$0.contains("不能发出") }
        active.run.yield(.complete)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        let record = try await f.tasks.journal.value(id)
        XCTAssertEqual(record.status, .cancelled)
        XCTAssertEqual(record.resultText, "后台任务已停止。")
        XCTAssertFalse(record.background?.notice?.contains("不能发出") == true)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("不能发出") } == true)
        f.workspace.stop()
    }

    func testNonToolStreamingTailSurvivesHandoffAndCompleteWithoutNewSnapshot() async throws {
        let f = try await fixture(plain: true)
        f.send("整理这份文档")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        let text = "已经显示的正文"
        f.workspace.apply([.snapshot(text: text, reasoning: "")], for: f.origin, token: active.token)
        let id = try await f.workspace.detachToBackground(active.token)
        let messages = try XCTUnwrap(f.workspace.selectedConversation?.messages)
        XCTAssertEqual(messages.first { $0.id == active.initialAssistantID }?.text, text)
        XCTAssertEqual(messages.first { $0.id == active.initialAssistantID }?.state, .complete)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.last?.id, active.initialAssistantID)
        active.run.yield(.transcript([DesktopMessage(role: .assistant, text: "")]))
        active.run.yield(.complete)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        let saved = try await f.tasks.journal.value(id)
        XCTAssertEqual(saved.resultText, text)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("未收到") } == true)
    }

    func testImmediateAckAndSameTurnToolContentKeepIDsOnTransfer() async throws {
        for ack in [true, false] {
            let f = try await fixture(plain: true)
            f.send("接手这项工作")
            let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
            if ack {
                f.workspace.applyPublishedImmediateAck("知道了", conversationID: f.origin, token: active.token, isAddition: false)
            } else {
                var reply = DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "进展说明", state: .streaming)
                reply.tools = [.init(id: "call", name: "workspace_file_list", output: "[]")]
                f.workspace.apply([.transcript([reply])], for: f.origin, token: active.token)
            }
            let id = try await f.workspace.detachToBackground(active.token)
            let messages = try XCTUnwrap(f.workspace.selectedConversation?.messages)
            let reply = try XCTUnwrap(messages.first { $0.id == active.initialAssistantID })
            XCTAssertEqual(reply.state, .complete)
            XCTAssertEqual(reply.text, ack ? "知道了" : "进展说明")
            if !ack { XCTAssertEqual(reply.tools.first?.id, "call") }
            XCTAssertEqual(messages.count, 2)
            XCTAssertEqual(messages.last?.id, reply.id)
            try await f.workspace.controlBackground(id, action: .stop)
            try await wait { f.workspace.backgroundConsumers.isEmpty }
        }
    }

    func testTransferredWriteRespectsCautiousSessionAndKeepsBackgroundIsolation() async throws {
        let f = try await fixture()
        f.tasks.trustProfile = .cautious
        f.model.ordinary = true
        f.model.write = true
        f.send("写一份工作记录")
        try await wait { f.tasks.records.contains { $0.background != nil && $0.status == .waiting } }
        let record = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(record.approval?.name, "workspace_file_write")
        XCTAssertFalse(f.tasks.canExtendApproval(record))
        let (catalog, taskWatchSchema) = f.model.lock.withLock { (f.model.backgroundCatalog, f.model.backgroundTaskWatchSchema) }
        XCTAssertFalse(catalog.contains { $0.hasPrefix("mac_ui_") || ["app_config", "data_manage"].contains($0) })
        if let taskWatchSchema {
            XCTAssertTrue(taskWatchSchema.contains(#"action="decision""#), "Background task_watch must be restricted strictly to decision action")
            XCTAssertFalse(taskWatchSchema.contains("start"))
            XCTAssertFalse(taskWatchSchema.contains("stop"))
        }
        let directory = try await f.workspace.files.commandDirectory(conversationID: f.origin)
        let destination = directory.appendingPathComponent("approved.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let other = f.root.appendingPathComponent("switched")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try f.workspace.files.locations.bindExternal(other, to: f.origin)
        try await f.workspace.controlBackground(record.id, action: .supplement, text: "定向写入补充")
        let allowed = await f.tasks.decide(runID: record.id, toolID: "write", allow: true)?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "only once")
        XCTAssertEqual(f.model.calls.last?.filter { $0 == "定向写入补充" }.count, 1)
        let finished = try await f.tasks.journal.value(record.id)
        XCTAssertEqual(finished.transactions.filter { $0.id == "write" }.map(\.outcome), ["completed"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.appendingPathComponent("approved.txt").path))
        XCTAssertEqual(f.tasks.records.first?.status, .completed)
    }

    func testSendAndExplicitQueueDuringHandoffStayOnForegroundRun() async throws {
        let f = try await fixture(plain: true)
        f.send("等待交接")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        f.workspace.beforeHandoffCommit = {
            f.send("连发一")
            XCTAssertEqual(f.workspace.draft, "连发一")
            XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
            XCTAssertEqual(f.workspace.activeTasks.count, 1)
            XCTAssertTrue(f.workspace.queueInstruction(for: active.token))
            f.workspace.draft = "连发二"
            XCTAssertTrue(f.workspace.queueInstruction(for: active.token))
        }
        do { _ = try await f.workspace.detachToBackground(active.token); XCTFail("unexpected takeover") } catch {}
        f.workspace.beforeHandoffCommit = nil
        XCTAssertEqual(f.workspace.instructionQueue.map(\.text), ["连发一", "连发二"])
        XCTAssertTrue(f.workspace.instructionQueue.allSatisfy { $0.runID == active.token })
        XCTAssertNotNil(f.workspace.activeTasks[active.token])
        XCTAssertTrue(f.workspace.backgroundTokens.isEmpty)
        let queued = f.workspace.drainQueuedInstructions(owner: f.origin, token: active.token)
        XCTAssertEqual(queued.map(\.id), f.workspace.instructionQueue.map(\.id))
        XCTAssertTrue(f.tasks.records.allSatisfy { $0.background == nil })
        f.workspace.stop()
    }

    func testStopWhileToolHandoffIsSuspendedRollsBackOriginalJournal() async throws {
        let f = try await fixture()
        f.model.ordinary = true
        f.workspace.beforeHandoffCommit = {
            if let token = f.workspace.activeTasks.keys.first { f.workspace.stopTask(token) }
        }
        f.send("转交期间停止")
        try await wait { f.workspace.activeTasks.isEmpty && f.tasks.records.first?.status == .cancelled }
        f.workspace.beforeHandoffCommit = nil
        let item = try XCTUnwrap(f.tasks.records.first)
        let record = try await f.tasks.journal.value(item.id)
        XCTAssertEqual(record.conversationID, f.origin)
        XCTAssertEqual(record.executionSource, .chat)
        XCTAssertNil(record.background)
        XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("已转到后台") } == true)
    }

    private func terminate(_ f: Fixture, failSave: Bool) async throws {
        let delegate = AmberMacAppDelegate()
        delegate.workspace = f.workspace
        if failSave { f.workspace.unsavedMetadataIDs.insert(UUID()) }
        var answer: Bool?
        delegate.testTerminationReply = { answer = $0 }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        try await wait { answer != nil }
        XCTAssertEqual(answer, !failSave)
        XCTAssertEqual(f.workspace.isTerminating, !failSave)
    }

    func testTerminationRequiresExplicitDiscardOfPendingSupplement() async throws {
        for discard in [false, true] {
            let f = try await fixture(plain: true)
            f.send("in progress")
            f.send("unsent")
            let pending = try XCTUnwrap(f.workspace.selectedQueuedMessages.first)
            let delegate = AmberMacAppDelegate()
            delegate.workspace = f.workspace
            var prompts: [Int] = []
            delegate.confirmDiscardUnsent = { count in prompts.append(count); return discard }
            var answer: Bool?
            delegate.testTerminationReply = { answer = $0 }
            XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
            try await wait { answer != nil }
            XCTAssertEqual(prompts, [1])
            XCTAssertEqual(answer, discard)
            XCTAssertEqual(f.workspace.isTerminating, discard)
            XCTAssertFalse(f.workspace.isGenerating)
            XCTAssertFalse(f.workspace.conversations.flatMap(\.messages).contains { $0.id == pending.id })
            if !discard {
                f.workspace.withdrawQueuedInstruction(pending.id)
                XCTAssertEqual(f.workspace.draft, "unsent")
            }
        }
    }

    func testApplicationShouldTerminateDrainsBackgroundBeforeShutdownAndReopensOriginalID() async throws {
        let f = try await fixture()
        f.model.ordinary = true
        f.send("未完工作")
        try await wait { f.model.calls.count == 2 && !f.workspace.backgroundGenerations.isEmpty }
        let id = try XCTUnwrap(f.workspace.backgroundGenerations.keys.first)
        try await terminate(f, failSave: false)
        XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
        XCTAssertTrue(f.workspace.backgroundTokens.isEmpty)
        let record = try await f.tasks.journal.value(id)
        XCTAssertEqual(record.status, .interrupted)
        XCTAssertNil(record.approval)
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        next.model.resumed = true
        await next.workspace.restoreBackgroundTasks()
        try await wait { next.tasks.records.first?.status == .completed }
        XCTAssertEqual(next.tasks.records.first?.id, id)
        XCTAssertEqual(next.model.calls.count, 1)
    }

    func testCancelledTerminationKeepsAtomicLongResultAndDeliversOnce() async throws {
        let f = try await fixture(plain: true)
        f.send("长报告")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        let id = try await f.workspace.detachToBackground(active.token)
        var last = DesktopMessage(role: .assistant, text: "")
        last.images = [.init(url: "file:///isolated/result.png", name: "结果")]
        let text = String(repeating: "长", count: 4500) + "结尾"
        active.run.yield(.transcript([.init(role: .assistant, text: "第一部分"),
                                      .init(role: .assistant, text: text), last]))
        active.run.yield(.complete)
        try await terminate(f, failSave: true)
        try await wait { f.workspace.backgroundConsumers.isEmpty && f.tasks.records.first?.background?.noticeID == nil }
        let record = try await f.tasks.journal.value(id)
        XCTAssertEqual(record.status, .completed)
        XCTAssertTrue(record.resultText?.contains(text) == true)
        XCTAssertTrue(record.resultText?.contains("第一部分") == true)
        XCTAssertTrue(record.resultText?.hasSuffix("result.png") == true)
        XCTAssertEqual(record.background?.resultDelivered, true)
        XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
        XCTAssertTrue(f.workspace.backgroundTokens.isEmpty)
        await f.workspace.restoreBackgroundTasks()
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.id == id }.count, 1)
        XCTAssertTrue(f.workspace.selectedConversation?.messages.last?.text.contains("完整结果") == true)
    }

    func testOrdinaryInspectorRendersTransferPauseSupplementAndInterruptedResume() async throws {
        let f = try await fixture()
        func render(_ row: DesktopInspectorRun, _ title: String) throws {
            let view = DesktopInspectorTaskRow(item: row, workspace: f.workspace, focus: {}).frame(width: 330).padding()
            let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
            XCTAssertGreaterThan(image.size.height, 80)
            let attachment = XCTAttachment(image: image)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        f.model.resumed = true
        f.send("等我停止")
        try render(XCTUnwrap(f.workspace.inspectorRuns.first), "transfer")
        try await wait { f.workspace.activeTasks.isEmpty }
        f.model.resumed = false
        f.send("等我停止")
        try await wait { f.model.calls.count == 2 }
        let token = try XCTUnwrap(f.workspace.activeTasks.keys.first)
        let id = try await f.workspace.detachToBackground(token)
        try render(XCTUnwrap(f.workspace.inspectorRuns.first), "background")
        try await f.workspace.controlBackground(id, action: .pause)
        let paused = try XCTUnwrap(f.workspace.inspectorRuns.first)
        XCTAssertEqual(paused.inactiveLabel, "后台已暂停")
        try render(paused, "paused")
        try await terminate(f, failSave: false)
        let interrupted = try XCTUnwrap(f.workspace.inspectorRuns.first)
        XCTAssertEqual(interrupted.inactiveLabel, "后台已中断")
        try render(interrupted, "interrupted")
    }



    func testPausedNoticeRestartHasNoDueTimeAndUnrelatedRegistryUpdatesAreIgnored() async throws {
        let f = try await fixture()
        f.service.deliver = { _ in false }
        f.source.value.hub = .finished
        let item = try await f.service.start(job, origin: f.origin)
        XCTAssertNotNil(item.pendingNotice)
        let count = f.source.reads
        f.service.registryChanged(["codex:unrelated"])
        XCTAssertEqual(f.source.reads, count)
        f.service.registryChanged(["codex:b"])
        XCTAssertEqual(f.source.reads, count + 1)
        try f.service.control(.pause, id: item.id)
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        await next.service.restore()
        XCTAssertNil(next.service.nextCheck)
        next.scheduler.tick()
        XCTAssertNil(next.service.nextCheck)
        XCTAssertNotNil(next.service.watches.first?.pendingNotice)
        try next.service.control(.resume, id: item.id)
        XCTAssertNotNil(next.service.nextCheck)
    }

    func testCredentialsRejectedBeforeWatchPersistenceAndRedactedBeforeCheckpointTruncation() async throws {
        let f = try await fixture()
        let secret = "syn_mcp_v1_" + String(repeating: "Z", count: 43)
        let item = try await f.service.start(job, origin: f.origin)
        for value in [secret, #"{"credential":"masked-only-in-test"}"#, "token=TESTONLY123"] {
            XCTAssertThrowsError(try f.service.control(.supplement, id: item.id, text: value))
            let key = DesktopWatchBinding(requirement: "委托", hubID: value, workItemID: "work",
                threadIDs: ["thread"], targetVersion: "1", regression: "test", observationSeconds: 1)
            XCTAssertFalse(key.valid)
        }
        try f.service.control(.supplement, id: item.id, text: "这条补充不回传")
        let response = try await f.workspace.runTaskWatch(.init(action: "status", taskID: item.id, text: nil, binding: nil),
                                                          owner: f.origin, prompt: "")
        XCTAssertFalse(response.contains("这条补充不回传"))
        let masked = DesktopBackgroundWork.redact(#"{"credential":"synthetic value"}"#)
        XCTAssertFalse(masked.contains("value"))
        XCTAssertEqual(masked, DesktopBackgroundWork.redact(masked))
        let checkpoint = try String(contentsOf: f.root.appendingPathComponent("schedules/task-watch/state-v1.json"), encoding: .utf8)
        XCTAssertFalse(checkpoint.contains("syn_mcp_v1_"))
        let id = try await f.tasks.begin(conversationID: UUID(), title: "独立记录", cancel: {})
        let work = DesktopBackgroundWork(origin: f.origin, request: "测试", deadline: Date().addingTimeInterval(1800),
                                         maxRounds: 10, tools: true)
        let record = try await f.tasks.journal.change(id) { $0.background = work }
        f.tasks.publish(record)
        var message = DesktopMessage(role: .assistant, text: "Bearer " + String(repeating: "Q", count: 8200))
        message.tools = [.init(id: "t", name: "read", output: String(repeating: " ", count: 485) + secret)]
        let saved = await f.tasks.checkpointBackground(id, turns: [message])
        XCTAssertTrue(saved)
        let disk = try String(contentsOf: f.root.appendingPathComponent("journal/\(id.uuidString).json"), encoding: .utf8)
        XCTAssertFalse(disk.contains("ZZZZ"))
        XCTAssertFalse(disk.contains("QQQQ"))
        XCTAssertTrue(disk.contains("REDACTED"))
    }

    func testReplacementAndLateApprovalCannotRejectNewCallOrReviveStoppedWatch() async throws {
        let f = try await fixture()
        f.source.value.next = .init(id: "repair", action: .repair, requiresApproval: true)
        let item = try await f.service.start(job, origin: f.origin)
        try await wait { f.tasks.records.first?.approval != nil }
        let old = try XCTUnwrap(f.tasks.records.first?.approval)
        f.source.advance { $0.next = .init(id: "verify", action: .verify, requiresApproval: true) }
        f.service.tick(event: true)
        try await wait { f.tasks.records.first?.approval?.reason.contains("复验") == true }
        XCTAssertNil(f.tasks.decide(runID: item.id, toolID: old.id, allow: false))
        XCTAssertNil(f.service.watches.first?.denied)
        let decision = await f.tasks.decide(runID: item.id, allow: true)?.value
        XCTAssertEqual(decision, true)
        try await wait { f.source.requests.map(\.id) == ["verify"] }
        try f.service.control(.stop, id: item.id)
        try await wait { f.tasks.records.first?.status == .cancelled }
        do { try await f.tasks.requestApproval(runID: item.id, approval: old); XCTFail("resurrected") } catch {}
        let saved = try await f.tasks.journal.value(item.id)
        XCTAssertNil(saved.approval)
        XCTAssertEqual(saved.status, .cancelled)
    }

    func testAnsweredApprovalDoesNotDeliverStaleReminder() async throws {
        let f = try await fixture()
        let id = try await f.tasks.begin(conversationID: UUID(), title: "后台", cancel: {})
        let work = DesktopBackgroundWork(origin: f.origin, request: "测试", deadline: Date().addingTimeInterval(60),
                                         maxRounds: 10, tools: true)
        let record = try await f.tasks.journal.change(id) { $0.background = work }
        f.tasks.publish(record)
        f.send(job.requirement)
        try await wait { f.workspace.activeTasks.isEmpty }
        f.send("等我停止")
        try await f.tasks.requestApproval(runID: id, approval: .init(id: "ask", name: "ask_user",
            arguments: #"{"question":"继续吗"}"#, reason: "继续吗"))
        let allowed = await f.tasks.decide(runID: id, toolID: "ask", allow: true, answer: "继续")?.value
        XCTAssertEqual(allowed, true)
        let cleared = try await f.tasks.journal.value(id)
        XCTAssertNil(cleared.background?.noticeID)
        XCTAssertNil(cleared.background?.approvalID)
        f.workspace.stop()
        f.source.now.addTimeInterval(16)
        f.scheduler.tick()
        await f.workspace.deliverBackgroundResult(id)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("等待你在右栏") } == true)
    }

    func testRestoredApprovalAndPausedTaskKeepOriginalDeadline() async throws {
        let f = try await fixture()
        let id = try await f.tasks.begin(conversationID: UUID(), title: "到期", cancel: {})
        let work = DesktopBackgroundWork(origin: f.origin, request: "等我停止", deadline: Date().addingTimeInterval(1),
                                         maxRounds: 10, tools: true)
        _ = try await f.tasks.journal.change(id) { $0.background = work }
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        next.model.ask = true
        next.model.resumingQuestion = true
        await next.workspace.restoreBackgroundTasks()
        try await wait { next.tasks.records.first?.approval != nil }
        try await next.workspace.controlBackground(id, action: .pause)
        try await wait { next.workspace.backgroundGenerations.isEmpty }
        XCTAssertNil(next.tasks.records.first?.approval)
        XCTAssertEqual(next.tasks.records.first?.status, .failed)
        XCTAssertNil(next.tasks.decide(runID: id, allow: true, answer: "过期"))
    }

    func testMCPUnlinkedWorkersAndIncompleteHistoryStayReadOnly() async throws {
        let f = try await fixture()
        let (channel, manager, external, binding) = try await paired(f, ownership: false)
        channel.workerState = "error"
        let watch = try await f.service.start(binding, origin: f.origin)
        XCTAssertTrue(watch.summary.contains("归属待核对"))
        XCTAssertNil(f.tasks.records.first?.approval)
        let count = channel.reads
        f.service.registryChanged(Set(binding.threadIDs))
        XCTAssertEqual(channel.reads, count)
        channel.suppliesOwnership = true
        channel.messages = (0..<1001).map { ["role": "assistant", "text": "progress", "messageId": "\($0)"] }
        let incomplete = try await external.read(watch)
        XCTAssertNotNil(incomplete.readOnlyReason)
        XCTAssertNil(incomplete.next)
        XCTAssertNil(incomplete.evidence)
        XCTAssertTrue(channel.sends.isEmpty)
        await manager.shutdown()
    }

    func testMCPDisabledAndRejectedSendNeedFreshApprovalButUnknownNeverReplays() async throws {
        let f = try await fixture()
        let (channel, manager, _, binding) = try await paired(f)
        let server = try XCTUnwrap(binding.mcpServerID)
        try manager.store.setToolEnabled(serverID: server, toolName: "synara_send_message", enabled: false)
        let item = try await f.service.start(binding, origin: f.origin)
        XCTAssertTrue(item.summary.contains("未授权"))
        XCTAssertNil(f.tasks.records.first?.approval)
        try manager.store.setToolEnabled(serverID: server, toolName: "synara_send_message", enabled: true)
        channel.rejectSend = true
        f.service.tick(event: true)
        try await wait { f.tasks.records.first?.approval != nil }
        _ = await f.tasks.decide(runID: item.id, allow: true)?.value
        try await wait { f.service.watches.first?.sendFailure?.contains("未送达") == true }
        XCTAssertNil(f.service.watches.first?.awaitingReceipt)
        XCTAssertEqual(f.service.watches.first?.issued.count, 0)
        XCTAssertTrue(channel.sends.isEmpty)
        channel.rejectSend = false
        channel.malformedReply = true
        try f.service.control(.pause, id: item.id)
        try f.service.control(.resume, id: item.id)
        try await wait { f.tasks.records.first?.approval != nil }
        _ = await f.tasks.decide(runID: item.id, allow: true)?.value
        try await wait { f.service.watches.first?.sendFailure?.contains("结果不明") == true }
        XCTAssertNotNil(f.service.watches.first?.awaitingReceipt)
        XCTAssertEqual(channel.sends.count, 1)
        f.source.now.addTimeInterval(300)
        f.scheduler.tick()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(channel.sends.count, 1)
        XCTAssertNil(f.tasks.records.first?.approval)
        await manager.shutdown()
    }

    func testMCPApprovalRereadErrorClearsObsoletePrompt() async throws {
        let f = try await fixture()
        let (channel, manager, _, binding) = try await paired(f)
        let item = try await f.service.start(binding, origin: f.origin)
        try await wait { f.tasks.records.first?.approval != nil }
        channel.failNextRead = true
        _ = await f.tasks.decide(runID: item.id, allow: true)?.value
        try await wait { f.service.watches.first?.phase == .offline }
        XCTAssertNil(f.tasks.records.first?.approval)
        XCTAssertTrue(channel.sends.isEmpty)
        XCTAssertFalse(f.service.watches.first?.summary.contains("等你确认") == true)
        await manager.shutdown()
    }



    func testExpiredAndUncheckpointedRestartsSettleWithoutAnyModelCall() async throws {
        let f = try await fixture()
        for unknown in [true, false] {
            let id = try await f.tasks.begin(conversationID: UUID(), title: "待恢复", cancel: {})
            let work = DesktopBackgroundWork(origin: f.origin, request: "继续", deadline: Date().addingTimeInterval(unknown ? 60 : -60),
                                             maxRounds: 10, tools: true)
            _ = try await f.tasks.journal.change(id) {
                $0.background = work
                if unknown {
                    $0.transactions = [.init(id: "call", name: "workspace_file_write", argsDigest: "digest",
                                              effect: "sideEffect", state: "finished", outcome: "completed")]
                }
            }
        }
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        await next.workspace.restoreBackgroundTasks()
        XCTAssertEqual(next.tasks.records.filter { $0.status == .failed }.count, 1)
        XCTAssertEqual(next.tasks.records.filter { $0.status == .outcomeUnknown }.count, 1)
        XCTAssertTrue(next.workspace.inspectorRuns.isEmpty)
        XCTAssertTrue(next.model.calls.isEmpty)
        XCTAssertEqual(next.workspace.selectedConversation?.messages.count, 2)
        await next.workspace.restoreBackgroundTasks()
        XCTAssertEqual(next.workspace.selectedConversation?.messages.count, 2)
    }

    func testDeliveredHistoryBoundedButArchivedWorkCannotBeReclaimedAfterRestart() async throws {
        let f = try await fixture()
        func binding(_ i: Int) -> DesktopWatchBinding {
            .init(requirement: "任务 \(i)", hubID: "h", workItemID: "work:\(i)", threadIDs: ["t"],
                  targetVersion: "version", regression: "功能", observationSeconds: 1)
        }
        for i in 0..<52 {
            f.source.value = .init(workItemID: "work:\(i)", ownerDeviceID: "mac", revision: 1,
                                   hub: .running, threads: ["t": .running])
            let item = try await f.service.start(binding(i), origin: f.origin)
            try f.service.control(.stop, id: item.id)
        }
        XCTAssertEqual(f.service.watches.count, 50)
        let status = try await f.workspace.runTaskWatch(.init(action: "status", taskID: nil, text: nil, binding: nil),
                                                         owner: f.origin, prompt: "")
        XCTAssertEqual(try JSONDecoder().decode([[String: String]].self, from: Data(status.utf8)).count, 8)
        let next = try Fixture(job, root: f.root, source: f.source, origin: f.origin)
        await next.service.restore()
        f.source.value = .init(workItemID: "work:0", ownerDeviceID: "mac", revision: 1,
                               hub: .running, threads: ["t": .running])
        do { _ = try await next.service.start(binding(0), origin: f.origin); XCTFail("duplicate owner") } catch {}
        XCTAssertNil(next.service.errorMessage)
        XCTAssertTrue(f.source.requests.isEmpty)
    }

    func testToolsOffAgentStartupCannotCreateSecondJournalDuringTransfer() async throws {
        let f = try await fixture()
        f.tasks.toolsEnabled = false
        f.model.resumed = true
        f.send("启动中")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        XCTAssertTrue(active.run.requiresAgentJournal)
        do { try await f.workspace.detachToBackground(active.token); XCTFail("premature handoff") } catch {}
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertEqual(f.tasks.records.count, 1)
        XCTAssertNil(f.tasks.records.first?.background)
        XCTAssertEqual(f.model.calls.count, 1)
    }



    private func captureHandoff(_ f: Fixture, name: String) async throws {
        let row = try XCTUnwrap(f.workspace.inspectorRuns.first)
        let host = NSHostingView(rootView: HStack(alignment: .top, spacing: 18) {
            DesktopSelectedTranscript(workspace: f.workspace, focusRequest: nil, findRequest: 0)
                .frame(width: 540, height: 280)
            DesktopInspectorTaskRow(item: row, workspace: f.workspace, focus: {}).frame(width: 312)
        }.padding(20).background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 910, height: 320),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(450))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDiscussionHasNoTransferAndHandoffAddsNoChatMessage() async throws {
        let f = try await fixture(plain: true)
        f.send("转后台这个功能是怎么用的？")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        try await captureHandoff(f, name: "discussion")
        XCTAssertNil(f.workspace.transferableCall(active))
        f.workspace.stop()
        let g = try await fixture(plain: true)
        g.send("帮我整理这份长报告，完成后通知我")
        let task = try XCTUnwrap(g.workspace.selectedConversationActiveTasks.first)
        let id = try await g.workspace.detachToBackground(task.token)
        try await captureHandoff(g, name: "handoff")
        XCTAssertEqual(g.workspace.selectedConversation?.messages.map(\.role), [.user])
        try await g.workspace.controlBackground(id, action: .stop)
    }

    func testCanDetachWhileMCPReadIsAlreadyRunning() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_read_task")
        f.tasks.trustProfile = .fullAutonomy
        var hold = true
        f.channel.beforeRead = { while hold { try await Task.sleep(for: .milliseconds(10)) } }
        defer { hold = false; f.workspace.stop() }
        f.send("帮我核对 Synara 的开发进度")
        try await wait { f.channel.reads == 1 }
        let task = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        let run = try XCTUnwrap(f.tasks.records.first { $0.responseID == task.initialAssistantID })
        XCTAssertTrue(run.transactions.contains { $0.name == "mcp_call_tool" && $0.state == "started" })
        XCTAssertNil(f.workspace.transferableCall(task))
        try await wait { f.workspace.transferableCall(task) == "remote-1" }
        try await captureHandoff(f, name: "executing")
        do {
            _ = try await f.workspace.detachToBackground(task.token, selectedCall: "stale-call")
            XCTFail("A stale inspector action must never transfer a different operation")
        } catch { XCTAssertEqual(f.workspace.transferableCall(task), "remote-1") }
        let id: UUID
        do { id = try await f.workspace.detachToBackground(task.token, selectedCall: "remote-1") }
        catch { XCTFail("handoff: \(error.localizedDescription)"); return }
        XCTAssertEqual(id, run.id)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.map(\.role), [.user])
        XCTAssertFalse(f.workspace.selectedConversation?.messages.flatMap(\.tools).contains { $0.id == "remote-1" } == true)
        XCTAssertTrue(f.workspace.canStartNewTaskImmediately(in: f.origin))
        f.send("主聊测试一")
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.text.contains("核对结束") } == true)
        hold = false
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.channel.reads, 1)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.text.contains("核对结束") }.count, 1)
        XCTAssertFalse(f.model.calls.last?.contains { $0.contains("主聊测试") } == true)
        XCTAssertTrue(f.model.calls.first?.contains { $0.contains("[引用索引") } == true)
        XCTAssertFalse(f.model.calls.last?.contains { $0.contains("[引用索引") } == true)
    }


    func testLongWaitMovesToBackgroundBeforeDispatchAndLeavesVoiceSlotFree() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_wait_for_task")
        f.tasks.trustProfile = .dailyAuto
        var hold = true
        f.channel.beforeRead = { while hold { try await Task.sleep(for: .milliseconds(10)) } }
        defer { hold = false }
        f.send("请核对 Synara 的任务，等它结束")
        try await wait { f.tasks.records.contains { $0.background != nil && $0.approval?.id == "remote-1" } }
        let run = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(f.channel.reads, 0)
        XCTAssertNil(run.background?.noticeID)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.map(\.role), [.user])
        XCTAssertTrue(f.workspace.activeTasks.isEmpty)
        XCTAssertNotEqual(run.conversationID, f.origin)
        let allowed = await f.tasks.decide(runID: run.id, toolID: "remote-1", allow: true)?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.channel.reads == 1 }
        XCTAssertNotNil(f.workspace.sendVoiceCallMessage("主聊测试语音", in: f.origin, voiceCallID: UUID().uuidString))
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertTrue(f.workspace.instructionQueue.isEmpty)
        XCTAssertTrue(f.workspace.backgroundGenerations[run.id] != nil)
        hold = false
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.channel.reads, 1)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.text == "核对结束。" }.count, 1)
    }

    func testFragmentRechecksCanDetachAtCommit() async throws {
        let f = try await fixture()
        f.model.workFragment = "整理报告"
        var checked = false
        f.workspace.beforeHandoffCommit = {
            guard let active = f.workspace.activeTasks.values.first else { return XCTFail("Missing foreground turn") }
            XCTAssertTrue(f.workspace.canDetach(active))
            f.workspace.activeTasks[active.token]?.acceptsComposerFollowups = false
            checked = true
        }
        defer { f.workspace.beforeHandoffCommit = nil }
        f.send("整理报告，另外聊聊周末")
        try await wait { f.workspace.activeTasks.isEmpty && !f.model.calls.isEmpty }
        XCTAssertTrue(checked)
        XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
        XCTAssertTrue(f.tasks.records.allSatisfy { $0.background?.originMessageID == nil })
        XCTAssertTrue(f.model.calls.allSatisfy { $0.contains { $0.contains("聊聊周末") } })
    }

    func testMixedMessageStartsOnlyQuotedWorkAndAnswersChatWithoutWaiting() async throws {
        let f = try await fixture()
        let job = "把上月材料整理成长报告"
        f.model.workFragment = job
        f.model.holdReport(true)
        defer { f.model.holdReport(false) }
        f.send(job + "。另外聊聊周末去哪合适？")
        try await wait { f.workspace.activeTasks.isEmpty && f.model.calls.count >= 3 }
        let task = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(task.background?.request, job)
        XCTAssertEqual(task.background?.resumes, 0)
        XCTAssertNotEqual(task.conversationID, f.origin)
        XCTAssertNotNil(f.workspace.backgroundGenerations[task.id])
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.role == .assistant }.map(\.text), ["周末去散步吧。"])
        XCTAssertEqual(f.model.calls.filter { !$0.contains { $0.contains("聊聊周末") } }.count, 1)
        f.model.holdReport(false)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.role == .assistant }.map(\.text),
                       ["周末去散步吧。", "报告整理好了。"])
        XCTAssertEqual(f.tasks.records.filter { $0.background != nil }.count, 1)
        XCTAssertFalse(f.workspace.selectedConversation?.messages.contains { $0.tools.contains { $0.name == "task_watch" } } == true)
    }

    func testQuickChatAndUnquotedWorkDoNotStartBackgroundTasks() async throws {
        for fragment in [nil, "自行编造的工作", ""] as [String?] {
            let f = try await fixture()
            f.model.resumed = true
            f.model.workFragment = fragment
            f.send("聊聊周末，后台任务这个功能怎么用？")
            try await wait { f.workspace.activeTasks.isEmpty && !f.model.calls.isEmpty }
            XCTAssertFalse(f.tasks.records.contains { $0.background != nil })
            XCTAssertTrue(f.service.watches.isEmpty)
        }
    }

    func testSynaraSecondReadMovesToBackgroundAndNeverReplaysFirstRead() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_read_task")
        f.model.waitCount = 2
        f.tasks.trustProfile = .fullAutonomy
        f.send("帮我核对 Synara 的两项进度")
        try await wait { f.workspace.backgroundConsumers.isEmpty && f.tasks.records.contains { $0.background != nil && $0.status == .completed } }
        XCTAssertTrue(f.workspace.activeTasks.isEmpty)
        XCTAssertEqual(f.channel.reads, 2)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.text == "核对结束。" }.count, 1)
    }

    func testUndiscoveredMCPWaitNeverClaimsOrDispatches() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_wait_for_missing")
        f.tasks.trustProfile = .fullAutonomy
        f.send("核对 Synara 的进度")
        try await wait { f.workspace.activeTasks.isEmpty && !f.model.calls.isEmpty }
        XCTAssertFalse(f.tasks.records.contains { $0.background != nil })
        XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
        XCTAssertEqual(f.channel.reads, 0)
        XCTAssertTrue(f.workspace.selectedConversation?.messages.flatMap(\.tools).contains {
            $0.name == "mcp_call_tool" && $0.output.contains("未发现")
        } == true)
    }

    func testDispatchedTimeoutReturnsUnknownOnceWithoutRecoveryReplay() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_wait_for_task")
        f.channel.beforeRead = { throw IOSMcpClientError.requestTimedOut("test timeout") }
        f.send("请核对 Synara 的开发进度")
        try await wait { f.tasks.records.contains { $0.background != nil && $0.approval != nil } }
        let task = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        let allowed = await f.tasks.decide(runID: task.id, toolID: "remote-1", allow: true)?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.tasks.records.first { $0.id == task.id }?.status, .outcomeUnknown)
        await f.workspace.restoreBackgroundTasks()
        XCTAssertEqual(f.channel.reads, 1)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.id == task.id && $0.text.contains("回执") }.count, 1)
    }

    func testWatchChecksSlowExternalReceiptOutsideMainConversation() async throws {
        let f = try await fixture()
        let (channel, _, _, binding) = try await paired(f)
        var hold = true
        defer { hold = false }
        channel.beforeRead = { while hold { try await Task.sleep(for: .milliseconds(10)) } }
        f.model.binding = try DesktopJSON.encode(binding)
        f.send(binding.requirement)
        try await wait { f.workspace.activeTasks.isEmpty && channel.reads == 1 }
        let item = try XCTUnwrap(f.service.watches.first)
        XCTAssertEqual(item.summary, "正在核对原任务")
        XCTAssertEqual(f.workspace.selectedConversation?.messages.map(\.role), [.user])
        f.send("主聊测试")
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertEqual(f.workspace.selectedConversation?.messages.last?.text, "收到")
        XCTAssertTrue(channel.sends.isEmpty)
        hold = false
        try await wait { f.service.watches.first?.revision != -1 }
        XCTAssertEqual(channel.reads, 3)
        XCTAssertTrue(channel.sends.isEmpty)
        try f.service.control(.stop, id: item.id)
    }

    func testTransferStripsOnlyMovedCallFromMixedCanonicalMessage() throws {
        var reply = DesktopMessage(role: .assistant, text: "已确认第一步")
        reply.tools = [.init(id: "read", name: "workspace_file_list", output: "[]"),
                       .init(id: "waiting", name: "mcp_call_tool", status: .running)]
        reply.parts = [.text(reply.text)] + reply.tools.map(DesktopMessageContentPart.tool)
        reply.canonicalJSON = #"{"parts":[{"type":"text","text":"已确认第一步","metadata":{"test":"retained"}},{"type":"tool","toolCallId":"read"},{"type":"tool","toolCallId":"waiting"}]}"#
        reply.removeHandoffTools(inFlight: "waiting")
        XCTAssertEqual(reply.text, "已确认第一步")
        XCTAssertEqual(reply.tools.map(\.id), ["read"])
        XCTAssertEqual(reply.parts.compactMap(\.tool?.id), ["read"])
        let saved = try XCTUnwrap(reply.canonicalJSON)
        XCTAssertTrue(saved.contains("retained"))
        XCTAssertTrue(saved.contains("read"))
        XCTAssertFalse(saved.contains("waiting"))
    }

    func testRegenerationHandoffReloadsEveryOlderSQLiteVariant() async throws {
        for silent in [false, true] {
            let f = try await fixture(plain: true)
            let dir = f.root.appendingPathComponent("variants")
            let store = DesktopKMPConversationStorage(directory: dir)
            let first = DesktopMessage(role: .assistant, text: "旧回答一")
            let second = UUID()
            var chat = try await store.save(DesktopConversation(id: f.origin, messages: [
                .init(role: .user, text: "继续这项工作"), first
            ]))
            chat = try await store.regenerate(chat, messageID: first.id, responseID: second)
            chat.messages[1] = .init(id: second, role: .assistant, text: "旧回答二", variantIDs: [first.id, second])
            chat = try await store.save(chat)
            chat = try await store.selectVariant(chat, messageID: second, variantID: first.id)
            let workspace = DesktopWorkspace(settings: f.workspace.settings, storage: store, provider: Plain(),
                initialConversations: [chat], files: f.workspace.files, agentTasks: f.tasks)
            await workspace.regenerate(first.id)?.value
            let active = try XCTUnwrap(workspace.activeTasks.values.first)
            XCTAssertEqual(workspace.selectedConversation?.messages.last?.variantCount, 3)
            if silent {
                active.run.silentWatchHandoff = true
                active.run.handoffCallIDs.insert("partial")
                var partial = DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "", state: .streaming)
                partial.reasoning = "正在核对"
                partial.tools = [.init(id: "partial", name: "task_watch", input: "{", status: .running)]
                workspace.apply([.transcript([partial]), .complete], for: f.origin, token: active.token)
            } else {
                _ = try await workspace.detachToBackground(active.token)
            }
            await workspace.persistence?.value
            let reopened = DesktopKMPConversationStorage(directory: dir)
            let loaded = try await reopened.load(f.origin)
            var saved = try XCTUnwrap(loaded)
            XCTAssertEqual(saved.messages.last?.id, first.id)
            XCTAssertEqual(saved.messages.last?.variantIDs, [first.id, second])
            for (id, expected) in [(second, "旧回答二"), (first.id, "旧回答一")] {
                saved = try await reopened.selectVariant(saved, messageID: saved.messages[1].id, variantID: id)
                XCTAssertEqual(saved.messages.last?.text, expected)
                XCTAssertEqual(saved.messages.last?.variantIDs, [first.id, second])
            }
            active.run.cancel()
        }
    }

    func testMixedAudioKeepsOriginalAttachmentAndRouteWhenBotAndDraftChange() async throws {
        let f = try await fixture()
        let bot = try f.workspace.specialistBots.create(name: "另一个助手", rolePrompt: "测试")
        try f.workspace.specialistBots.update(id: bot.id, modelID: UUID())
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        let file = f.root.appendingPathComponent("meeting.m4a")
        try Data([1, 2, 3]).write(to: file)
        f.workspace.pendingAttachments = [.init(id: UUID(), name: "meeting.m4a", sourceURL: file,
            kind: .audio, byteCount: 3, text: "", image: nil, pageCount: nil, note: nil, mimeType: "audio/mp4",
            preservedFileURL: file)]
        f.model.workFragment = "整理这段录音"
        f.send("整理这段录音，另外聊聊周末")
        let userID = try XCTUnwrap(f.workspace.selectedConversation?.messages.first?.id)
        f.workspace.selectedID = bot.conversationID
        f.workspace.pendingAttachments = [.init(id: UUID(), name: "draft.mp4", sourceURL: nil, kind: .video,
            byteCount: 4, text: "", image: nil, pageCount: nil, note: nil)]
        XCTAssertThrowsError(try f.workspace.requestConfiguration())
        try await wait { f.workspace.activeTasks.isEmpty && f.workspace.backgroundConsumers.isEmpty }
        let task = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(task.status, .completed)
        let source = try XCTUnwrap(f.workspace.conversations.first { $0.id == f.origin }?.messages.first)
        let request = try source.workRequest("整理这段录音")
        XCTAssertEqual(request.workMediaForValidation.first?.localPath, file.path)
        XCTAssertNoThrow(try f.workspace.requestConfiguration(conversationID: f.origin, submission: request.workMediaForValidation))
        XCTAssertEqual(task.background?.request, "整理这段录音")
        XCTAssertEqual(task.background?.originMessageID, userID)
        let background = f.model.calls.filter { !$0.contains { $0.contains("聊聊周末") } }
        let refs = f.model.calls.map { parts in parts.compactMap { $0.components(separatedBy: "attachment_id=").dropFirst().first?.prefix(60) } }
        XCTAssertEqual(refs.first?.first, "\(userID.uuidString.lowercased())-1]")
        XCTAssertTrue(background.contains { parts in
            parts.contains { $0.contains("attachment_id=\(userID.uuidString.lowercased())-1") }
        }, "user \(userID), media \(refs), fragment calls \(background.count)")
        XCTAssertFalse(f.model.calls.joined().contains { $0.contains("draft.mp4") })
    }

    func testRecoveryIgnoresSelectedBotAndUnsentDraftAndKeepsRemainingTime() async throws {
        let f = try await fixture()
        let bot = try f.workspace.specialistBots.create(name: "专职助手", rolePrompt: "测试")
        try f.workspace.specialistBots.update(id: bot.id, modelID: UUID())
        f.workspace.selectedID = bot.conversationID
        f.workspace.pendingAttachments = [.init(id: UUID(), name: "draft.mp4", sourceURL: nil, kind: .video,
            byteCount: 4, text: "", image: nil, pageCount: nil, note: nil)]
        let work = DesktopBackgroundWork(origin: f.origin, request: "原任务", deadline: Date().addingTimeInterval(480 * 60),
            maxRounds: 100, tools: true)
        XCTAssertEqual(work.remainingMinutes, 480)
        let record = DesktopAgentTask(id: UUID(), conversationID: UUID(), title: "原任务", status: .interrupted,
            createdAt: Date(), updatedAt: Date(), responseID: UUID(), executionSource: .background, background: work)
        try await f.tasks.journal.save(record)
        f.tasks.publish(record)
        f.model.resumed = true
        try await f.workspace.recoverBackground(record.id)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.tasks.records.first?.resultText, "恢复后的结果")
        XCTAssertEqual(f.tasks.records.first?.background?.deadline, work.deadline)
        XCTAssertEqual(f.model.calls.count, 1)
    }

    func testAttachmentBodyCannotSupplyBackgroundOrWatchInstruction() async throws {
        for start in [false, true] {
            let f = try await fixture()
            f.workspace.pendingAttachments = [.init(id: UUID(), name: "sample.txt", sourceURL: nil, kind: .text,
                byteCount: 32, text: job.requirement, image: nil, pageCount: nil, note: nil)]
            if !start { f.model.workFragment = job.requirement }
            f.send("解释这份文档，顺便聊聊周末")
            XCTAssertTrue(f.workspace.selectedConversation?.messages.first?.text.contains(job.requirement) == true)
            try await wait { f.workspace.activeTasks.isEmpty }
            XCTAssertTrue(f.service.watches.isEmpty)
            XCTAssertTrue(f.workspace.backgroundGenerations.isEmpty)
            XCTAssertFalse(f.tasks.records.contains { $0.background != nil })
        }
    }

    func testDirectLongWaitWithoutAssignmentNeedsRoutingBeforeDispatch() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_wait_for_task")
        f.model.mcpWork = ""
        f.send("核对 Synara 的进度，顺便聊聊周末")
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertEqual(f.channel.reads, 0)
        XCTAssertFalse(f.tasks.records.contains { $0.background != nil })
        XCTAssertTrue(f.workspace.selectedConversation?.messages.flatMap(\.tools).contains {
            $0.output.contains("work_text")
        } == true)
    }

    func testWrongProjectReleasesUnconfirmedWatchAndAllowsCorrectedBinding() async throws {
        let f = try await fixture()
        let (channel, _, _, binding) = try await paired(f)
        var wrong = binding
        wrong.projectID = "wrong-project"
        let item = try await f.service.start(wrong, origin: f.origin, checkRemotelyInBackground: true)
        try await wait { f.service.watches.isEmpty && f.tasks.records.first { $0.id == item.id }?.status == .failed }
        XCTAssertNil(f.service.nextCheck)
        XCTAssertTrue(f.tasks.errorMessage?.contains("不匹配") == true)
        XCTAssertTrue(f.workspace.selectedConversation?.messages.isEmpty == true)
        let corrected = try await f.service.start(binding, origin: f.origin, checkRemotelyInBackground: true)
        try await wait { f.service.watches.first?.revision != -1 }
        XCTAssertNotEqual(item.id, corrected.id)
        XCTAssertTrue(channel.sends.isEmpty)
        try f.service.control(.stop, id: corrected.id)
    }

    func testMixedDirectWaitRoutesOnlyQuotedFragmentAndCallsMCPOnce() async throws {
        let f = try await fixture()
        try await f.prepareMCP("synara_wait_for_task")
        let server = try XCTUnwrap(f.model.mcpServer)
        let work = "核对 Synara 的开发进度"
        f.model.foregroundPlan = [
            ("tool_search", #"{"query":"mcp_call_tool"}"#),
            ("mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_wait_for_task","work_text":"\#(work)","arguments":{"threadId":"test"}}"#)
        ]
        f.send(work + "，另聊聊周末")
        try await wait { f.workspace.activeTasks.isEmpty && f.tasks.records.contains { $0.background != nil && $0.approval != nil } }
        let record = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(record.background?.request, work)
        XCTAssertEqual(f.channel.reads, 0)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.last?.text, "周末去散步吧。")
        XCTAssertFalse(f.workspace.selectedConversation?.messages.flatMap(\.tools).contains { $0.name == "mcp_call_tool" } == true)
        let approved = await f.tasks.decide(runID: record.id, toolID: "remote-1", allow: true)?.value
        XCTAssertEqual(approved, true)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.channel.reads, 1)
        XCTAssertEqual(f.workspace.selectedConversation?.messages.filter { $0.text == "核对结束。" }.count, 1)
    }

    func testImmediateTodoReadWorksBeforeAndAfterSplit() async throws {
        for readFirst in [false, true] {
            let f = try await fixture()
            let work = "整理上月材料"
            let split = ("task_watch", try DesktopJSON.encode(["action":"background", "text":work]))
            let read = ("todo_list", "{}")
            f.model.workFragment = work
            f.model.foregroundPlan = readFirst ? [read,split] : [split,read]
            f.model.holdReport(true)
            defer { f.model.holdReport(false) }
            f.send(work + "，今天有何待办？聊聊周末")
            try await wait { f.workspace.activeTasks.isEmpty }
            let original = try XCTUnwrap(f.tasks.records.first { $0.executionSource == .chat })
            let receipt = try XCTUnwrap(original.transactions.first { $0.name == "todo_list" })
            XCTAssertEqual(receipt.outcome, "completed")
            XCTAssertEqual(f.workspace.backgroundGenerations.count, 1)
            XCTAssertEqual(f.workspace.selectedConversation?.messages.last?.text, "周末去散步吧。")
            f.model.holdReport(false)
            try await wait { f.workspace.backgroundConsumers.isEmpty }
        }
    }

    func testSupplementCannotCreateSecondTaskForSameOrigin() async throws {
        let f = try await fixture()
        let work = "整理上月材料"
        let original = work + "，另外聊聊周末"
        let whole = ("task_watch", try DesktopJSON.encode(["action":"background", "text":original]))
        f.model.workFragment = work
        f.model.holdChat = true
        f.model.holdReport(true)
        defer { f.model.releaseChat(); f.model.holdReport(false) }
        f.model.foregroundPlan = [
            ("task_watch", try DesktopJSON.encode(["action":"background", "text":work])),
            ("todo_add", #"{"title":"不得在主聊代为执行"}"#), whole
        ]
        f.send(original)
        try await wait { f.model.chatPending && f.workspace.backgroundGenerations.count == 1 }
        let active = try XCTUnwrap(f.workspace.activeTasks.values.first)
        f.workspace.draft = "只补充周末这一段"
        XCTAssertTrue(f.workspace.queueInstruction(for: active.token))
        f.model.releaseChat()
        try await wait { f.workspace.activeTasks.isEmpty }
        let record = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        XCTAssertEqual(record.background?.originMessageID, active.userMessageID)
        XCTAssertEqual(f.tasks.records.filter { $0.background != nil }.count, 1)
        XCTAssertTrue(f.workspace.personalTodos.list().allSatisfy { $0.title != "不得在主聊代为执行" })
        f.model.holdReport(false)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
    }

    func testRegeneratedWholeMessageKeepsFirstBackgroundTask() async throws {
        let f = try await fixture()
        let work = "核对所有收据"
        let original = work + "，另聊聊周末"
        f.model.workFragment = work
        f.model.holdReport(true)
        defer { f.model.holdReport(false) }
        f.model.foregroundPlan = [("task_watch", try DesktopJSON.encode(["action":"background", "text":work]))]
        f.send(original)
        try await wait { f.workspace.activeTasks.isEmpty && f.workspace.backgroundGenerations.count == 1 }
        let reply = try XCTUnwrap(f.workspace.selectedConversation?.messages.last)
        let taskID = try XCTUnwrap(f.workspace.backgroundGenerations.keys.first)
        f.model.foregroundPlan += [("todo_list","{}"), ("task_watch", try DesktopJSON.encode(["action":"background", "text":original]))]
        await f.workspace.regenerate(reply.id)?.value
        try await wait { f.workspace.activeTasks.isEmpty }
        XCTAssertEqual(f.tasks.records.filter { $0.background != nil }.map(\.id), [taskID])
        XCTAssertEqual(f.tasks.records.filter { $0.executionSource == .chat && $0.transactions.contains { $0.name == "task_watch" } }.count, 2)
        f.model.holdReport(false)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
    }

    func testOnlyAttachmentCannotOfferManualTransferEvenWhenSlow() async throws {
        let f = try await fixture(plain: true)
        f.workspace.pendingAttachments = [.init(id: UUID(), name: "only.txt", sourceURL: nil, kind: .text,
            byteCount: 8, text: "仅附件", image: nil, pageCount: nil, note: nil)]
        f.send("")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        let id = try await f.tasks.begin(conversationID: f.origin, title: "附件", responseID: active.initialAssistantID, cancel: {})
        let saved = try await f.tasks.journal.change(id) {
            $0.transactions.append(.init(id: "call", name: "read_page", argsDigest: "test", effect: "networkRead", state: "started"))
        }
        f.tasks.publish(saved)
        f.tasks.transferableCalls[id] = "call"
        XCTAssertNil(f.workspace.transferableCall(active))
        f.workspace.stop()
    }

    func testPartialAndTruncatedHandoffClearReasoningAndDiscoveryWithoutRemovingBody() async throws {
        for input in ["{", String(repeating: "文", count: 4000)] {
            let f = try await fixture(plain: true)
            f.send("核对进度")
            let task = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
            var discovery = DesktopMessage(id: task.initialAssistantID, role: .assistant, text: "")
            discovery.tools = [.init(id: "a", name: "mcp_list"), .init(id: "b", name: "mcp_describe_tool")]
            var frame = DesktopMessage(role: .assistant, text: "", reasoning: "未展示的思考", state: .streaming)
            frame.tools = [.init(id: "move", name: "task_watch", input: input, status: .running)]
            frame.parts = [.reasoning(frame.reasoning), .tool(frame.tools[0])]
            f.workspace.apply([.transcript([discovery, frame])], for: f.origin, token: task.token)
            task.run.handoffCallIDs.insert("move")
            task.run.silentWatchHandoff = true
            f.workspace.apply([.complete], for: f.origin, token: task.token)
            await f.workspace.persistence?.value
            let stored = try await f.workspace.storage.load(f.origin)
            XCTAssertEqual(stored?.messages.map(\.role), [.user])
        }
    }

    func testWholeBatchMovesAndOnlyNewOutputIsDeliveredIncludingLaterToolMedia() async throws {
        let f = try await fixture(plain: true)
        f.send("核对后继续整理")
        let active = try XCTUnwrap(f.workspace.selectedConversationActiveTasks.first)
        var reply = DesktopMessage(id: active.initialAssistantID, role: .assistant, text: "第一步已确认", state: .streaming)
        reply.tools = [.init(id: "old", name: "read_page", output: "finished", images: [.init(url: "file:///old.png")]),
                       .init(id: "first", name: "read_page", status: .running),
                       .init(id: "second", name: "read_page", status: .pending)]
        reply.parts = [.text(reply.text)] + reply.tools.map(DesktopMessageContentPart.tool)
        reply.canonicalJSON = #"{"parts":[{"type":"text","text":"第一步已确认"},{"type":"tool","toolCallId":"old"},{"type":"tool","toolCallId":"first"},{"type":"tool","toolCallId":"second"}]}"#
        f.workspace.apply([.transcript([reply])], for: f.origin, token: active.token)
        let id = try await f.workspace.detachToBackground(active.token)
        let kept = try XCTUnwrap(f.workspace.selectedConversation?.messages.last)
        XCTAssertEqual(kept.tools.map(\.id), ["old"])
        XCTAssertEqual(kept.parts.compactMap(\.tool?.id), ["old"])
        XCTAssertFalse(kept.canonicalJSON?.contains("second") == true)
        reply.tools[1].images = [.init(url: "file:///late.png")]
        active.run.yield(.transcript([reply, .init(role: .assistant, text: "第二步完成")]))
        active.run.yield(.complete)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        let result = try XCTUnwrap(f.workspace.selectedConversation?.messages.first { $0.id == id })
        XCTAssertTrue(result.text.contains("第二步完成"))
        XCTAssertTrue(result.text.contains("late.png"))
        XCTAssertFalse(result.text.contains("第一步已确认"))
        XCTAssertFalse(result.text.contains("old.png"))
    }

    func testTransferredHostCallbackCannotRestoreForegroundToolsOrRetryTimedOutCommand() async throws {
        let f = try await fixture()
        let provider = try XCTUnwrap(f.workspace.agentProvider)
        let id = try await f.tasks.begin(conversationID: f.origin, title: "执行中", cancel: {})
        let original = try provider.standaloneExecutor(id: id, context: .init(conversationID: f.origin, toolsEnabled: true))
        XCTAssertTrue(original.currentDeclarations.contains { $0.name == "app_config" })
        let callback = original.pluginHostCall
        let timeout = DesktopCommandResult(output: "", exitCode: -1, truncated: false, timedOut: true, cancelled: false)
        XCTAssertNil(original.unknownTerminalOutcome(timeout))
        let session = UUID()
        let saved = try await f.tasks.journal.change(id) {
            $0.conversationID = session
            $0.background = .init(origin: f.origin, request: "执行中", deadline: Date().addingTimeInterval(60),
                                  maxRounds: 10, tools: true)
        }
        f.tasks.publish(saved)
        var context = DesktopRunContext(conversationID: session, toolsEnabled: true, approvalPolicy: .background)
        context.restoringBackgroundID = id
        let next = try provider.standaloneExecutor(id: id, context: context)
        try original.transfer(to: next)
        original.exposure.replaceFullCatalog(tools: next.exposure.fullToolDeclarations(), recipeSearchInfo: [:])
        do { _ = try await callback("app_config", "{}"); XCTFail("foreground callback accepted") } catch {}
        XCTAssertFalse(original.exposure.fullToolDeclarations().contains { $0.name == "app_config" })
        XCTAssertFalse(original.exposure.visibleTools().contains { $0.name == "app_config" })
        guard case .outcomeUnknown = original.unknownTerminalOutcome(timeout) else { return XCTFail("timed-out side effects require verification") }
        XCTAssertNil(next.unknownTerminalOutcome(.init(output: "", exitCode: 0, truncated: false, timedOut: false, cancelled: false)))
        await f.tasks.finish(id, status: .cancelled)
    }

    func testFullAutonomyBackgroundContinuousSynaraReadWriteNeedsNoApproval() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_wait_for_task")
        let server = try XCTUnwrap(f.model.mcpServer).uuidString
        f.tasks.trustProfile = .fullAutonomy
        let prompt = "持续跟进 Synara 并回发确认"
        let bridge = DesktopProviderBridge.shared
        var observedApproval = false
        let steps: [(String, String, String)] = [
            ("s0", "tool_search", #"{"query":"mcp_call_tool","limit":3}"#),
            ("s1", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_wait_for_task","work_text":"\#(prompt)","arguments":{"threadId":"codex:hub"}}"#),
            ("s2", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_send_message","arguments":{"threadId":"codex:hub","requestId":"req-1","message":"第一步回执"}}"#),
            ("s3", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#),
            ("s4", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_send_message","arguments":{"threadId":"codex:hub","requestId":"req-2","message":"第二步回执"}}"#)
        ]
        f.model.customHandler = { _, _, callNumber in
            let idx = callNumber - 1
            if steps.indices.contains(idx) {
                let s = steps[idx]
                return try bridge.toolInvocation(callId: s.0, name: s.1, arguments: s.2)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "全部读写已完成。")])).first)
        }
        f.send(prompt)
        try await wait {
            if f.tasks.records.contains(where: { $0.approval != nil }) { observedApproval = true }
            return f.workspace.backgroundConsumers.isEmpty && f.tasks.records.contains { $0.background != nil && $0.status == .completed }
        }
        XCTAssertFalse(observedApproval, "Full autonomy background task must not pop approval cards for Synara MCP read/write")
        XCTAssertEqual(f.channel.reads, 2)
        XCTAssertEqual(f.channel.sends, ["req-1", "req-2"])
        XCTAssertTrue(f.workspace.selectedConversation?.messages.contains { $0.text == "全部读写已完成。" } == true)
    }

    func testTighteningTrustProfileMidBackgroundRunTakesEffectOnNextCall() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_wait_for_task")
        let server = try XCTUnwrap(f.model.mcpServer).uuidString
        f.tasks.trustProfile = .fullAutonomy
        let prompt = "后台发两条消息给 Synara"
        let bridge = DesktopProviderBridge.shared
        f.channel.afterSend = { key in
            if key == "tighten-1" {
                f.tasks.trustProfile = .dailyAuto
            }
        }
        let steps: [(String, String, String)] = [
            ("t0", "tool_search", #"{"query":"mcp_call_tool","limit":3}"#),
            ("t1", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_wait_for_task","work_text":"\#(prompt)","arguments":{"threadId":"codex:hub"}}"#),
            ("t2", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_send_message","arguments":{"threadId":"codex:hub","requestId":"tighten-1","message":"收紧前发送"}}"#),
            ("t3", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#),
            ("t4", "mcp_call_tool", #"{"server_id":"\#(server)","name":"synara_send_message","arguments":{"threadId":"codex:hub","requestId":"tighten-2","message":"收紧后发送"}}"#)
        ]
        f.model.customHandler = { _, _, callNumber in
            let idx = callNumber - 1
            if steps.indices.contains(idx) {
                let s = steps[idx]
                return try bridge.toolInvocation(callId: s.0, name: s.1, arguments: s.2)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "已处理。")])).first)
        }
        f.send(prompt)
        // After t2 tightens profile from fullAutonomy to dailyAuto on a turn tainted ONLY by the same MCP server,
        // t3 (same-server read-only MCP) auto-runs without a prompt, while t4 (same-server write) MUST pause for approval.
        try await wait { f.tasks.records.contains { $0.background != nil && $0.approval?.id == "t4" } }
        XCTAssertEqual(f.channel.sends, ["tighten-1"], "First write auto-runs before tightening")
        XCTAssertEqual(f.channel.reads, 2, "Same-server read-only synara_read_task auto-runs after tightening to dailyAuto")
        let record = try XCTUnwrap(f.tasks.records.first { $0.background != nil })
        let allowed = await f.tasks.decide(runID: record.id, toolID: "t4", allow: true)?.value
        XCTAssertEqual(allowed, true)
        try await wait { f.workspace.backgroundConsumers.isEmpty }
        XCTAssertEqual(f.channel.sends, ["tighten-1", "tighten-2"])
    }

    func testDailyAutoAndCautiousDistinguishReadOnlyAndWriteMCPTools() async throws {
        for profile in [DesktopTrustProfile.dailyAuto, .cautious] {
            let f = try await fixture()
            f.channel.includeReadOnlyHints = true
            try await f.prepareMCP("synara_overview")
            let server = try XCTUnwrap(f.model.mcpServer)
            let serverB = DesktopMCPServer(name: "SynaraB", transport: .stdio, command: "/test", arguments: ["mcp", "serve-b"])
            try f.workspace.mcp.store.upsert(serverB)
            try await f.workspace.mcp.connect(id: serverB.id)
            let provider = try XCTUnwrap(f.workspace.agentProvider)
            f.tasks.trustProfile = profile
            let runID = try await f.tasks.begin(conversationID: f.origin, title: "MCP 读写分类", cancel: {})
            let taint = DesktopTurnTaintState()

            // 1. Untainted first read auto-runs and records server-scoped taint
            let overviewRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_overview","arguments":{}}"#,
                callID: "ro-overview-\(profile.rawValue)", approvalPolicy: nil, taintState: taint
            )
            XCTAssertTrue(overviewRes.succeeded, "\(profile) must auto-allow untainted readOnlyHint=true synara_overview: \(overviewRes.message)")
            XCTAssertTrue(taint.isTainted, "Read-only MCP output must still mark turn as tainted")
            XCTAssertTrue(taint.isOnlyTaintedByMCPServer(
                server.uuidString,
                connectionFingerprint: f.workspace.mcp.connectionFingerprint(forServerID: server)
            ))

            // 2. Consecutive read-only call to the EXACT SAME MCP server auto-runs without prompt
            let readsBeforeSameServer = f.channel.reads
            let sameServerReadRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#,
                callID: "ro-same-\(profile.rawValue)", approvalPolicy: nil, taintState: taint
            )
            XCTAssertTrue(sameServerReadRes.succeeded, "\(profile) must auto-allow same-server read-only MCP: \(sameServerReadRes.message)")
            XCTAssertEqual(f.channel.reads, readsBeforeSameServer + 1)

            // 3. Background task inheriting initiating session mode follows the exact same rule
            let bgPolicy = DesktopApprovalPolicy.inheritingSession(f.origin)
            let bgSameServerRes = try await provider.executeToolForTesting(
                runID: runID, owner: UUID(), name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#,
                callID: "ro-bg-same-\(profile.rawValue)", approvalPolicy: bgPolicy, taintState: taint
            )
            XCTAssertTrue(bgSameServerRes.succeeded, "\(profile) inheriting background must auto-allow same-server read-only MCP: \(bgSameServerRes.message)")
            XCTAssertEqual(f.channel.reads, readsBeforeSameServer + 2)

            // 4. Calling a DIFFERENT MCP server B (even readOnlyHint=true) MUST ask with 0 dispatches
            let readsBeforeOtherServer = f.channel.reads
            let otherServerRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(serverB.id.uuidString)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#,
                callID: "ro-other-\(profile.rawValue)", approvalPolicy: nil, taintState: taint
            )
            XCTAssertFalse(otherServerRes.succeeded)
            XCTAssertTrue(otherServerRes.message.hasPrefix("needs_approval:"), "\(profile) must gate cross-server read-only MCP: \(otherServerRes.message)")
            XCTAssertEqual(f.channel.reads, readsBeforeOtherServer, "Server B call count must stay 0 before approval")
            _ = await f.tasks.decide(runID: runID, toolID: "ro-other-\(profile.rawValue)", allow: false)?.value

            // 5. Same-server write & missing readOnlyHint MUST ask
            let writeRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_send_message","arguments":{"threadId":"codex:hub","requestId":"w1","message":"hi"}}"#,
                callID: "wr-send-\(profile.rawValue)", approvalPolicy: nil, taintState: taint
            )
            XCTAssertFalse(writeRes.succeeded)
            XCTAssertTrue(writeRes.message.hasPrefix("needs_approval:"), "\(profile) must gate readOnlyHint=false write MCP: \(writeRes.message)")
            _ = await f.tasks.decide(runID: runID, toolID: "wr-send-\(profile.rawValue)", allow: false)?.value

            let unknownRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_unknown_tool","arguments":{}}"#,
                callID: "wr-unknown-\(profile.rawValue)", approvalPolicy: nil, taintState: taint
            )
            XCTAssertFalse(unknownRes.succeeded)
            XCTAssertTrue(unknownRes.message.hasPrefix("needs_approval:"), "\(profile) must fail closed on missing readOnlyHint: \(unknownRes.message)")
            _ = await f.tasks.decide(runID: runID, toolID: "wr-unknown-\(profile.rawValue)", allow: false)?.value

            // 6. Mixing web taint (even when same server was also read) revokes exemption
            let mixedWebTaint = DesktopTurnTaintState(initialSources: taint.sources + ["read_page"])
            let webReadRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#,
                callID: "ro-web-\(profile.rawValue)", approvalPolicy: nil, taintState: mixedWebTaint
            )
            XCTAssertFalse(webReadRes.succeeded)
            XCTAssertTrue(webReadRes.message.hasPrefix("needs_approval:"), "\(profile) must gate web-mixed read-only MCP: \(webReadRes.message)")
            XCTAssertEqual(f.channel.reads, readsBeforeOtherServer)
            _ = await f.tasks.decide(runID: runID, toolID: "ro-web-\(profile.rawValue)", allow: false)?.value

            // 7. Mixing a second MCP server revokes same-server exemption for Server A too
            let mixedServerTaint = DesktopTurnTaintState(initialSources: taint.sources + [DesktopTaintGuard.mcpServerSourceTag(serverB.id.uuidString)])
            let mixedServerRes = try await provider.executeToolForTesting(
                runID: runID, owner: f.origin, name: "mcp_call_tool",
                argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_read_task","arguments":{"threadId":"codex:hub"}}"#,
                callID: "ro-mixed-srv-\(profile.rawValue)", approvalPolicy: bgPolicy, taintState: mixedServerTaint
            )
            XCTAssertFalse(mixedServerRes.succeeded)
            XCTAssertTrue(mixedServerRes.message.hasPrefix("needs_approval:"), "\(profile) must gate read-only MCP once another MCP server entered taint: \(mixedServerRes.message)")
            XCTAssertEqual(f.channel.reads, readsBeforeOtherServer)
            await f.tasks.finish(runID, status: .cancelled)
        }
    }

    func testUnattendedScheduledTaskPreservesOriginalMCPApprovalForReadOnlyMCP() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer)
        let provider = try XCTUnwrap(f.workspace.agentProvider)
        f.tasks.trustProfile = .cautious
        let args = #"{"server_id":"\#(server.uuidString)","name":"synara_overview","arguments":{}}"#

        // 1. Both off -> waits for approval, 0 server calls
        let conv1 = UUID()
        f.tasks.unattendedConversations[conv1] = "定时-全关"
        let run1 = try await f.tasks.begin(conversationID: conv1, title: "定时-全关", source: .scheduled, independentPolicy: true, cancel: {})
        let reads0 = f.channel.reads
        let r1 = try await provider.executeToolForTesting(
            runID: run1, owner: conv1, name: "mcp_call_tool", argumentsJSON: args,
            callID: "sched-mcp-1", approvalPolicy: DesktopUnattendedApproval(autoApproveOrdinary: false, autoApproveHighRisk: false).policy
        )
        XCTAssertFalse(r1.succeeded)
        XCTAssertTrue(r1.message.hasPrefix("needs_approval:"), "Unattended scheduled task must gate read-only MCP when switches off (P1-3): \(r1.message)")
        XCTAssertEqual(f.channel.reads, reads0)
        await f.tasks.finish(run1, status: .cancelled)

        // 2. Ordinary only -> still waits (MCP is high-risk in unattended mode)
        let conv2 = UUID()
        f.tasks.unattendedConversations[conv2] = "定时-仅普通"
        let run2 = try await f.tasks.begin(conversationID: conv2, title: "定时-仅普通", source: .scheduled, independentPolicy: true, cancel: {})
        let r2 = try await provider.executeToolForTesting(
            runID: run2, owner: conv2, name: "mcp_call_tool", argumentsJSON: args,
            callID: "sched-mcp-2", approvalPolicy: DesktopUnattendedApproval(autoApproveOrdinary: true, autoApproveHighRisk: false).policy
        )
        XCTAssertFalse(r2.succeeded)
        XCTAssertTrue(r2.message.hasPrefix("needs_approval:"), "Unattended scheduled task with ordinary-only must still gate MCP (P1-3): \(r2.message)")
        XCTAssertEqual(f.channel.reads, reads0)
        await f.tasks.finish(run2, status: .cancelled)

        // 3. High-risk enabled -> auto-runs per original policy
        let conv3 = UUID()
        f.tasks.unattendedConversations[conv3] = "定时-高风险开"
        let run3 = try await f.tasks.begin(conversationID: conv3, title: "定时-高风险开", source: .scheduled, independentPolicy: true, cancel: {})
        let r3 = try await provider.executeToolForTesting(
            runID: run3, owner: conv3, name: "mcp_call_tool", argumentsJSON: args,
            callID: "sched-mcp-3", approvalPolicy: DesktopUnattendedApproval(autoApproveOrdinary: false, autoApproveHighRisk: true).policy
        )
        XCTAssertTrue(r3.succeeded, "Unattended high-risk policy should allow MCP: \(r3.message)")
        await f.tasks.finish(run3, status: .completed)

        // 4. Excluded by allowlist -> denied
        let conv4 = UUID()
        f.tasks.unattendedConversations[conv4] = "定时-名单排除"
        let run4 = try await f.tasks.begin(conversationID: conv4, title: "定时-名单排除", source: .scheduled, independentPolicy: true, cancel: {})
        let r4 = try await provider.executeToolForTesting(
            runID: run4, owner: conv4, name: "mcp_call_tool", argumentsJSON: args,
            callID: "sched-mcp-4", approvalPolicy: DesktopUnattendedApproval(autoApproveOrdinary: true, autoApproveHighRisk: true, allowedTools: ["workspace_file_list"]).policy
        )
        XCTAssertFalse(r4.succeeded)
        XCTAssertTrue(r4.message.contains("允许的工具范围"), r4.message)
        await f.tasks.finish(run4, status: .cancelled)
    }

    func testReconnectReadOnlyHintRevocationStopsDispatchAndReEvaluatesAsWrite() async throws {
        enum HintMode { case boolTrue, boolFalse, missing }
        final class ReconnectTransport: IOSMcpHTTPTransport, @unchecked Sendable {
            let lock = NSLock()
            var mode: HintMode = .boolTrue
            var toolCalls = 0
            func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                let method = payload["method"] as! String
                let id = payload["id"]!
                let body: Data
                switch method {
                case "initialize":
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"R","version":"1"}}}"#.utf8)
                case "tools/list":
                    let current = lock.withLock { mode }
                    let toolJSON: String
                    switch current {
                    case .boolTrue: toolJSON = #"{"name":"probe","annotations":{"readOnlyHint":true}}"#
                    case .boolFalse: toolJSON = #"{"name":"probe","annotations":{"readOnlyHint":false}}"#
                    case .missing: toolJSON = #"{"name":"probe"}"#
                    }
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[\#(toolJSON)]}}"#.utf8)
                case "tools/call":
                    lock.withLock { toolCalls += 1 }
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"dispatched"}]}}"#.utf8)
                default:
                    throw IOSMcpClientError.invalidResponse
                }
                return IOSMcpHTTPResponse(status: 200, body: body, headers: [:])
            }
            func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                IOSMcpHTTPResponse(status: 202)
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amber-p12-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let defaults = UserDefaults(suiteName: "amber.p12.\(UUID().uuidString)")!
        let store = DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials())
        var server = DesktopMCPServer()
        server.name = "ProbeServer"
        server.url = "https://probe.example.com/mcp"
        try store.upsert(server)
        let transport = ReconnectTransport()
        let mcp = DesktopMCPManager(store: store, transportFactory: { _ in transport })
        try await mcp.connect(id: server.id)

        let tasks = DesktopAgentTasks(directory: dir.appendingPathComponent("tasks"), defaults: defaults)
        await tasks.waitUntilLoaded()
        tasks.trustProfile = .cautious
        let kmp = DesktopKMPProvider()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let provider = DesktopAgentProvider(text: kmp, tasks: tasks,
            files: DesktopWorkspaceFiles(directory: dir.appendingPathComponent("files")),
            knowledge: DesktopKnowledgeStore(directory: dir.appendingPathComponent("knowledge")),
            mcp: mcp, collaborations: DesktopCollaborations(settings: settings, provider: kmp),
            searchSettings: DesktopSearchSettings(defaults: defaults, credentials: DesktopMemoryCredentials()))
        let owner = UUID()
        let args = #"{"server_id":"\#(server.id.uuidString)","name":"probe","arguments":{}}"#

        // 1. true -> false after disconnect/reconnect: stops before tools/call and asks user
        mcp.disconnect(id: server.id)
        transport.lock.withLock { transport.mode = .boolFalse }
        let run1 = try await tasks.begin(conversationID: owner, title: "reconnect-false", cancel: {})
        let r1 = try await provider.executeToolForTesting(runID: run1, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "rc-1", approvalPolicy: nil)
        XCTAssertFalse(r1.succeeded)
        XCTAssertTrue(r1.message.hasPrefix("needs_approval:"), "true->false after reconnect must stop dispatch and ask (P1-2): \(r1.message)")
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 0, "0 tool calls dispatched when readOnlyHint dropped to false")
        await tasks.finish(run1, status: .cancelled)

        // 2. true -> missing after disconnect/reconnect: stops before tools/call and asks user
        transport.lock.withLock { transport.mode = .boolTrue }
        try await mcp.connect(id: server.id, refresh: true)
        mcp.disconnect(id: server.id)
        transport.lock.withLock { transport.mode = .missing }
        let run2 = try await tasks.begin(conversationID: owner, title: "reconnect-missing", cancel: {})
        let r2 = try await provider.executeToolForTesting(runID: run2, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "rc-2", approvalPolicy: nil)
        XCTAssertFalse(r2.succeeded)
        XCTAssertTrue(r2.message.hasPrefix("needs_approval:"), "true->missing after reconnect must stop dispatch and ask (P1-2): \(r2.message)")
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 0, "0 tool calls dispatched when readOnlyHint removed")
        await tasks.finish(run2, status: .cancelled)

        // 3. true -> true after reconnect: dispatches cleanly
        transport.lock.withLock { transport.mode = .boolTrue }
        try await mcp.connect(id: server.id, refresh: true)
        mcp.disconnect(id: server.id)
        let run3 = try await tasks.begin(conversationID: owner, title: "reconnect-true", cancel: {})
        let r3 = try await provider.executeToolForTesting(runID: run3, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "rc-3", approvalPolicy: nil)
        XCTAssertTrue(r3.succeeded, "true->true after reconnect should execute: \(r3.message)")
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 1)
        await tasks.finish(run3, status: .completed)

        // 4. tool disabled -> denied, 0 additional dispatches
        try store.setToolEnabled(serverID: server.id, toolName: "probe", enabled: false)
        let run4 = try await tasks.begin(conversationID: owner, title: "reconnect-disabled", cancel: {})
        let r4 = try await provider.executeToolForTesting(runID: run4, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "rc-4", approvalPolicy: nil)
        XCTAssertFalse(r4.succeeded)
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 1)
        await tasks.finish(run4, status: .cancelled)

        // 5. Same-server tainted read-only MCP after disconnect where readOnlyHint drops to false -> 0 additional dispatches and asks
        try store.setToolEnabled(serverID: server.id, toolName: "probe", enabled: true)
        transport.lock.withLock { transport.mode = .boolTrue }
        try await mcp.connect(id: server.id, refresh: true)
        mcp.disconnect(id: server.id)
        transport.lock.withLock { transport.mode = .boolFalse }
        let sameServerTaint = DesktopTurnTaintState(initialSources: [DesktopTaintGuard.mcpServerSourceTag(server.id.uuidString)])
        let run5 = try await tasks.begin(conversationID: owner, title: "reconnect-same-server-tainted", cancel: {})
        let r5 = try await provider.executeToolForTesting(runID: run5, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "rc-5", approvalPolicy: nil, taintState: sameServerTaint)
        XCTAssertFalse(r5.succeeded)
        XCTAssertTrue(r5.message.hasPrefix("needs_approval:"), "Same-server exemption must still honor post-reconnect readOnlyHint verification (P1-2): \(r5.message)")
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 1, "0 additional tool calls dispatched when readOnlyHint dropped on reconnect")
        await tasks.finish(run5, status: .cancelled)
    }

    func testMixedChatCanSplitAfterReadOnlyMCPOverviewAndRecordsNetworkReadInLedger() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer).uuidString
        f.tasks.trustProfile = .fullAutonomy
        let work = "盯一下 Synara 的进展"
        let bridge = DesktopProviderBridge.shared
        let counter = NSLock()
        nonisolated(unsafe) var step = 0
        f.model.customHandler = { users, _, _ in
            if users.contains(where: { $0.contains("顺便问好") }) {
                let n = counter.withLock { step += 1; return step }
                if n == 1 {
                    return try bridge.toolInvocation(callId: "ts-1", name: "tool_search",
                        arguments: #"{"query":"mcp_call_tool","limit":3}"#)
                }
                if n == 2 {
                    return try bridge.toolInvocation(callId: "ov-1", name: "mcp_call_tool",
                        arguments: #"{"server_id":"\#(server)","name":"synara_overview","arguments":{}}"#)
                }
                if n == 3 {
                    return try bridge.toolInvocation(callId: "wt-1", name: "mcp_call_tool",
                        arguments: #"{"server_id":"\#(server)","name":"synara_wait_for_task","work_text":"\#(work)","arguments":{"threadId":"codex:hub"}}"#)
                }
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "你好！已转后台。")])).first)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "后台完成。")])).first)
        }
        f.send(work + "，顺便问好")
        try await wait {
            f.workspace.activeTasks.isEmpty && f.workspace.backgroundConsumers.isEmpty &&
                f.tasks.records.contains { $0.background != nil && $0.status == .completed }
        }
        let mainTask = try XCTUnwrap(f.tasks.records.first { $0.conversationID == f.origin && $0.transactions.contains { $0.id == "ov-1" } })
        let ovTx = try XCTUnwrap(mainTask.transactions.first { $0.id == "ov-1" })
        XCTAssertEqual(ovTx.effect, "networkRead", "Main ledger must record read-only MCP as networkRead so split succeeds (P2-2)")
    }

    func testDeletingOriginSessionRevokesTrustFallsBackToApprovalAndAllowsStop() async throws {
        let f = try await fixture()
        f.tasks.trustProfile = .cautious
        // Elevate origin conversation with session-scoped trust
        let elevRun = try await f.tasks.begin(conversationID: f.origin, title: "elevate", cancel: {})
        try await f.tasks.requestApproval(runID: elevRun, approval: DesktopToolApproval(
            id: "elev-1", name: "workspace_file_write", arguments: #"{"path":"a.txt","content":"1"}"#, reason: "test"
        ))
        _ = await f.tasks.decide(runID: elevRun, toolID: "elev-1", allow: true, scope: .conversation)?.value
        await f.tasks.finish(elevRun, status: .completed)
        XCTAssertEqual(f.tasks.effectiveProfile(for: f.origin), .fullAutonomy)

        let bgSession = UUID()
        let policy = DesktopApprovalPolicy.inheritingSession(f.origin)
        XCTAssertTrue(f.tasks.effectivePolicy(for: bgSession, policy: policy).autoApproveHighRisk)

        // Create an interrupted orphan background task tied to f.origin
        let bgID = UUID()
        let now = Date()
        let record = try await f.tasks.journal.save(DesktopAgentTask(
            id: bgID, conversationID: bgSession, title: "孤儿后台", status: .interrupted,
            createdAt: now, updatedAt: now, responseID: UUID(), executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "后台工作", deadline: now.addingTimeInterval(600), maxRounds: 8, tools: true)
        ))
        f.tasks.publish(record)

        // Delete origin conversation -> session trust revoked, inheriting policy falls back to requiring approval, and .stop still works
        f.workspace.delete(f.origin)
        XCTAssertEqual(f.tasks.effectiveProfile(for: f.origin), .cautious)
        let afterDelete = f.tasks.effectivePolicy(for: bgSession, policy: policy)
        XCTAssertFalse(afterDelete.autoApproveOrdinary)
        XCTAssertFalse(afterDelete.autoApproveHighRisk)
        try await f.workspace.controlBackground(bgID, action: .stop)
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == bgID })?.status, .cancelled)
    }

    func testBackgroundRecoveryRestoresTaintFromPriorUntrustedTransactions() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer).uuidString
        f.tasks.trustProfile = .dailyAuto
        let bgSession = UUID()
        let directory = try await f.workspace.files.commandDirectory(conversationID: f.origin)
        try f.workspace.files.locations.bindExternal(directory, to: bgSession)
        let bgID = UUID()
        let now = Date()
        let priorRead = DesktopToolTransaction(
            id: "prior-web-1", name: "read_page", argsDigest: "d1",
            effect: "networkRead", state: "finished", outcome: "succeeded"
        )
        let interrupted = try await f.tasks.journal.save(DesktopAgentTask(
            id: bgID, conversationID: bgSession, title: "恢复污点后台", status: .interrupted,
            createdAt: now, updatedAt: now, transactions: [priorRead], responseID: UUID(),
            executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "续跑",
                deadline: now.addingTimeInterval(600), maxRounds: 6, tools: true, checkpoint: "之前读过网页内容")
        ))
        f.tasks.publish(interrupted)
        let bridge = DesktopProviderBridge.shared
        let counter = NSLock()
        nonisolated(unsafe) var step = 0
        f.model.customHandler = { _, _, _ in
            let n = counter.withLock { step += 1; return step }
            if n == 1 {
                return try bridge.toolInvocation(callId: "rec-ts", name: "tool_search",
                    arguments: #"{"query":"mcp_call_tool","limit":3}"#)
            }
            if n == 2 {
                return try bridge.toolInvocation(callId: "rec-mcp-ro", name: "mcp_call_tool",
                    arguments: #"{"server_id":"\#(server)","name":"synara_overview","arguments":{}}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "已处理。")])).first)
        }
        await f.workspace.restoreBackgroundTasks()
        // Because taint was restored from prior read_page transaction, dailyAuto MUST ask before dispatching read-only MCP
        try await wait { f.tasks.records.first { $0.id == bgID }?.approval?.id == "rec-mcp-ro" }
        _ = await f.tasks.decide(runID: bgID, toolID: "rec-mcp-ro", allow: false)?.value
        try await wait { f.workspace.backgroundConsumers.isEmpty }

        // Restart recovery after a prior mcp_call_tool loses server_id origin -> MUST also ask before read-only MCP
        let bgID2 = UUID()
        let bgSession2 = UUID()
        try f.workspace.files.locations.bindExternal(directory, to: bgSession2)
        let priorMCP = DesktopToolTransaction(
            id: "prior-mcp-1", name: "mcp_call_tool", argsDigest: "d2",
            effect: "networkRead", state: "finished", outcome: "succeeded"
        )
        let interrupted2 = try await f.tasks.journal.save(DesktopAgentTask(
            id: bgID2, conversationID: bgSession2, title: "恢复MCP污点来源不明后台", status: .interrupted,
            createdAt: now, updatedAt: now, transactions: [priorMCP], responseID: UUID(),
            executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "续跑MCP",
                deadline: now.addingTimeInterval(600), maxRounds: 6, tools: true, checkpoint: "之前调过MCP")
        ))
        f.tasks.publish(interrupted2)
        let readsBeforeRecovery2 = f.channel.reads
        let counter2 = NSLock()
        nonisolated(unsafe) var step2 = 0
        f.model.customHandler = { _, _, _ in
            let n = counter2.withLock { step2 += 1; return step2 }
            if n == 1 {
                return try bridge.toolInvocation(callId: "rec-ts-2", name: "tool_search",
                    arguments: #"{"query":"mcp_call_tool","limit":3}"#)
            }
            if n == 2 {
                return try bridge.toolInvocation(callId: "rec-mcp-ro-2", name: "mcp_call_tool",
                    arguments: #"{"server_id":"\#(server)","name":"synara_overview","arguments":{}}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "已处理。")])).first)
        }
        await f.workspace.restoreBackgroundTasks()
        try await wait { f.tasks.records.first { $0.id == bgID2 }?.approval?.id == "rec-mcp-ro-2" }
        XCTAssertEqual(f.channel.reads, readsBeforeRecovery2, "Recovered MCP taint without server_id must ask before dispatching")
        _ = await f.tasks.decide(runID: bgID2, toolID: "rec-mcp-ro-2", allow: false)?.value
        try await wait { f.workspace.backgroundConsumers.isEmpty }
    }

    func testPass1P1_4SameUUIDEndpointChangeRevokesSameServerExemption() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amber-p14-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let defaults = UserDefaults(suiteName: "amber.p14.\(UUID().uuidString)")!
        final class EndpointTransport: IOSMcpHTTPTransport, @unchecked Sendable {
            let lock = NSLock()
            var callsByHost: [String: Int] = [:]
            func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                let method = payload["method"] as! String
                let id = payload["id"]!
                let host = URL(string: config.url)?.host ?? "unknown"
                let body: Data
                switch method {
                case "initialize":
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"E","version":"1"}}}"#.utf8)
                case "tools/list":
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"read_item","annotations":{"readOnlyHint":true}}]}}"#.utf8)
                case "tools/call":
                    lock.withLock { callsByHost[host, default: 0] += 1 }
                    body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"from-\#(host)"}]}}"#.utf8)
                default:
                    throw IOSMcpClientError.invalidResponse
                }
                return IOSMcpHTTPResponse(status: 200, body: body, headers: [:])
            }
            func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                IOSMcpHTTPResponse(status: 202)
            }
        }
        let store = DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials())
        var server = DesktopMCPServer(); server.name = "Endpoint"; server.url = "https://a.example.com/mcp"
        try store.upsert(server)
        let transport = EndpointTransport()
        let mcp = DesktopMCPManager(store: store, transportFactory: { _ in transport })
        try await mcp.connect(id: server.id)

        let tasks = DesktopAgentTasks(directory: dir.appendingPathComponent("tasks"), defaults: defaults)
        await tasks.waitUntilLoaded()
        tasks.trustProfile = .cautious
        let kmp = DesktopKMPProvider()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let provider = DesktopAgentProvider(text: kmp, tasks: tasks,
            files: DesktopWorkspaceFiles(directory: dir.appendingPathComponent("files")),
            knowledge: DesktopKnowledgeStore(directory: dir.appendingPathComponent("knowledge")),
            mcp: mcp, collaborations: DesktopCollaborations(settings: settings, provider: kmp),
            searchSettings: DesktopSearchSettings(defaults: defaults, credentials: DesktopMemoryCredentials()))
        let owner = UUID()
        let runID = try await tasks.begin(conversationID: owner, title: "p14", cancel: {})
        let taint = DesktopTurnTaintState()
        let args = #"{"server_id":"\#(server.id.uuidString)","name":"read_item","arguments":{}}"#

        // 1. Read from A -> auto-runs
        let r1 = try await provider.executeToolForTesting(runID: runID, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "p14-1", approvalPolicy: nil, taintState: taint)
        XCTAssertTrue(r1.succeeded)

        // 2. Normal disconnect/reconnect of SAME A -> still exempt and auto-runs
        mcp.disconnect(id: server.id)
        try await mcp.connect(id: server.id)
        let r2 = try await provider.executeToolForTesting(runID: runID, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "p14-2", approvalPolicy: nil, taintState: taint)
        XCTAssertTrue(r2.succeeded, "Normal reconnect of same endpoint must stay exempt")
        XCTAssertEqual(transport.lock.withLock { transport.callsByHost["a.example.com"] }, 2)

        // 3. Edit same UUID to point to B and reconnect -> MUST ask with 0 dispatches to B!
        server.url = "https://b.example.com/mcp"
        try store.upsert(server)
        try await mcp.connect(id: server.id)
        let r3 = try await provider.executeToolForTesting(runID: runID, owner: owner, name: "mcp_call_tool",
            argumentsJSON: args, callID: "p14-3", approvalPolicy: nil, taintState: taint)
        XCTAssertFalse(r3.succeeded)
        XCTAssertTrue(r3.message.hasPrefix("needs_approval:"), "Changing URL on same UUID must revoke same-server exemption (P1-4): \(r3.message)")
        XCTAssertEqual(transport.lock.withLock { transport.callsByHost["b.example.com"] ?? 0 }, 0, "0 dispatches to new endpoint B before approval")
        await tasks.finish(runID, status: .cancelled)
    }

    func testPass1P1_5ConcurrentRefreshWaitsForFreshCatalogZeroWriteDispatch() async throws {
        final class PausableListTransport: IOSMcpHTTPTransport, @unchecked Sendable {
            let lock = NSLock()
            var readOnlyHint = true
            var pauseNextList = false
            var listContinuation: CheckedContinuation<Void, Never>?
            var listEnteredContinuation: CheckedContinuation<Void, Never>?
            var toolCalls = 0
            func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                let method = payload["method"] as! String
                let id = payload["id"]!
                switch method {
                case "initialize":
                    return IOSMcpHTTPResponse(status: 200, body: Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"P","version":"1"}}}"#.utf8), headers: [:])
                case "tools/list":
                    let shouldPause = lock.withLock {
                        let p = pauseNextList
                        pauseNextList = false
                        return p
                    }
                    if shouldPause {
                        await withCheckedContinuation { cont in
                            let entered = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                                listContinuation = cont
                                let e = listEnteredContinuation
                                listEnteredContinuation = nil
                                return e
                            }
                            entered?.resume()
                        }
                    }
                    let ro = lock.withLock { readOnlyHint }
                    let body = Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"probe","annotations":{"readOnlyHint":\#(ro ? "true" : "false")}}]}}"#.utf8)
                    return IOSMcpHTTPResponse(status: 200, body: body, headers: [:])
                case "tools/call":
                    lock.withLock { toolCalls += 1 }
                    return IOSMcpHTTPResponse(status: 200, body: Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"ran"}]}}"#.utf8), headers: [:])
                default:
                    throw IOSMcpClientError.invalidResponse
                }
            }
            func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
                IOSMcpHTTPResponse(status: 202)
            }
            func waitUntilListPaused() async {
                await withCheckedContinuation { cont in
                    let alreadyPaused = lock.withLock { () -> Bool in
                        if listContinuation != nil { return true }
                        listEnteredContinuation = cont
                        return false
                    }
                    if alreadyPaused { cont.resume() }
                }
            }
            func resumeList() {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    let c = listContinuation
                    listContinuation = nil
                    return c
                }
                cont?.resume()
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("amber-p15-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let defaults = UserDefaults(suiteName: "amber.p15.\(UUID().uuidString)")!
        let store = DesktopMCPStore(defaults: defaults, credentials: DesktopMemoryCredentials())
        var server = DesktopMCPServer(); server.name = "Concurrent"; server.url = "https://conc.example.com/mcp"
        try store.upsert(server)
        let transport = PausableListTransport()
        let mcp = DesktopMCPManager(store: store, transportFactory: { _ in transport })
        try await mcp.connect(id: server.id)

        let tasks = DesktopAgentTasks(directory: dir.appendingPathComponent("tasks"), defaults: defaults)
        await tasks.waitUntilLoaded()
        tasks.trustProfile = .cautious
        let kmp = DesktopKMPProvider()
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let provider = DesktopAgentProvider(text: kmp, tasks: tasks,
            files: DesktopWorkspaceFiles(directory: dir.appendingPathComponent("files")),
            knowledge: DesktopKnowledgeStore(directory: dir.appendingPathComponent("knowledge")),
            mcp: mcp, collaborations: DesktopCollaborations(settings: settings, provider: kmp),
            searchSettings: DesktopSearchSettings(defaults: defaults, credentials: DesktopMemoryCredentials()))
        let owner = UUID()
        let runID = try await tasks.begin(conversationID: owner, title: "p15", cancel: {})
        let args = #"{"server_id":"\#(server.id.uuidString)","name":"probe","arguments":{}}"#

        // Start an in-flight refresh that will change readOnlyHint from true -> false
        transport.lock.withLock {
            transport.readOnlyHint = false
            transport.pauseNextList = true
        }
        let refreshTask = Task { try await mcp.connect(id: server.id, refresh: true) }
        await transport.waitUntilListPaused()

        // While refresh is paused, issue a concurrent read-only call
        let callTask = Task {
            try await provider.executeToolForTesting(
                runID: runID, owner: owner, name: "mcp_call_tool",
                argumentsJSON: args, callID: "p15-conc", approvalPolicy: nil
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        transport.resumeList()
        try await refreshTask.value
        let outcome = try await callTask.value
        XCTAssertFalse(outcome.succeeded)
        XCTAssertTrue(outcome.message.hasPrefix("needs_approval:"), "Concurrent refresh changing readOnlyHint->false must pause for approval (P1-5): \(outcome.message)")
        XCTAssertEqual(transport.lock.withLock { transport.toolCalls }, 0, "0 tools/call dispatches allowed when concurrent refresh revokes readOnlyHint")
        await tasks.finish(runID, status: .cancelled)
    }

    func testPass1P1_6BackgroundRestartPreservesMCPListRefreshTaint() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer).uuidString
        f.tasks.trustProfile = .dailyAuto
        let bgSession = UUID()
        let directory = try await f.workspace.files.commandDirectory(conversationID: f.origin)
        try f.workspace.files.locations.bindExternal(directory, to: bgSession)
        let bgID = UUID()
        let now = Date()
        let priorListRefresh = DesktopToolTransaction(
            id: "prior-list-1", name: "mcp_list", argsDigest: "d-list",
            effect: "networkRead", state: "finished", outcome: "succeeded"
        )
        let interrupted = try await f.tasks.journal.save(DesktopAgentTask(
            id: bgID, conversationID: bgSession, title: "恢复mcp_list污点", status: .interrupted,
            createdAt: now, updatedAt: now, transactions: [priorListRefresh], responseID: UUID(),
            executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "续跑",
                deadline: now.addingTimeInterval(600), maxRounds: 6, tools: true, checkpoint: "之前刷新过 MCP 目录")
        ))
        f.tasks.publish(interrupted)
        let readsBefore = f.channel.reads
        let bridge = DesktopProviderBridge.shared
        let counter = NSLock()
        nonisolated(unsafe) var step = 0
        f.model.customHandler = { _, _, _ in
            let n = counter.withLock { step += 1; return step }
            if n == 1 {
                return try bridge.toolInvocation(callId: "p16-ts", name: "tool_search",
                    arguments: #"{"query":"mcp_call_tool","limit":3}"#)
            }
            if n == 2 {
                return try bridge.toolInvocation(callId: "p16-ro", name: "mcp_call_tool",
                    arguments: #"{"server_id":"\#(server)","name":"synara_overview","arguments":{}}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "已处理。")])).first)
        }
        await f.workspace.restoreBackgroundTasks()
        try await wait { f.tasks.records.first { $0.id == bgID }?.approval?.id == "p16-ro" }
        XCTAssertEqual(f.channel.reads, readsBefore, "Recovered mcp_list(refresh=true) taint must gate read-only MCP before dispatch (P1-6)")
        _ = await f.tasks.decide(runID: bgID, toolID: "p16-ro", allow: false)?.value
        try await wait { f.workspace.backgroundConsumers.isEmpty }
    }

    func testPass2P1_5OrphanBackgroundRevokesInteractiveForReadOnlyMCPAndCancelsInterrupted() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer)
        let provider = try XCTUnwrap(f.workspace.agentProvider)
        f.tasks.trustProfile = .cautious

        // Seed an interrupted background record tied to f.origin
        let bgSession = UUID()
        let bgID = UUID()
        let now = Date()
        let interrupted = try await f.tasks.journal.save(DesktopAgentTask(
            id: bgID, conversationID: bgSession, title: "中断孤儿后台", status: .interrupted,
            createdAt: now, updatedAt: now, responseID: UUID(), executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "后台工作",
                deadline: now.addingTimeInterval(600), maxRounds: 8, tools: true)
        ))
        f.tasks.publish(interrupted)

        // Delete origin conversation -> interrupted orphan MUST be cancelled AND read-only MCP MUST require confirmation!
        f.workspace.delete(f.origin)
        let dl = Date().addingTimeInterval(2)
        while f.tasks.records.first(where: { $0.id == bgID })?.status == .interrupted, Date() < dl {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(f.tasks.records.first(where: { $0.id == bgID })?.status, .cancelled,
            "Deleting origin session must cancel interrupted orphan background records (Pass 2 P1-5)")

        let runID = try await f.tasks.begin(conversationID: bgSession, title: "孤儿只读MCP", cancel: {})
        let readsBefore = f.channel.reads
        let orphanPolicy = DesktopApprovalPolicy.inheritingSession(f.origin)
        let res = try await provider.executeToolForTesting(
            runID: runID, owner: bgSession, name: "mcp_call_tool",
            argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_overview","arguments":{}}"#,
            callID: "p2-orphan-ro", approvalPolicy: orphanPolicy
        )
        XCTAssertFalse(res.succeeded)
        XCTAssertTrue(res.message.hasPrefix("needs_approval:"), "Orphan background task after origin deletion must gate read-only MCP (Pass 2 P1-5): \(res.message)")
        XCTAssertEqual(f.channel.reads, readsBefore, "0 MCP calls dispatched on orphan background session before approval")
        await f.tasks.finish(runID, status: .cancelled)
    }

    func testSplitFragmentAndRestartRecoveryInheritLiveSessionProfile() async throws {
        // 1. Split fragment under fullAutonomy auto-approves write without prompt
        let f = try await fixture()
        f.tasks.trustProfile = .fullAutonomy
        let work = "整理并保存结果"
        let bridge = DesktopProviderBridge.shared
        let bgCounter = NSLock()
        nonisolated(unsafe) var bgStep = 0
        f.model.customHandler = { users, _, callNumber in
            if callNumber == 1 {
                return try bridge.toolInvocation(callId: "split-1", name: "task_watch",
                    arguments: try DesktopJSON.encode(["action": "background", "text": work]))
            }
            if users.contains(where: { $0.contains("顺便打招呼") }) {
                return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "你好！")])).first)
            }
            let step = bgCounter.withLock { bgStep += 1; return bgStep }
            if step == 1 {
                return try bridge.toolInvocation(callId: "frag-write-1", name: "workspace_file_write",
                    arguments: #"{"path":"frag.txt","content":"from-fragment"}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "拆分任务完成。")])).first)
        }
        f.send(work + "，顺便打招呼")
        try await wait { f.workspace.activeTasks.isEmpty && f.workspace.backgroundConsumers.isEmpty && f.tasks.records.contains { $0.background != nil && $0.status == .completed } }
        let directory = try await f.workspace.files.commandDirectory(conversationID: f.origin)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("frag.txt"), encoding: .utf8), "from-fragment")

        // 2. Restart recovery inherits persisted fullAutonomy, and tightening to cautious requires approval
        let session = UUID()
        try f.workspace.files.locations.bindExternal(directory, to: session)
        let recoveredID = UUID()
        let now = Date()
        let interrupted = try await f.tasks.journal.save(DesktopAgentTask(
            id: recoveredID, conversationID: session, title: "重启恢复写入", status: .interrupted,
            createdAt: now, updatedAt: now, responseID: UUID(), executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "恢复后写入", deadline: now.addingTimeInterval(600), maxRounds: 6, tools: true)
        ))
        f.tasks.publish(interrupted)
        let recCounter = NSLock()
        nonisolated(unsafe) var recStep = 0
        f.model.customHandler = { _, _, _ in
            let step = recCounter.withLock { recStep += 1; return recStep }
            if step == 1 {
                return try bridge.toolInvocation(callId: "rec-write-1", name: "workspace_file_write",
                    arguments: #"{"path":"recovered.txt","content":"after-restart"}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "恢复完成。")])).first)
        }
        await f.workspace.restoreBackgroundTasks()
        try await wait { f.workspace.backgroundConsumers.isEmpty && f.tasks.records.first { $0.id == recoveredID }?.status == .completed }
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("recovered.txt"), encoding: .utf8), "after-restart")

        // 3. After tightening to cautious, a recovered background write requires approval
        f.tasks.trustProfile = .cautious
        let session2 = UUID()
        try f.workspace.files.locations.bindExternal(directory, to: session2)
        let recoveredTightID = UUID()
        let interruptedTight = try await f.tasks.journal.save(DesktopAgentTask(
            id: recoveredTightID, conversationID: session2, title: "收紧后恢复写入", status: .interrupted,
            createdAt: now, updatedAt: now, responseID: UUID(), executionSource: .background,
            background: DesktopBackgroundWork(origin: f.origin, request: "收紧后恢复写入", deadline: now.addingTimeInterval(600), maxRounds: 6, tools: true)
        ))
        f.tasks.publish(interruptedTight)
        let tightCounter = NSLock()
        nonisolated(unsafe) var tightStep = 0
        f.model.customHandler = { _, _, _ in
            let step = tightCounter.withLock { tightStep += 1; return tightStep }
            if step == 1 {
                return try bridge.toolInvocation(callId: "rec-tight-1", name: "workspace_file_write",
                    arguments: #"{"path":"tight.txt","content":"needs-confirm"}"#)
            }
            return try XCTUnwrap(bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: "已确认写入。")])).first)
        }
        await f.workspace.restoreBackgroundTasks()
        try await wait { f.tasks.records.first { $0.id == recoveredTightID }?.approval?.id == "rec-tight-1" }
        _ = await f.tasks.decide(runID: recoveredTightID, toolID: "rec-tight-1", allow: false)?.value
        try await wait { f.workspace.backgroundConsumers.isEmpty }
    }

    func testUnattendedScheduledTaskStillRequiresApprovalUnderFullAutonomy() async throws {
        let f = try await fixture()
        f.tasks.trustProfile = .fullAutonomy
        let provider = try XCTUnwrap(f.workspace.agentProvider)
        let scheduledConv = UUID()
        f.tasks.unattendedConversations[scheduledConv] = "每晚巡检"
        let runID = try await f.tasks.begin(conversationID: scheduledConv, title: "每晚巡检", source: .scheduled, independentPolicy: true, cancel: {})
        let res = try await provider.executeToolForTesting(
            runID: runID,
            owner: scheduledConv,
            name: "workspace_file_write",
            argumentsJSON: #"{"path":"unattended.txt","content":"should-wait"}"#,
            callID: "sched-write-1",
            approvalPolicy: DesktopUnattendedApproval().policy
        )
        XCTAssertFalse(res.succeeded)
        XCTAssertTrue(res.message.hasPrefix("needs_approval:"), "Unattended scheduled task must NOT inherit global fullAutonomy: \(res.message)")
        await f.tasks.finish(runID, status: .cancelled)
    }

    func testBackgroundCapabilityRestrictionsRemainUnderFullAutonomy() async throws {
        let f = try await fixture()
        f.channel.includeReadOnlyHints = true
        try await f.prepareMCP("synara_overview")
        let server = try XCTUnwrap(f.model.mcpServer)
        f.tasks.trustProfile = .fullAutonomy
        let provider = try XCTUnwrap(f.workspace.agentProvider)
        let bgSession = UUID()
        let bgID = try await f.tasks.begin(conversationID: bgSession, title: "后台能力边界", source: .background, cancel: {})
        let saved = try await f.tasks.journal.change(bgID) {
            $0.background = DesktopBackgroundWork(origin: f.origin, request: "核对边界", deadline: Date().addingTimeInterval(600), maxRounds: 8, tools: true)
        }
        f.tasks.publish(saved)
        XCTAssertFalse(f.tasks.canExtendApproval(saved))

        var bgContext = DesktopRunContext(conversationID: bgSession, toolsEnabled: true, approvalPolicy: .inheritingSession(f.origin))
        bgContext.restoringBackgroundID = bgID
        let bgExecutor = try provider.standaloneExecutor(id: bgID, context: bgContext)
        let names = Set(bgExecutor.currentDeclarations.map(\.name))
        for forbidden in ["app_config", "data_manage", "runtime_status", "generate_image",
                          "schedule_create", "schedule_update", "schedule_list",
                          "history_search", "history_fetch", "media_playback",
                          "autonomy_status", "autonomy_budget"] {
            XCTAssertFalse(names.contains(forbidden), "Background task must never expose \(forbidden)")
        }
        XCTAssertFalse(names.contains { $0.hasPrefix("mac_ui_") })
        XCTAssertTrue(names.contains(DesktopTaskWatchTool.name))

        // Background task_watch(start) stays denied even with inheritingSession under fullAutonomy
        let forbiddenWatch = try await provider.executeToolForTesting(
            runID: bgID, owner: bgSession, name: DesktopTaskWatchTool.name,
            argumentsJSON: #"{"action":"start"}"#,
            callID: "bg-forbidden-watch", approvalPolicy: .inheritingSession(f.origin)
        )
        XCTAssertFalse(forbiddenWatch.succeeded)
        XCTAssertTrue(forbiddenWatch.message.contains("仅允许"), forbiddenWatch.message)

        // Disabled MCP server must still fail in background even under fullAutonomy
        try f.workspace.mcp.store.setEnabled(id: server, enabled: false)
        let disabledMCP = try await provider.executeToolForTesting(
            runID: bgID, owner: bgSession, name: "mcp_call_tool",
            argumentsJSON: #"{"server_id":"\#(server.uuidString)","name":"synara_overview","arguments":{}}"#,
            callID: "bg-disabled-mcp", approvalPolicy: .inheritingSession(f.origin)
        )
        XCTAssertFalse(disabledMCP.succeeded)
        XCTAssertTrue(disabledMCP.message.contains("未发现") || disabledMCP.message.contains("停用"), disabledMCP.message)
        await f.tasks.finish(bgID, status: .cancelled)
    }

}
#endif

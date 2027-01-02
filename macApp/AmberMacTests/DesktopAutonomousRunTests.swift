#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

final class AutonomyModel: IOSAgentTextProvider, @unchecked Sendable {
    enum Reply: Sendable {
        case text(String), tool(String, String), batch([(String, String)]), failure(String), truncated, wait
        static let idle = Reply.text(#"{"result":"idle"}"#)
    }
    struct Request { let tools: Set<String>; let roles: [String]; let text: String }
    private let lock = NSLock()
    private var script = [Reply]()
    private var calls = [Request]()
    private var stopped = false
    private var usage = 150
    func reportUsage(_ tokens: Int) { lock.withLock { usage = tokens } }
    var requests: [Request] { lock.withLock { calls } }
    var cancelled: Bool { lock.withLock { stopped } }
    func enqueue(_ replies: Reply...) { lock.withLock { script += replies } }

    func generateText(providerSetting: ProviderSetting, messages: [UIMessage], params: TextGenerationParams) async throws -> MessageChunk {
        let request = Request(tools: Set(params.tools.map(\.name)), roles: messages.map { $0.role == .user ? "user" : $0.role == .system ? "system" : "assistant" },
            text: IosRunRequestSnapshotJsonBridge.shared.encodeMessages(messages: messages))
        let reply: Reply = lock.withLock {
            calls.append(request)
            guard !script.isEmpty else { XCTFail("unexpected autonomous request"); return .failure("unexpected") }
            return script.removeFirst()
        }
        let bridge = DesktopProviderBridge.shared
        func tool(_ name: String, _ arguments: String) throws -> UIMessage {
            try bridge.toolInvocation(callId: UUID().uuidString, name: name, arguments: arguments)
        }
        let answer: UIMessage
        var finish = "stop"
        switch reply {
        case .wait:
            do { try await Task.sleep(for: .seconds(30)) }
            catch { lock.withLock { stopped = true }; throw error }
            throw CancellationError()
        case .failure(let message): throw NSError(domain: "fixture", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
        case .truncated:
            answer = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: #"{"result":"idle"}"#)]))[0]
            finish = "length"
        case .text(let text):
            answer = try bridge.messages(json: DesktopJSON.encode([DesktopMessage(role: .assistant, text: text)]))[0]
        case .tool(let name, let args):
            answer = try tool(name, args)
            finish = "tool_calls"
        case .batch(let batch):
            let turns = try batch.map { try tool($0.0, $0.1) }
            let first = turns[0]
            answer = UIMessage(id: first.id, role: first.role, parts: turns.flatMap(\.parts), annotations: first.annotations,
                createdAt: first.createdAt, finishedAt: first.finishedAt, modelId: first.modelId, usage: nil, translation: nil)
            finish = "tool_calls"
        }
        let measured = lock.withLock { usage }
        return MessageChunk(id: "fixture", model: "chat", choices: [.init(index: 0, delta: nil, message: answer, finishReason: finish)],
            usage: TokenUsage(promptTokens: Int32(measured - 30), completionTokens: 30, cachedTokens: 0, totalTokens: Int32(measured), generationDurationMs: 0))
    }
}

@MainActor final class AutonomyFixture: DesktopScheduleActivity {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "amber.autonomy.\(UUID())"
    let model = AutonomyModel()
    final class Login { var accountID: String? = "synthetic-account-A" }
    let login = Login()
    let workspace: DesktopWorkspace
    let provider: DesktopAgentProvider
    let storage: DesktopMemoryConversationStorage
    let owner: UUID
    var scheduler: DesktopScheduler!
    var host: DesktopAutonomy!
    var now = Date(timeIntervalSince1970: 1_798_797_600) // 2027-01-01, UTC morning
    var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = .gmt; return c }
    var restraint: DesktopCloudRestraintSnapshot?
    var verified = [UUID:DesktopChatSyncMessage]()
    var starts = 0
    var scheduled = 0
    var notifications = 0
    func begin() { starts += 1 }
    func end() {}

    init(_ messages: [DesktopMessage] = [], persistTestNotes: Bool = false, localChat: Bool = false, diskBacked: Bool = false) async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials,
            loadCodexTokens: { [login] _ in
                login.accountID.map { .init(accessToken: "", refreshToken: "", expiresAtMillis: 0, accountId: $0) }
            }, loadSIWCCredentials: { [login] _ in
                login.accountID.map { .init(accessToken: nil, refreshToken: nil, idToken: nil, clientId: "fixture",
                    extAgentHostId: "fixture", expiresAtMillis: 0, earliestRefreshAtMillis: 0, scopes: [], subject: $0) }
            })
        let config = DesktopProviderConfiguration(name: "fixture", kind: .openAI,
            baseURL: localChat ? "http://localhost:11434/v1" : "https://example.invalid/v1", modelID: "chat")
        try settings.saveProvider(config, apiKey: localChat ? "" : "fixture")
        settings.selectModel(config.models[0].id)
        let chat = DesktopConversation(messages: messages)
        owner = chat.id
        storage = DesktopMemoryConversationStorage([chat])
        let chatStore: any DesktopConversationStorage
        if diskBacked {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            chatStore = DesktopKMPConversationStorage(directory: directory)
            _ = try await chatStore.save(chat)
        } else { chatStore = storage }
        let tasks = DesktopAgentTasks(directory: diskBacked ? directory.appendingPathComponent("journal") : nil, defaults: defaults)
        tasks.toolsEnabled = true
        let knowledge = DesktopKnowledgeStore(directory: directory.appendingPathComponent("knowledge"))
        let text = DesktopKMPProvider(settings: settings)
        let files = DesktopWorkspaceFiles(directory: directory.appendingPathComponent("files"))
        let mcp = DesktopMCPManager(store: DesktopMCPStore(defaults: defaults, credentials: credentials))
        let collaborations = DesktopCollaborations(settings: settings, provider: text)
        let search = DesktopSearchSettings(defaults: defaults, credentials: credentials)
        provider = DesktopAgentProvider(text: text, tasks: tasks, files: files, knowledge: knowledge, mcp: mcp,
            collaborations: collaborations, searchSettings: search)
        workspace = DesktopWorkspace(settings: settings, storage: chatStore, provider: provider, initialConversations: [chat],
            files: files, agentTasks: tasks, knowledge: knowledge,
            agentNotes: persistTestNotes ? DesktopAgentNotesStore(storageFile: directory.appendingPathComponent("test-notes.json")) : nil,
            mcp: mcp, collaborations: collaborations, searchSettings: search)
        provider.controlWorkspace = workspace
        now = calendar.startOfDay(for: now).addingTimeInterval(10 * 3600)
        scheduler = DesktopScheduler(store: DesktopScheduleStore(directory: directory), defaults: defaults, runner: { [weak self] _, slot in
            self?.scheduled += 1
            return .init(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed)
        }, clock: { [unowned self] in now }, calendar: { [unowned self] in calendar }, activity: self, timerEnabled: false)
        scheduler.onRunFinished = { [weak self] _, _ in self?.notifications += 1 }
        workspace.scheduler = scheduler
        await scheduler.waitUntilLoaded()
        await restart()
    }

    func restart(mailbox: (@MainActor () -> DesktopAutonomy.Mailbox?)? = nil) async {
        host = DesktopAutonomy(workspace: workspace, directory: directory, clock: { [unowned self] in now },
            calendar: { [unowned self] in calendar }, transport: model, mailbox: mailbox,
            restraint: { [unowned self] in restraint }, verifiedSync: { [unowned self] in verified })
        workspace.autonomy = host
        scheduler.autonomy = host
        host.reconcile()
        await host.flush()
    }

    func enable() async {
        await host.enable()
        await host.flush()
    }

    func tick(_ seconds: TimeInterval = 0) async {
        now.addTimeInterval(seconds)
        await host.flush()
        scheduler.tick()
        await host.flush()
    }

    func create(after seconds: Int64 = 3600, summary: String = "核对午饭") -> AutonomyModel.Reply {
        .text(#"{"result":"internal_update","operation":"create","summary":"\#(summary)","revisitAfter":\#(now.autonomyMillis + seconds * 1000)}"#)
    }

    func waitForRequest(_ count: Int) async throws {
        for _ in 0..<200 where model.requests.count < count { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.requests.count, count)
    }

    func verifyQuiet(_ expected: [DesktopMessage] = [], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(storage.values.count, 1, file: file, line: line)
        XCTAssertEqual(workspace.conversations.map(\.messages), [expected], file: file, line: line)
        XCTAssertEqual(storage.values.first?.messages, expected, file: file, line: line)
        XCTAssertTrue(workspace.agentTasks.records.isEmpty)
        XCTAssertTrue(workspace.agentNotes.listActive().isEmpty)
        XCTAssertTrue(workspace.personalTodos.list().isEmpty)
        XCTAssertEqual(workspace.collabUnreadCount, 0)
        XCTAssertNil(workspace.cloudSelf)
        XCTAssertFalse(workspace.voiceCall.isActive)
        XCTAssertTrue(scheduler.tasks.isEmpty)
        XCTAssertEqual(starts + scheduled + notifications, 0)
        XCTAssertFalse(host.running)
        XCTAssertNil(host.store.state.activeRun)
        let saved = try String(contentsOf: directory.appendingPathComponent("autonomy/state-v1.json"), encoding: .utf8)
        for marker in ["PRIVATE_FIXTURE", "[宿主事件]", "host-core-discipline"] {
            XCTAssertFalse(saved.contains(marker))
        }
    }

    func cleanup() {
        workspace.settings.defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor final class DesktopAutonomousRunTests: XCTestCase {
    func testIdleDoesNotReplayTheSameOpportunityAcrossRestart() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        await f.tick()
        XCTAssertTrue(f.model.requests.isEmpty)
        f.model.enqueue(.idle)
        await f.enable()
        await f.tick()
        await f.restart()
        await f.tick(3600)
        XCTAssertEqual(f.model.requests.map(\.roles), [["system"]])
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        XCTAssertEqual(f.host.store.state.tokens, 150)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        XCTAssertGreaterThan(try XCTUnwrap(f.host.nextDate), f.now)
        try f.verifyQuiet()
    }

    func testExplicitRejectionUsesOneEphemeralEvent() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.failure("at least one user message is required"), .idle)
        await f.enable()
        XCTAssertEqual(f.model.requests.map(\.roles), [["system"], ["system","user"]])
        XCTAssertTrue(f.model.requests.last?.text.contains("[宿主事件]") == true)
        XCTAssertEqual(f.host.store.state.last?.rounds.count, 2)
        XCTAssertEqual(f.host.store.state.runs, 1)
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        try f.verifyQuiet()
    }

    func testFailureEmptyAndTruncatedNeverRetry() async throws {
        for reply in [AutonomyModel.Reply.failure("429 quota"), .failure("timeout"), .failure("401 unauthorized"), .text(""), .truncated] {
            let f = try await AutonomyFixture()
            defer { f.cleanup() }
            f.model.enqueue(reply)
            await f.enable()
            await f.tick(3600)
            XCTAssertEqual(f.model.requests.count, 1)
            XCTAssertEqual(f.host.store.state.last?.result, .blocked)
            try f.verifyQuiet()
        }
    }

    func testDecisionRejectsExtraneousOrIllegalOutput() throws {
        for text in ["{}", "[]", #"{"result":"idle"} {}"#, #"{"result":"idle","message":"no"}"#,
            #"{"result":"internal_update","operation":"complete"}"#, #"{"result":"idle","sourceRefs":[]}"#,
            #"{"result":"blocked","budgetChange":{}}"#, #"{"result":"idle","operation":null}"#] {
            XCTAssertThrowsError(try AutonomousDecision.parse(text, review: false, now: 1))
        }
        XCTAssertEqual(try AutonomousDecision.parse("```json\n{\"result\":\"idle\"}\n```", review: false, now: 1).result, .idle)
    }

    func testRepeatedIdleBacksOffWithoutLoopAndSurvivesRestart() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle, .idle, .idle)
        await f.enable()
        let first = try XCTUnwrap(f.host.nextDate)
        let gap = first.timeIntervalSince(f.now)
        XCTAssertGreaterThan(gap, 3600)
        await f.restart()
        XCTAssertEqual(f.host.nextDate, first)
        for _ in 0..<10 { await f.tick() }
        XCTAssertEqual(f.model.requests.count, 1)
        await f.tick(gap)
        let second = try XCTUnwrap(f.host.nextDate)
        XCTAssertGreaterThan(second.timeIntervalSince(first), gap)
        await f.tick(second.timeIntervalSince(first))
        XCTAssertEqual(f.model.requests.count, 3)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        try f.verifyQuiet()
    }

    func testSuggestedWindowWithoutIntentAndTemporaryException() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"idle","nextOpportunityAt":\#(f.now.autonomyMillis + 600000)}"#), .idle)
        await f.enable()
        XCTAssertEqual(f.host.nextDate, f.now.addingTimeInterval(600))
        await f.tick(599)
        XCTAssertEqual(f.model.requests.count, 1)
        await f.tick(1)
        XCTAssertEqual(f.model.requests.count, 2)
        XCTAssertEqual(f.host.store.state.budget.cooldownMinutes, 15)
        XCTAssertTrue(f.host.store.state.audit.isEmpty)
        try f.verifyQuiet()
    }
}
#endif

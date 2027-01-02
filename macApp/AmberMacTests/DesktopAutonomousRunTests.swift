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

    init(_ messages: [DesktopMessage] = [], persistTestNotes: Bool = false, localChat: Bool = false, diskBacked: Bool = false, insightsDirectory: URL? = nil) async throws {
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
            insights: insightsDirectory.map { DesktopConversationInsights(directory: $0) },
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

    var webSearch: DesktopAutonomy.WebSearchHandler?
    var webRead: DesktopAutonomy.WebReadHandler?

    func restart(mailbox: (@MainActor () -> DesktopAutonomy.Mailbox?)? = nil) async {
        host = DesktopAutonomy(workspace: workspace, directory: directory, clock: { [unowned self] in now },
            calendar: { [unowned self] in calendar }, transport: model, mailbox: mailbox,
            restraint: { [unowned self] in restraint }, verifiedSync: { [unowned self] in verified },
            webSearch: webSearch, webRead: webRead)
        workspace.autonomy = host
        scheduler.autonomy = host
        host.reconcile()
        await host.flush()
    }

    /// Configures a paired cloud sync store with explicit server-accepted chat receipts for P0-2 / A3 tests.
    func pairCloudSync(gatewayId: String = "gw-fixture-1", deviceId: String = "mac-fixture-1",
                       chatSyncEnabled: Bool = true, acceptedMessages: [DesktopMessage] = []) throws {
        let conn = DesktopCloudConnection(gatewayId: gatewayId, name: "gw", addrs: ["example.invalid"],
                                          port: 47821, fingerprint: "fp", deviceId: deviceId)
        workspace.settings.defaults.set(try JSONEncoder().encode(conn), forKey: "desktop.cloudSelf.connection.v1")
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "tok")
        let cloud = DesktopCloudSelfStore(settings: workspace.settings, searchSettings: workspace.searchSettings,
                                          defaults: workspace.settings.defaults, tokens: tokens)
        cloud.chatSync.workspace = workspace
        cloud.setChatSync(chatSyncEnabled)
        let accepted = acceptedMessages.compactMap { msg -> (String, String)? in
            guard let row = DesktopChatSyncMessage.upload(msg, botID: nil, name: DesktopCloudSelfStore.deviceName) else { return nil }
            return (row.clientMessageId, row.text)
        }
        if !accepted.isEmpty { cloud.chatSync.recordAccepted(accepted, for: cloud) }
        workspace.cloudSelf = cloud
        var snap = restraint ?? .init()
        snap.quietHoursEnabled = false
        restraint = snap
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
    func testStatusUsesActualPlanWithoutReturningNotesOrChangingState() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        let host = try XCTUnwrap(f.host)
        func query() throws -> [String:Any] {
            let data = Data(try host.status(owner: f.owner, arguments: "{}").utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        }
        XCTAssertEqual(try query()["enabled"] as? Bool, false)
        XCTAssertThrowsError(try host.status(owner: UUID(), arguments: "{}"))
        XCTAssertThrowsError(try host.status(owner: f.owner, arguments: #"{"action":"enable"}"#))
        f.model.enqueue(.text(#"{"result":"note","summary":"留在本机的标记","reason":"私有理由标记"}"#))
        await f.enable()
        host.setGrant(.drafts, allowed: true)
        host.setLimit("cooldownMinutes", value: 180)
        let serial = host.store.state.serial
        let status = try query()
        let last = try XCTUnwrap(status["lastRun"] as? [String:Any])
        XCTAssertEqual(last["result"] as? String, "note")
        XCTAssertEqual(last["durationMs"] as? Int, 0)
        XCTAssertEqual(last["toolCalls"] as? Int, 0)
        XCTAssertEqual(last["modelCalls"] as? Int, 1)
        XCTAssertEqual(status["nextAtMs"] as? Int64, host.nextDate?.autonomyMillis)
        XCTAssertEqual(status["nextReason"] as? String, "cooldown_lock")
        XCTAssertEqual(status["dailyTokens"] as? Int, 150)
        XCTAssertEqual(status["dailyRuns"] as? Int, 1)
        XCTAssertEqual(status["pendingIntents"] as? Int, 0)
        let caps = try XCTUnwrap(status["capabilities"] as? [String:String])
        XCTAssertEqual(caps["drafts"], "local_draft_only")
        XCTAssertEqual(caps["continuation"], "not_granted")
        XCTAssertEqual(caps["contact"], "not_granted")
        let json = try host.status(owner: f.owner, arguments: "{}")
        for text in ["留在本机的标记", "私有理由标记", f.owner.uuidString, "example.invalid"] {
            XCTAssertFalse(json.contains(text))
        }
        XCTAssertEqual(host.store.state.serial, serial)
        host.setGrant(.continuation, allowed: true)
        let capsAfterGrant = try XCTUnwrap(try query()["capabilities"] as? [String:String])
        XCTAssertEqual(capsAfterGrant["continuation"], "account_only")
        host.setGrant(.continuation, allowed: false)
        host.suspend()
        XCTAssertTrue((try query()["blockedBy"] as? [String])?.contains("sleep") == true)
        f.restraint = .init()
        f.restraint?.quietHoursEnabled = true
        f.restraint?.quietHoursStart = "08:00"
        f.restraint?.quietHoursEnd = "14:00"
        f.restraint?.zoneId = "GMT"
        host.wake()
        await host.flush()
        XCTAssertEqual(try query()["nextReason"] as? String, "quiet_hours")
        XCTAssertEqual(try query()["nextAtMs"] as? Int64, host.nextDate?.autonomyMillis)
        XCTAssertEqual(f.model.requests.count, 1)
    }

    func testBothAutonomyAndMainChatCanReadStatusThroughTheEngine() async throws {
        let f = try await AutonomyFixture(localChat: true)
        defer { f.cleanup() }
        f.model.enqueue(.tool("autonomy_status", "{}"), .idle)
        await f.enable()
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        XCTAssertEqual(f.host.store.state.last?.tools, 1)
        XCTAssertTrue(f.model.requests.last?.text.contains("backoffLevel") == true)
        f.provider.testTransport = f.model
        f.model.enqueue(.tool("autonomy_status", "{}"), .text("已核对"))
        f.workspace.draft = "自检自主运行"
        f.workspace.send()
        try await f.waitForRequest(4)
        for _ in 0..<200 where f.workspace.isGenerating { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(f.model.requests[2].tools.contains("autonomy_status"))
        let last = try XCTUnwrap(f.model.requests.last)
        XCTAssertTrue(last.text.contains("lastRun"))
        XCTAssertTrue(last.text.contains("chat_busy"))
        XCTAssertEqual(f.workspace.selectedConversation?.messages.last?.text, "已核对")
    }

    func testCluesRespectHistoryAccessAndLocalOnlySources() async throws {
        let row = DesktopMessage(role: .user, text: "只在本机的独有短语")
        for localOnly in [false, true] {
            let f = try await AutonomyFixture([row])
            defer { f.cleanup() }
            if localOnly {
                var memory = DesktopMemoryRecord(content: "仅本机记忆正文")
                memory.localOnly = true
                memory.sourceConversationId = f.owner.uuidString
                memory.sourceMessageIds = [row.id.uuidString]
                _ = try f.workspace.knowledge.saveMemory(memory)
            } else { f.workspace.agentTasks.toolsEnabled = false }
            f.model.enqueue(.idle)
            await f.enable()
            let text = try XCTUnwrap(f.model.requests.first).text
            XCTAssertFalse(text.contains(row.text))
            XCTAssertFalse(text.contains("仅本机记忆正文"))
        }
    }

    func testRestoringToolAccessDoesNotWakeForTheSameConversation() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role: .user, text: "既有话题")])
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"idle","nextOpportunityAt":\#(f.now.autonomyMillis + 7200000)}"#))
        await f.enable()
        let original = try XCTUnwrap(f.host.nextDate)
        for enabled in [false, true] {
            f.workspace.agentTasks.toolsEnabled = enabled
            f.host.reconcile()
            await f.host.flush()
            XCTAssertEqual(f.host.nextDate, original)
        }
        XCTAssertEqual(f.model.requests.count, 1)
    }

    func testMultiBubbleRepliesKeepTheUserQuestionAndWithdrawalCancelsEarlyWake() async throws {
        let question = DesktopMessage(role: .user, text: "上海的展览开放吗？")
        let replies = (1...5).map { DesktopMessage(role: .assistant, text: "回复片段第\($0)条") }
        let f = try await AutonomyFixture([question] + replies)
        defer { f.cleanup() }
        f.model.enqueue(.text(#"{"result":"idle","nextOpportunityAt":\#(f.now.autonomyMillis + 7200000)}"#))
        await f.enable()
        let initial = try XCTUnwrap(f.model.requests.first)
        XCTAssertTrue(initial.text.contains(question.text))
        XCTAssertTrue(initial.text.contains("回复片段第5条"))
        XCTAssertTrue(initial.text.contains("回复片段第1条"))
        let scheduled = try XCTUnwrap(f.host.nextDate)
        func persist() async {
            f.workspace.persist(f.workspace.conversations[0])
            await f.workspace.persistence?.value
            await f.host.flush()
        }
        f.workspace.conversations[0].messages.append(.init(role: .user, text: "另一场呢？"))
        await persist()
        let early = try XCTUnwrap(f.host.nextDate)
        XCTAssertLessThan(early, scheduled)
        f.now.addTimeInterval(60)
        await persist()
        XCTAssertEqual(f.host.nextDate, early)
        f.workspace.conversations[0].messages.removeLast()
        await persist()
        XCTAssertEqual(f.host.nextDate, scheduled)
        await f.tick(900)
        XCTAssertEqual(f.model.requests.count, 1)
    }

    func testRecentCluesOnlyUseBoundedLocalVisibleChatAndNeverBecomeEvidence() async throws {
        var hidden = DesktopMessage(role: .user, text: "隐藏的旧线索")
        hidden.isHiddenFromTimeline = true
        let f = try await AutonomyFixture([
            DesktopMessage(role: .user, text: "周末展览会开放吗？", reasoning: "禁止读取的推理"),
            DesktopMessage(role: .assistant, text: "也许延长展期，有待核实。"),
            DesktopMessage(role: .user, text: "最近关注宋代绘画" + String(repeating: "山水", count: 4200) + "末端标记"),
            hidden
        ])
        defer { f.cleanup() }
        f.model.enqueue(.idle)
        await f.enable()
        let request = try XCTUnwrap(f.model.requests.first)
        XCTAssertTrue(request.text.contains("周末展览会开放吗"))
        XCTAssertTrue(request.text.contains("也许延长展期"))
        XCTAssertTrue(request.text.contains("最近关注宋代绘画"))
        for text in ["隐藏的旧线索", "禁止读取的推理"] { XCTAssertFalse(request.text.contains(text)) }
        XCTAssertEqual(request.roles, ["system"])
        XCTAssertEqual(f.host.store.state.last?.tools, 0)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        XCTAssertFalse(try DesktopJSON.encode(f.host.store.state).contains("最近关注宋代绘画"))
        XCTAssertEqual(f.host.store.state.last?.explanation, "模型未给出理由。")
    }

    func testSuggestedTimeWinsAfterQuietWindowsAndNewChatCoalesces() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle, .idle, .idle, .idle)
        await f.enable()
        for _ in 0..<3 {
            f.now = try XCTUnwrap(f.host.nextDate)
            await f.tick()
        }
        let proposal = try XCTUnwrap(f.host.nextDate)
        f.now = proposal
        f.model.enqueue(.text(#"{"result":"idle","nextOpportunityAt":\#(f.now.autonomyMillis + 3600000)}"#))
        await f.tick()
        XCTAssertEqual(f.host.nextDate, f.now.addingTimeInterval(3600))
        for text in ["聊聊展览", "还有开放时间呢？"] {
            f.now.addTimeInterval(60)
            f.workspace.conversations[0].messages.append(.init(role: .user, text: text))
            f.workspace.persist(f.workspace.conversations[0])
            await f.workspace.persistence?.value
            await f.host.flush()
            XCTAssertEqual(f.host.nextDate, f.now.addingTimeInterval(900))
            XCTAssertEqual(f.host.store.state.backoff, 0)
        }
        await f.restart()
        await f.tick(899)
        XCTAssertEqual(f.model.requests.count, 5)
        f.model.enqueue(.idle)
        await f.tick(1)
        XCTAssertEqual(f.model.requests.count, 6)
        XCTAssertTrue(f.model.requests.last?.text.contains("还有开放时间呢") == true)
    }

    func testIdleDoesNotReplayTheSameOpportunityAcrossRestart() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        await f.tick()
        XCTAssertTrue(f.model.requests.isEmpty)
        f.model.enqueue(.idle)
        await f.enable()
        await f.tick()
        let due = try XCTUnwrap(f.host.nextDate)
        await f.restart()
        await f.tick(due.timeIntervalSince(f.now) - 1)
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
        f.model.enqueue(.idle, .idle, .idle, .idle)
        await f.enable()
        let first = try XCTUnwrap(f.host.nextDate)
        let gap = first.timeIntervalSince(f.now)
        XCTAssertEqual(gap, 900)
        XCTAssertEqual(f.host.store.state.backoff, 0)
        await f.restart()
        XCTAssertEqual(f.host.nextDate, first)
        for _ in 0..<10 { await f.tick() }
        XCTAssertEqual(f.model.requests.count, 1)
        await f.tick(gap)
        let second = try XCTUnwrap(f.host.nextDate)
        XCTAssertEqual(second.timeIntervalSince(first), gap)
        XCTAssertEqual(f.host.store.state.backoff, 0)
        await f.tick(second.timeIntervalSince(first))
        let third = try XCTUnwrap(f.host.nextDate)
        XCTAssertGreaterThan(third.timeIntervalSince(second), gap)
        await f.tick(third.timeIntervalSince(second))
        let fourth = try XCTUnwrap(f.host.nextDate)
        XCTAssertGreaterThan(fourth.timeIntervalSince(third), third.timeIntervalSince(second))
        XCTAssertEqual(f.model.requests.count, 4)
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

#if !AMBER_MAC_PREVIEW && canImport(Shared)
extension DesktopAutonomousRunTests {
    func testSyntheticClueComparison() async throws {
        func record(_ name: String, _ request: AutonomyModel.Request) throws -> String {
            func prompt(_ any: Any) -> String? {
                if let s = any as? String, s.contains("自主机会，当前") { return s }
                if let a = any as? [Any] { return a.compactMap(prompt).first }
                if let a = any as? [String:Any] { return a.values.compactMap(prompt).first }
                return nil
            }
            let json = try JSONSerialization.jsonObject(with: Data(request.text.utf8))
            let system = try XCTUnwrap(prompt(json))
            let segment = system.components(separatedBy: "用单个 JSON 对象").first ?? ""
            let body = segment.range(of: "近期主聊节选").map { String(segment[$0.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            print("CLUE_BENCH \(name) \(DesktopContextBudget.estimate([DesktopMessage](), extraText: body)) \(body.count) \(body.replacingOccurrences(of: "\n", with: " "))")
            return body
        }
        let long = String(repeating: "这份展览资料是暂定安排。", count: 24) + "更正：展览改在星期六开幕。"
        let question = DesktopMessage(role: .user, text: "展览究竟哪天开幕？")
        let history = [question, DesktopMessage(role: .user, text: long)] +
            ["嗯", "啊", "哦", "行", "好", "收到"].map { DesktopMessage(role: .user, text: $0) }
        for (name, rows) in [("correction", history), ("quiet", Array(history.suffix(6))),
                             ("private", [DesktopMessage(role: .user, text: "密码是一棵树")])] {
            let f = try await AutonomyFixture(rows)
            defer { f.cleanup() }
            f.model.enqueue(.idle)
            await f.enable()
            let body = try record(name, XCTUnwrap(f.model.requests.first))
            if name == "correction" { XCTAssertTrue(body.contains("星期六开幕")) }
            else { XCTAssertTrue(body.isEmpty) }
        }
        let review = try await AutonomyFixture([question])
        defer { review.cleanup() }
        review.model.enqueue(review.create(after: 259200, summary: "展览日期"), .idle)
        await review.enable()
        review.workspace.conversations[0].messages.append(.init(role: .user, text: "展览正式推迟到下个月。"))
        review.workspace.persist(review.workspace.conversations[0])
        await review.workspace.persistence?.value
        await review.host.flush()
        await review.tick()
        let update = try record("review", XCTUnwrap(review.model.requests.last))
        XCTAssertTrue(update.contains("推迟到下个月"))
        XCTAssertFalse(update.contains(question.text))
        let f = try await AutonomyFixture([question])
        defer { f.cleanup() }
        let dto = DesktopChatSyncMessage(clientMessageId: "remote-answer", conversationKey: "primary",
            role: "assistant", text: "已核实，星期六。", attachmentPlaceholders: [],
            createdAtMs: f.now.autonomyMillis, originDeviceId: "air")
        var reply = try XCTUnwrap(dto.incoming(local: "mac"))
        let ref = question.resolvedOrigin(in: f.owner)
        reply.replyTo = .init(conversationId: ref.conversationId, originLedgerId: ref.originLedgerId,
                              eventId: ref.eventId, role: "user", preview: "")
        f.verified[reply.id] = dto
        _ = try await f.workspace.mergeChat([reply], key: "primary", check: {})
        f.model.enqueue(.idle)
        await f.enable()
        let answered = try record("answered", XCTUnwrap(f.model.requests.first))
        XCTAssertTrue(answered.isEmpty)

        // 6. Remote withdrawal via replyTo removes superseded question and stays silent.
        let withdrawFixture = try await AutonomyFixture([question])
        defer { withdrawFixture.cleanup() }
        let wDto = DesktopChatSyncMessage(clientMessageId: "remote-withdraw", conversationKey: "primary",
            role: "user", text: "撤回：不用查展览了。", attachmentPlaceholders: [],
            createdAtMs: withdrawFixture.now.autonomyMillis, originDeviceId: "air")
        var wMsg = try XCTUnwrap(wDto.incoming(local: "mac"))
        let qRef = question.resolvedOrigin(in: withdrawFixture.owner)
        wMsg.replyTo = .init(conversationId: qRef.conversationId, originLedgerId: qRef.originLedgerId,
                             eventId: qRef.eventId, role: "user", preview: "")
        withdrawFixture.verified[wMsg.id] = wDto
        _ = try await withdrawFixture.workspace.mergeChat([wMsg], key: "primary", check: {})
        withdrawFixture.model.enqueue(.idle)
        await withdrawFixture.enable()
        let withdrawn = try record("withdrawn", XCTUnwrap(withdrawFixture.model.requests.first))
        XCTAssertTrue(withdrawn.isEmpty)

        // 7. Key correction placed beyond the 5th message & >240 chars is retained.
        let filler = (1...6).map { DesktopMessage(role: .user, text: "先记录备选方案第\($0)项，具体细节之后再定。") }
        let lateCorrection = DesktopMessage(role: .user, text: String(repeating: "旧排期草案。", count: 50) + "更正：最终改到周日下午三点。")
        let after5 = try await AutonomyFixture(filler + [lateCorrection] + ["好", "收到", "行"].map { DesktopMessage(role: .user, text: $0) })
        defer { after5.cleanup() }
        after5.model.enqueue(.idle)
        await after5.enable()
        let after5Body = try record("correction_after_5th", XCTUnwrap(after5.model.requests.first))
        XCTAssertTrue(after5Body.contains("周日下午三点"))
        XCTAssertFalse(after5Body.contains("\"text\":\"收到\""))

        // 8. Over-budget (>32 items & >8000 chars) real competition: English correction must survive budget pressure.
        let bulk = (1...36).map { i in
            DesktopMessage(role: .user, text: "历史讨论条目\(i)：" + String(repeating: "普通日程背景说明。", count: 30))
        }
        let engCorrection = DesktopMessage(role: .user, text: "Correction: the design review moved to Sunday 3pm.")
        let compete = try await AutonomyFixture([engCorrection] + bulk)
        defer { compete.cleanup() }
        compete.model.enqueue(.idle)
        await compete.enable()
        let competeBody = try record("over_budget_competition", XCTUnwrap(compete.model.requests.first))
        XCTAssertTrue(competeBody.contains("moved to Sunday 3pm"), "Correction must survive >32 items / >8000 chars competition")
    }

    func testIntentThreeDayReviewIndependentFromFreeWakeupRhythm() async throws {
        let f = try await AutonomyFixture([DesktopMessage(role: .user, text: "三天后再核对展览日程")])
        defer { f.cleanup() }
        let threeDaysSeconds: Int64 = 259_200
        let expectedReviewAt = f.now.autonomyMillis + threeDaysSeconds * 1000
        f.model.enqueue(
            f.create(after: threeDaysSeconds, summary: "三天后核对展览"),
            .idle, // free wakeup 1
            .idle, // free wakeup 2 (backoff)
            .text(#"{"result":"deferred","operation":"defer","revisitAfter":\#(expectedReviewAt + 172_800_000)}"#)
        )
        await f.enable()
        let created = try XCTUnwrap(f.host.store.state.intents.first)
        XCTAssertEqual(created.revisitAfter, expectedReviewAt)
        // Free wakeup fires well before 3 days, without prematurely reviewing the 3-day intent.
        let freeWake = try XCTUnwrap(f.host.nextDate)
        XCTAssertLessThan(freeWake.autonomyMillis, expectedReviewAt)
        f.now = freeWake
        await f.tick()
        XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, 0)
        XCTAssertEqual(f.host.store.state.intents.first?.revisitAfter, expectedReviewAt)
        // Advance to second free wakeup; backoff must not alter the 3-day intent schedule.
        let freeWake2 = try XCTUnwrap(f.host.nextDate)
        XCTAssertLessThan(freeWake2.autonomyMillis, expectedReviewAt)
        f.now = freeWake2
        await f.tick()
        XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, 0)
        XCTAssertEqual(f.host.store.state.intents.first?.revisitAfter, expectedReviewAt)
        // Advance to exact 3-day review mark: intent is reviewed and deferred another 2 days intact.
        f.now = Date(autonomyMillis: expectedReviewAt)
        await f.tick()
        XCTAssertEqual(f.host.store.state.intents.first?.reviewCount, 1)
        XCTAssertEqual(f.host.store.state.intents.first?.revisitAfter, expectedReviewAt + 172_800_000)
    }

    func testClueExpansionAroundAuthorizedNeighborsAndSensitiveSummaryIsolation() async throws {
        let m1 = DesktopMessage(role: .user, text: "前文：打算下周去美术馆看展。", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let m2 = DesktopMessage(role: .user, text: "密码是一棵树", createdAt: Date(timeIntervalSince1970: 1_800_000_010)) // sensitive, must never appear
        let m3 = DesktopMessage(role: .user, text: "展览门票需要提前预约吗？", createdAt: Date(timeIntervalSince1970: 1_800_000_020))
        let m4 = DesktopMessage(role: .assistant, text: "后文：官方通常提前三天放票，待核实。", createdAt: Date(timeIntervalSince1970: 1_800_000_030))
        let f = try await AutonomyFixture([m1, m2, m3, m4])
        defer { f.cleanup() }
        try f.pairCloudSync(acceptedMessages: [m1, m3, m4])
        await f.restart()
        // Expand c2 (m3) with around=1 -> should get m1, m3, m4 and never m2.
        f.model.enqueue(
            .tool("history_fetch", #"{"message_id":"c2","around":1}"#),
            .text(#"{"result":"later","summary":"预约提醒：门票提前三天放票","sourceRefs":["r2"]}"#)
        )
        await f.enable()
        XCTAssertEqual(f.model.requests.count, 2)
        let secondReq = try XCTUnwrap(f.model.requests.last).text
        XCTAssertTrue(secondReq.contains("前文：打算下周去美术馆看展"))
        XCTAssertTrue(secondReq.contains("后文：官方通常提前三天放票"))
        XCTAssertFalse(secondReq.contains("密码是一棵树"))
        XCTAssertEqual(f.host.store.state.last?.result, .later)
        let savedPanel = await f.host.panel()
        let saved = try XCTUnwrap(savedPanel.notes.first)
        XCTAssertEqual(saved.share, .account)
        XCTAssertNotNil(saved.workId)
        XCTAssertEqual(saved.nextStep, "找机会聊")
        // Verify localOnly memory source blocks derived summary from becoming account note.
        var localMem = DesktopMemoryRecord(content: "本地仅限内容")
        localMem.localOnly = true
        localMem.sourceConversationId = f.owner.uuidString
        localMem.sourceMessageIds = [m3.id.uuidString]
        _ = try f.workspace.knowledge.saveMemory(localMem)
        f.host.reconcile()
        await f.host.flush()
        f.host.setGrant(.continuation, allowed: true)
        let model = try XCTUnwrap(f.workspace.settings.selectedProvider)
        // Once m3 is marked localOnly by a memory, the note citing m3 is invalidated and cannot leak to cloud chat.
        XCTAssertNil(f.host.continuation(owner: f.owner, user: .init(role: .user, text: "门票呢"), model: model))
    }
}
#endif

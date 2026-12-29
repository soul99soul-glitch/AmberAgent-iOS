import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor final class DesktopBoardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func task(_ name: String, enabled: Bool = true, next: TimeInterval? = 3600) -> DesktopScheduledTask {
        var value = DesktopScheduledTask(name: name, prompt: "x", schedule: .daily(hour: 9, minute: 0), createdAt: now.addingTimeInterval(-86_400))
        value.enabled = enabled
        value.nextRunAt = next.map { now.addingTimeInterval($0) }
        return value
    }

    private func run(_ status: DesktopScheduleRunStatus, ago: TimeInterval, summary: String? = nil) -> DesktopScheduleRunRecord {
        var value = DesktopScheduleRunRecord(startedAt: now.addingTimeInterval(-ago - 30), finishedAt: now.addingTimeInterval(-ago), status: status)
        value.summary = summary
        return value
    }

    /// Sessions as the gateway records them: fed through the real registry.
    private func session(_ id: String, _ state: TaskState, wait: WaitReason? = nil, ago: TimeInterval = 60, summary: String? = nil,
                         generated: String? = nil, agent: AgentKind = .claude, workItemId: String? = nil) -> SessionRecord {
        var registry = Registry()
        let at = now.addingTimeInterval(-ago)
        var start = GatewayEvent(agent: agent, kind: .promptSubmit, sessionId: id, cwd: "/Users/mi", timestamp: at, origin: .host)
        start.workItemId = workItemId
        start.summary = summary
        start.host = "Synara"
        let presence = { Presence(screenLocked: false, idleSeconds: 0) }
        _ = registry.ingest(start, config: GatewayConfig(), now: at, presence: presence)
        let kind: EventKind? = switch state {
        case .waiting: wait == .permission ? .permissionRequest : .turnStop
        case .stopped: .sessionEnd
        case .completed: nil
        default: nil
        }
        if let kind {
            _ = registry.ingest(GatewayEvent(id: "\(id)-2", agent: agent, kind: kind, sessionId: id, timestamp: at), config: GatewayConfig(), now: at, presence: presence)
        }
        var rec = registry.sessions["\(agent.rawValue):\(id)"]!
        if state == .completed { rec.state = .completed }
        rec.generatedTitle = generated
        return rec
    }

    func testColumnsOrderingAndTitles() {
        var daily = task("每日汇总", next: 7200)
        daily.recentRuns = [run(.completed, ago: 600, summary: "新增 3 个文件"), run(.skipped, ago: 900), run(.failed, ago: 3600)]
        let soon = task("周报", next: 600)
        let off = task("季度回顾", enabled: false, next: nil)
        let items = DesktopBoard.build(tasks: [daily, soon, off], live: [], paused: false, sessions: [
            session("a", .waiting, wait: .turnEnd, ago: 30, summary: "在 amber-macos 实现定时任务"),
            session("b", .running, ago: 10, summary: "长句", generated: "Amber 定时任务"),
            session("c", .stopped, ago: 8 * 86_400),
            session("d", .completed, ago: 120),
            session("e", .waiting, wait: .permission, ago: 40),
            session("codex", .waiting, wait: .turnEnd, summary: "请回复", agent: .codex),
            session("first", .waiting, wait: .permission, ago: 30, summary: "在 amber-macos 实现定时任务", agent: .amber, workItemId: "work:1"),
            session("second", .waiting, wait: .permission, ago: 40, agent: .amber, workItemId: "work:2"),
            session("third", .running, summary: "Amber 定时任务", agent: .amber, workItemId: "work:3"),
            session("old", .stopped, ago: 8 * 86_400, agent: .amber, workItemId: "work:4"),
        ], now: now)

        XCTAssertEqual(items.map(\.column), [.needsYou, .needsYou, .running, .scheduled, .scheduled, .done, .done])
        XCTAssertEqual(items[1].title, "mi", "a session with no prompt is still shown while it waits on you")
        XCTAssertFalse(items.contains { $0.id == "session:claude:d" }, "a session with no prompt has nothing to show once it ends")
        XCTAssertEqual(items[0].title, "在 amber-macos 实现定时任务")
        XCTAssertFalse(items.contains { $0.kind == .agentSession || $0.waitingForReply })
        XCTAssertEqual(items[2].title, "Amber 定时任务")
        XCTAssertEqual(items.filter { $0.column == .needsYou }.map(\.id), ["session:amber:first", "session:amber:second"])
        XCTAssertEqual(items.filter { $0.column == .running }.map(\.id), ["session:amber:third"])
        XCTAssertEqual(items.filter { $0.column == .scheduled }.map(\.title), ["周报", "每日汇总"], "soonest first; disabled tasks are not scheduled")
        let done = items.filter { $0.column == .done }
        XCTAssertEqual(done.map(\.title), ["每日汇总", "每日汇总"], "newest first; skipped and >7 day items dropped")
        XCTAssertEqual(done[0].detail, "新增 3 个文件")
        XCTAssertTrue(done[1].failed)
    }

    func testExternalSessionsNeverCreateCardsOrBadges() {
        for agent in [AgentKind.claude, .codex] {
            let records = [
                session("waiting", .waiting, wait: .turnEnd, summary: "等你回复", agent: agent),
                session("approval", .waiting, wait: .permission, agent: agent),
                session("running", .running, generated: "运行中", agent: agent),
                session("done", .completed, summary: "已完成", agent: agent)
            ]
            XCTAssertTrue(DesktopBoard.build(tasks: [], live: [], paused: false, sessions: records, now: now).isEmpty)
        }
    }

    func testLiveRunWaitingOnApprovalNeedsYouAndCarriesTheAnswerKey() throws {
        let daily = task("每日汇总")
        let approval = DesktopToolApproval(id: "call-1", name: "terminal_exec", arguments: "{\n \"command\": \"ls\"\n}", reason: "")
        let conversation = UUID()
        var items = DesktopBoard.build(tasks: [daily], live: [.init(taskID: daily.id, sessionKey: "amber:r1", approval: approval, conversationID: conversation)],
            paused: false, sessions: [], now: now)
        XCTAssertEqual(items.map(\.column), [.needsYou], "a running task is not also listed as scheduled")
        XCTAssertEqual(items[0].approval?.sessionKey, "amber:r1")
        XCTAssertEqual(items[0].approval?.highRisk, true)
        let encoded = try JSONEncoder().encode(XCTUnwrap(items[0].approval))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(fields["summary"] as? String, "terminal_exec: ls")
        XCTAssertEqual(fields["targetDeviceName"] as? String, items[0].approval?.targetDevice)
        XCTAssertEqual(items[0].approval?.detail, "{ \"command\": \"ls\" }")
        XCTAssertEqual(items[0].conversationId, conversation.uuidString)

        items = DesktopBoard.build(tasks: [daily], live: [.init(taskID: daily.id, sessionKey: nil, approval: approval, conversationID: nil)],
            paused: false, sessions: [], now: now)
        XCTAssertEqual(items[0].column, .needsYou)
        XCTAssertNil(items[0].approval, "without a gateway session the phone cannot answer it")

        items = DesktopBoard.build(tasks: [daily], live: [.init(taskID: daily.id, sessionKey: "amber:r1", approval: nil, conversationID: nil)],
            paused: false, sessions: [], now: now)
        XCTAssertEqual(items.map(\.column), [.running])
    }

    func testDelegatedApprovalKeepsLocalAndRemoteOwners() throws {
        let local = UUID().uuidString
        var event = GatewayEvent(agent: .amber, kind: .permissionRequest, sessionId: "run", timestamp: now)
        event.conversationId = local
        event.remoteConversationId = "phone-conversation"
        event.workItemId = "work:mac-1"
        event.tool = "terminal_exec"
        event.toolCallId = "call"
        event.requiresLocalApproval = true
        var registry = Registry()
        _ = registry.ingest(event, config: GatewayConfig(), now: now) { Presence(screenLocked: false, idleSeconds: 0) }
        let items = DesktopBoard.build(tasks: [], live: [], paused: false, sessions: Array(registry.sessions.values), now: now)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.column, .needsYou)
        XCTAssertEqual(item.conversationId, local)
        XCTAssertEqual(item.approval?.conversationId, "phone-conversation")
        XCTAssertEqual(item.approval?.workItemId, "work:mac-1")
        XCTAssertEqual(item.approval?.requiresLocalApproval, true)
    }

    func testRunsPerTaskCapPausedStateAndAmberSessionsAreNotDoubled() {
        var daily = task("每日汇总")
        daily.recentRuns = (1...6).map { run(.completed, ago: TimeInterval($0) * 600) }
        let items = DesktopBoard.build(tasks: [daily], live: [], paused: true,
            sessions: [session("r1", .running, agent: .amber)], now: now)
        XCTAssertEqual(items.filter { $0.column == .done }.count, DesktopBoard.runsPerTask)
        let scheduled = items.first { $0.column == .scheduled }
        XCTAssertNil(scheduled?.nextRunAt)
        XCTAssertTrue(scheduled?.detail.hasSuffix("已暂停") == true)
        XCTAssertFalse(items.contains { $0.kind == .agentSession }, "Amber's own runs come from the scheduler, not the gateway registry")
    }

    func testStaleOrphanOpenSessionIsExcludedWhileTrackedProcessSessionRemains() {
        var staleOrphan = session("stale-orphan", .waiting, wait: .turnEnd, ago: 25 * 3600, summary: "孤儿会话", agent: .amber, workItemId: "work:1")
        staleOrphan.process = nil

        var trackedLongRunning = session("tracked", .running, ago: 30 * 3600, summary: "有进程跟踪的长任务", agent: .amber, workItemId: "work:2")
        trackedLongRunning.process = ProcessIdentity(pid: 999, startSec: 1, startUsec: 0)

        let freshOrphan = session("fresh-orphan", .waiting, wait: .permission, ago: 2 * 3600, summary: "近期等待会话", agent: .amber, workItemId: "work:3")

        let items = DesktopBoard.build(
            tasks: [], live: [], paused: false,
            sessions: [staleOrphan, trackedLongRunning, freshOrphan],
            now: now
        )
        XCTAssertEqual(items.map(\.id), ["session:amber:fresh-orphan", "session:amber:tracked"])
        XCTAssertEqual(items.map(\.column), [.needsYou, .running])
    }

    func testLiveWorkspaceBoardNeverUsesFixturesAndNotificationRouterHandlesExistingAndDeletedConversation() async throws {
        let defaults = UserDefaults(suiteName: "amber.board.live.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let c1 = DesktopConversation(title: "定时任务结果会话", messages: [DesktopMessage(role: .assistant, text: "已完成")])
        let storage = DesktopMemoryConversationStorage([c1])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: NoopProvider(), initialConversations: [c1])
        XCTAssertTrue(workspace.boardItems(now: now).isEmpty, "without scheduler or real runs, board never fabricates fixture items")

        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: nil),
            defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: self.now, finishedAt: self.now, status: .completed) },
            clock: { self.now },
            timerEnabled: false
        )
        await scheduler.waitUntilLoaded()
        workspace.scheduler = scheduler
        XCTAssertTrue(workspace.boardItems(now: now).isEmpty, "empty scheduler produces zero board items, never fixtures")

        var task = DesktopScheduledTask(name: "真实早报", prompt: "生成早报", schedule: .daily(hour: 9, minute: 0), createdAt: now)
        task.nextRunAt = now.addingTimeInterval(1800)
        _ = await scheduler.save(task: task)
        let items = workspace.boardItems(now: now)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.title, "真实早报")
        XCTAssertEqual(items.first?.column, .scheduled)

        let router = DesktopNotificationRouter()
        var openedWindowCount = 0
        router.bind(workspace: workspace, openMainWindow: { openedWindowCount += 1 })
        await router.receive(conversationID: c1.id)?.value
        XCTAssertEqual(openedWindowCount, 1)
        XCTAssertEqual(workspace.selectedID, c1.id)
        XCTAssertNil(workspace.errorMessage)

        let deletedID = UUID()
        await router.receive(conversationID: deletedID)?.value
        XCTAssertEqual(openedWindowCount, 2)
        XCTAssertEqual(workspace.errorMessage, "通知对应的会话已删除，任务记录仍可在工作台查看。")
    }
}

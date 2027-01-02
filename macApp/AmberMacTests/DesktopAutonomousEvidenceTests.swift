#if !AMBER_MAC_PREVIEW && canImport(Shared)
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor final class DesktopAutonomousEvidenceTests: XCTestCase {
    func testSearchMemoryHistoryAndExpandKeepsAuthorizedTools() async throws {
        let user = DesktopMessage(role: .user, text: "《山河更鼓》的韩微", reasoning: "PRIVATE_FIXTURE")
        let guess = DesktopMessage(role: .assistant, text: "赵匡胤也许见过韩微")
        let correction = DesktopMessage(role: .user, text: "后来证实没见过")
        let messages = [user, guess, correction]
        let f = try await AutonomyFixture(messages)
        defer { f.cleanup() }
        var record = DesktopMemoryRecord(content: "山河更鼓的讨论")
        record.sourceConversationId = f.owner.uuidString
        record.sourceMessageIds = [user.id.uuidString]
        _ = try f.workspace.knowledge.saveMemory(record)
        let before = f.workspace.knowledge.memories
        f.model.enqueue(.tool("memory_tool", #"{"action":"search","query":"山河更鼓"}"#),
                        .tool("history_search", #"{"query":"韩微"}"#),
                        .tool("history_fetch", #"{"message_id":"r3"}"#), f.create())
        await f.enable()
        let requests = f.model.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.first?.tools, ["history_search","history_fetch","memory_tool","autonomy_status"])
        XCTAssertEqual(requests.last?.tools, requests.first?.tools)
        XCTAssertTrue(requests.allSatisfy { !$0.text.contains("PRIVATE_FIXTURE") && !$0.roles.contains("user") })
        XCTAssertTrue(requests.last?.text.contains("《山河更鼓》") == true)
        let intent = try XCTUnwrap(f.host.store.state.intents.first)
        XCTAssertEqual(Set(intent.sourceRefs.map(\.role)), ["user","assistant","memory"])
        XCTAssertEqual(f.workspace.knowledge.memories, before)
        XCTAssertEqual(f.host.store.state.last?.calls.values.filter { $0 == "finished" }.count, 3)
        try f.verifyQuiet(messages)
    }

    func testOnlyVisibleScopedBodyAndTraceableMemory() async throws {
        let user = DesktopMessage(role: .user, text: "韩微", reasoning: "PRIVATE_FIXTURE")
        var hidden = DesktopMessage(role: .assistant, text: "PRIVATE_FIXTURE")
        hidden.isHiddenFromTimeline = true
        var partial = DesktopMessage(role: .assistant, text: "PRIVATE_FIXTURE")
        partial.state = .streaming
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        let history = DesktopHistoryTools.autonomousHistory([user,hidden,partial], owner: f.owner, covered: [user.id])
        XCTAssertEqual(history.map(\.text), ["韩微"])
        XCTAssertEqual(history.first?.stale, true)
        for index in 0..<5 {
            var record = DesktopMemoryRecord(content: "PRIVATE_FIXTURE\(index)")
            record.sourceConversationId = f.owner.uuidString
            record.sourceMessageIds = [user.id.uuidString]
            switch index {
            case 0: record.archived = true
            case 1: record.localOnly = true
            case 2: record.sourceMessageIds = []
            case 3: record.expiresAt = 1
            default: record.sourceConversationId = UUID().uuidString
            }
            _ = try f.workspace.knowledge.saveMemory(record)
        }
        XCTAssertTrue(f.workspace.knowledge.autonomousMemories(owner: f.owner, now: f.now.autonomyMillis, history: history).isEmpty)
    }

    func testMemoryReadByHandleThenIdle() async throws {
        let user = DesktopMessage(role: .user, text: "讨论韩微")
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        var record = DesktopMemoryRecord(content: "韩微的人物线")
        record.sourceConversationId = f.owner.uuidString
        record.sourceMessageIds = [user.id.uuidString]
        _ = try f.workspace.knowledge.saveMemory(record)
        f.model.enqueue(.tool("memory_tool", #"{"action":"search","query":"韩微"}"#),
                        .tool("memory_tool", #"{"action":"read","id":"r1"}"#), .idle)
        await f.enable()
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        XCTAssertTrue(f.host.store.state.intents.isEmpty)
        try f.verifyQuiet([user])
    }

    func testLockedCharacterLimitReservesSpaceForFinalDecision() async throws {
        let user = DesktopMessage(role: .user, text: "山河" + String(repeating: "韩微", count: 3000) + "PRIVATE_FIXTURE")
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        f.scheduler.isPaused = true
        await f.host.enable()
        f.host.setLimit("characters", value: 4000)
        f.model.enqueue(.tool("history_search", #"{"query":"山河"}"#),
                        .tool("history_fetch", #"{"message_id":"r1"}"#), .idle)
        f.scheduler.isPaused = false
        await f.tick()
        XCTAssertEqual(f.model.requests.count, 3)
        XCTAssertTrue(f.model.requests.last?.text.contains("山河") == true)
        XCTAssertTrue(f.model.requests.allSatisfy { !$0.text.contains("PRIVATE_FIXTURE") && !$0.text.contains("�") })
        XCTAssertEqual(f.host.store.state.last?.result, .idle)
        try f.verifyQuiet([user])
    }

    func testUnlockedFetchCanReadPastSuggestedFourThousandCharacters() async throws {
        let user = DesktopMessage(role:.user,text:"开头" + String(repeating:"这是合成内容。",count:680) + "后面的新依据")
        let f = try await AutonomyFixture([user])
        defer { f.cleanup() }
        f.model.enqueue(.tool("history_search", #"{"query":"开头"}"#),
                        .tool("history_fetch", #"{"message_id":"r1"}"#), .idle)
        await f.enable()
        XCTAssertTrue(f.model.requests.last?.text.contains("后面的新依据") == true)
        let panel = await f.host.panel()
        XCTAssertTrue(panel.runs.first?.usage.contains { $0.unit == "读取字数" && $0.exceeded } == true)
        XCTAssertEqual(f.host.store.state.budget.characters, 4000)
        try f.verifyQuiet([user])
    }
}
#endif

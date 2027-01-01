import XCTest
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMemoryHealthTests: XCTestCase {
    func testRatiosUseRunMemoryPairsAndExcludeTopicsAndRestoredFacts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let events = IOSMemoryEventStore(directory: root)
        let health = IOSMemoryHealthStore(directory: root)
        XCTAssertNil(health.snapshot(records: [], events: events).citedRatio)
        XCTAssertNil(health.snapshot(records: [], events: events).residentInjectedChars)
        events.recordRecall(ids: [2, 3], runId: "run-a", cited: false, now: 100)
        events.recordRecall(ids: [2, 3], runId: "run-a", cited: false, now: 101)
        events.recordRecall(ids: [2], runId: "run-a", cited: true, now: 102)
        events.recordRecall(ids: [2], runId: "run-b", cited: true, now: 103) // Was not injected in b.
        XCTAssertEqual(events.records.count, 3)
        let invalidation = #"{"feature":"memory_invalidation"}"#
        XCTAssertTrue(events.append([MemoryEvent(id: "archive-3", type: .memoryArchived, conversationId: "c", memoryId: KotlinInt(value: 3),
                                                candidateId: nil, modelId: nil, message: invalidation, durationMs: nil,
                                                messageCount: nil, createdAt: 104)]))
        let records = [record(1, archived: true), record(2, supersedes: [1]), record(3, archived: true), record(9, kind: .topic)]
        let snapshot = health.snapshot(records: records, events: events)
        XCTAssertEqual(try XCTUnwrap(snapshot.supersededRatio), 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(snapshot.citedRatio, 0.5)
        let restored = [record(1), record(2, supersedes: [1]), record(3)]
        XCTAssertEqual(health.snapshot(records: restored, events: events).supersededRatio, 0)
    }

    func testResidentCountIsActualNavigationAndPersistsIndependentlyOfDeepPages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let health = IOSMemoryHealthStore(directory: root)
        let index = "<memory-wiki-index>\n[习惯](topics/3-习惯.md)\n</memory-wiki-index>"
        health.recordPrompt(residentChars: index.count, totalChars: index.count + 500, budget: 4000, truncated: false)
        let loaded = IOSMemoryHealthStore(directory: root)
        let snapshot = loaded.snapshot(records: [], events: IOSMemoryEventStore(directory: root))
        XCTAssertEqual(snapshot.residentInjectedChars, index.count)
        XCTAssertEqual(snapshot.maxPromptCharsBudget, 4000)
        XCTAssertEqual(loaded.latestPrompt?.totalMemoryPromptChars, index.count + 500)

        let uiSnapshot = MemoryHealthCheckSnapshot(snapshot)
        XCTAssertEqual(uiSnapshot.supersededRatio, snapshot.supersededRatio)
        XCTAssertEqual(uiSnapshot.citedRatio, snapshot.citedRatio)
        XCTAssertEqual(uiSnapshot.residentInjectedChars, snapshot.residentInjectedChars)
        XCTAssertEqual(uiSnapshot.maxPromptCharsBudget, snapshot.maxPromptCharsBudget)
        XCTAssertEqual(uiSnapshot.residentCharsText, "\(index.count) 字")
        XCTAssertEqual(uiSnapshot.residentBudgetText, "预算 4000 字")
    }

    func testOverBudgetCoreAndIndexStayIntact() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "resident.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let original = IosMemoryFactory.shared.snapshotRecords()
        defer {
            IosMemoryFactory.shared.replaceAll(records: original)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: { _ in nil })
        XCTAssertTrue(settings.restoreSnapshot(IosSettingsMutations.shared.setMemoryRuntimeEnabled(
            settings: settings.snapshot, enableCoreMemory: true, enableShortTermMemory: true, enableLongTermMemory: true
        )))
        let store = IOSMemoryPersistence(fileURL: root.appendingPathComponent("memories.json"))
        store.load()
        let builder = ChatRuntimeContextBuilder(sharedSettings: settings, mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(baseDirectory: root), miniAppRuntimeEnabled: false,
            memoryStore: store, promptRendererVersion: .v2)
        func assemble(extra: Int) throws -> String {
            let before = IosMemoryFactory.shared.snapshotRecords()
            let rows = (1...5).map { id in
                MemoryRecord(id: Int32(id), content: String(repeating: "字", count: 300 + extra / 5 + (id == 5 ? extra % 5 : 0)),
                             scope: .core, kind: .user, assistantId: "__global__", sourceConversationId: nil,
                             sourceMessageIds: [], supersedesIds: [], expiresAt: nil, confidence: 1, pinned: false,
                             archived: false, createdAt: 0, updatedAt: 1, lastUsedAt: nil, topicTitle: nil,
                             memberIds: [], lastReinforcedAt: nil)
            }
            IosMemoryFactory.shared.replaceAll(records: rows)
            XCTAssertTrue(store.persist(previousRecords: before))
            let text = builder.injectingRuntimeContext(into: [UIMessage.companion.user(prompt: "测试")])
                .map { $0.toText() }.joined()
            func block(_ tag: String) throws -> String {
                let start = try XCTUnwrap(text.range(of: "<\(tag)"))
                let end = try XCTUnwrap(text.range(of: "</\(tag)>", range: start.upperBound..<text.endIndex))
                return String(text[start.lowerBound..<end.upperBound])
            }
            let resident = try block("core-memory") + block("memory-wiki-index")
            XCTAssertEqual(store.health.latestPrompt?.residentChars, resident.count)
            XCTAssertEqual(store.health.latestPrompt?.residentTruncated, false)
            return resident
        }
        // Include the real wrappers, dates and metadata in the fixture's 2212 characters.
        let extra = 2212 - (try assemble(extra: 0)).count
        let standard = try assemble(extra: extra)
        XCTAssertEqual(standard.count, 2212)
        settings.residentBudget.set(2000)
        XCTAssertEqual(try assemble(extra: extra), standard)
        XCTAssertTrue(MemoryHealthCheckSnapshot(store.memoryHealthSnapshot(budget: settings.residentBudget.value)).overBudget)
        settings.residentBudget.set(4000)
        XCTAssertFalse(MemoryHealthCheckSnapshot(store.memoryHealthSnapshot(budget: settings.residentBudget.value)).overBudget)
    }

    func testLockedOverBudgetCard() async throws {
        let suite = "resident.card.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let budget = ResidentMemoryBudget(defaults: defaults)
        budget.set(2000)
        budget.locked = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let snapshot = MemoryHealthCheckSnapshot(residentInjectedChars: 2212, maxPromptCharsBudget: budget.value)
        let appeared = expectation(description: "常驻预算卡片已显示")
        let content = MemoryHealthCheckCard(snapshot: snapshot, budget: budget)
            .frame(width: 340)
            .onAppear { appeared.fulfill() }
        let host = UIHostingController(rootView: content)
        window.rootViewController = host
        window.makeKeyAndVisible()
        await fulfillment(of: [appeared], timeout: 2)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "ResidentBudget"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(budget.locked)
        XCTAssertEqual(budget.value, 2000)
    }

    private func record(_ id: Int32, archived: Bool = false, supersedes: [Int32] = [], kind: MemoryKind = .project) -> MemoryRecord {
        MemoryRecord(id: id, content: "记忆", scope: .longTerm, kind: kind, assistantId: "__long_term__",
                     sourceConversationId: nil, sourceMessageIds: [], supersedesIds: supersedes.map { KotlinInt(value: $0) },
                     expiresAt: nil, confidence: 1, pinned: false, archived: archived,
                     createdAt: 1, updatedAt: 2, lastUsedAt: nil, topicTitle: kind == .topic ? "主题" : nil,
                     memberIds: [], lastReinforcedAt: nil)
    }
}

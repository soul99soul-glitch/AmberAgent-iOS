import XCTest
@testable import AmberMac

@MainActor
final class DesktopSqliteConversationStorageTests: XCTestCase {
    private final class IdleProvider: DesktopTextProvider {
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            DesktopGeneration()
        }
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-sqlite-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testLegacyJsonMigrationIsLosslessAndPreservesOriginalFiles() async throws {
        let seedDir = try makeTempDir("legacy-seed")
        let dir = try makeTempDir("legacy")
        defer {
            try? FileManager.default.removeItem(at: seedDir)
            try? FileManager.default.removeItem(at: dir)
        }

        // Produce a canonical KMP Conversation JSON document identical to JsonConversationStorage output.
        let convID = UUID()
        let userMsgID = UUID()
        let assistantMsgID = UUID()
        let seedStorage = DesktopKMPConversationStorage(directory: seedDir)
        let seedConversation = DesktopConversation(
            id: convID,
            title: "旧版 JSON 历史对话",
            updatedAt: Date(timeIntervalSince1970: 1_761_473_100),
            messages: [
                DesktopMessage(id: userMsgID, role: .user, text: "旧版历史问题 nebula-migration-42"),
                DesktopMessage(id: assistantMsgID, role: .assistant, text: "旧版完整回答，迁移后必须一字不差。"),
            ],
            isPinned: true
        )
        let savedSeed = try await seedStorage.save(seedConversation)
        let legacyDocument = try await seedStorage.exportDocument(savedSeed)

        let legacyURL = dir.appendingPathComponent("\(convID.uuidString.lowercased()).json")
        try Data(legacyDocument.utf8).write(to: legacyURL, options: .atomic)
        let originalBytes = try Data(contentsOf: legacyURL)

        let storage = DesktopKMPConversationStorage(directory: dir)
        let summaries = try await storage.listSummaries()
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.id, convID)
        XCTAssertEqual(summary.title, "旧版 JSON 历史对话")
        XCTAssertTrue(summary.isPinned)
        XCTAssertEqual(summary.messageCount, 2)
        let isFallback = await storage.isReadOnlyLegacyFallback()
        XCTAssertFalse(isFallback)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("amber-conversations.db").path))

        let window = try await storage.loadHotWindow(convID, minTail: 80, hardCap: 400)
        XCTAssertEqual(window?.conversation.messages.map(\.id), [userMsgID, assistantMsgID])
        XCTAssertEqual(window?.conversation.messages[0].text, "旧版历史问题 nebula-migration-42")
        XCTAssertEqual(window?.conversation.messages[1].text, "旧版完整回答，迁移后必须一字不差。")

        // Original JSON file must stay untouched on disk.
        XCTAssertEqual(try Data(contentsOf: legacyURL), originalBytes)

        // FTS5 index rebuilt during migration finds migrated content immediately.
        let hits = try await storage.search("nebula-migration-42")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].conversationID, convID)
        XCTAssertEqual(hits[0].messageID, userMsgID)
    }

    func testWorkspaceHotWindowPagingIncrementalSaveAndFts5JumpPreserveOlderHistory() async throws {
        let dir = try makeTempDir("paging")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seedStorage = DesktopKMPConversationStorage(directory: dir)
        let convID = UUID()
        let messages: [DesktopMessage] = (0..<120).map { idx in
            let role: DesktopMessageRole = idx.isMultiple(of: 2) ? .user : .assistant
            let text = idx == 3 ? "早期关键线索星云索引 starlight-ledger-7788" : "历史消息第 \(idx) 条"
            return DesktopMessage(id: UUID(), role: role, text: text)
        }
        let seed = DesktopConversation(id: convID, title: "长对话分页测试", updatedAt: Date(), messages: messages)
        _ = try await seedStorage.save(seed)

        let defaults = UserDefaults(suiteName: "amber.sqlite.test.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopKMPConversationStorage(directory: dir)
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: IdleProvider())
        await workspace.waitUntilLoaded()

        XCTAssertEqual(workspace.selectedID, convID)
        XCTAssertEqual(workspace.summaries.first?.messageCount, 120)
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 80)
        XCTAssertTrue(workspace.hasOlderMessages(for: convID))
        XCTAssertEqual(workspace.selectedConversation?.messages.first?.id, messages[40].id)
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.id, messages[119].id)

        // Incremental save appends one message to the loaded window without losing the 40 older messages.
        let appended = DesktopMessage(id: UUID(), role: .user, text: "窗口增量新消息")
        workspace.conversations[0].messages.append(appended)
        workspace.persist(workspace.conversations[0])
        _ = await workspace.flushConversationWrites()

        XCTAssertEqual(workspace.summaries.first?.messageCount, 121)
        let fullAfterSave = try await storage.load(convID)
        XCTAssertEqual(fullAfterSave?.messages.count, 121)
        XCTAssertEqual(fullAfterSave?.messages.first?.id, messages[0].id)
        XCTAssertEqual(fullAfterSave?.messages.last?.id, appended.id)

        // Export from windowed state still contains all 121 messages.
        let exportedJSON = try await storage.exportDocumentInWindow(
            workspace.conversations[0],
            windowStartSeq: workspace.windowStartSeq(for: convID)
        )
        XCTAssertTrue(exportedJSON.contains("starlight-ledger-7788"))
        XCTAssertTrue(exportedJSON.contains("窗口增量新消息"))

        // FTS5 search finds the early message outside the hot window, and ensureMessageLoaded pulls it into memory.
        let hits = try await storage.search("starlight-ledger-7788")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].messageID, messages[3].id)

        let loadedTarget = await workspace.ensureMessageLoaded(messages[3].id, in: convID)
        XCTAssertTrue(loadedTarget)
        XCTAssertTrue(workspace.selectedConversation?.messages.contains(where: { $0.id == messages[3].id }) == true)
        XCTAssertTrue(workspace.hasOlderMessages(for: convID))

        // Loading the remaining older page completes full history.
        let remaining = await workspace.loadOlderMessages(for: convID, limit: 60)
        XCTAssertEqual(remaining, 3)
        XCTAssertFalse(workspace.hasOlderMessages(for: convID))
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 121)
    }
}

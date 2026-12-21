import PDFKit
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

    func testMediaInPortableDocumentSurvivesRemovalOfOriginalFile() async throws {
        let dir = try makeTempDir("portable")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("录音 sample.mp3")
        let bytes = Data(repeating: 73, count: 20_000)
        try bytes.write(to: source)
        let attachment = try await DesktopDocumentImport.read(source)
        let local = try XCTUnwrap(attachment.preservedFileURL)
        defer { try? FileManager.default.removeItem(at: local) }
        let message = try DesktopKMPProvider().userMessage(id: UUID(), text: "听听", attachments: [.init(attachment)])
        let storage = DesktopKMPConversationStorage(directory: dir)
        let saved = try await storage.save(DesktopConversation(messages: [message]))
        let document = try await storage.exportDocumentInWindow(saved, windowStartSeq: .min)
        try FileManager.default.removeItem(at: local)
        let withoutFile = try await storage.exportDocument(saved)
        XCTAssertTrue(withoutFile.contains("听听"))
        XCTAssertFalse(withoutFile.contains("data:audio/"))
        var imported = try await storage.normalizeImport(document)
        let audio = try XCTUnwrap(imported.messages.first?.audios.first)
        XCTAssertEqual(audio.fileName, source.lastPathComponent)
        XCTAssertEqual(audio.fileSizeBytes, Int64(bytes.count))
        XCTAssertTrue(audio.url == "data:audio/mpeg;base64," + bytes.base64EncodedString())
        XCTAssertTrue(saved.messages.first?.audios.first?.url.hasPrefix("file:") == true)
        imported.id = UUID()
        _ = try await storage.save(imported)
        let reopened = try await storage.loadHotWindow(imported.id)
        let reference = try XCTUnwrap(reopened?.conversation.messages.first?.audios.first?.url)
        XCTAssertTrue(reference.hasPrefix("amber-blob://"))
        let playable = try XCTUnwrap(DesktopMediaURLResolver.resolve(reference, defaultExtension: "mp3"))
        XCTAssertTrue(playable.isFileURL)
        XCTAssertEqual(try Data(contentsOf: playable), bytes)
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

    @MainActor private final class ControlledStorage: DesktopConversationStorage {
        let disk: DesktopKMPConversationStorage
        var readOnly = false
        var writes = 0
        var failDelete = true
        var failExport = false
        var failSave = false
        var failPrefixRead = false
        var pageGate: CheckedContinuation<Void, Never>?
        var pausePage = false
        init(_ directory: URL) { disk = DesktopKMPConversationStorage(directory: directory) }

        func loadAll() async throws -> [DesktopConversation] { try await disk.loadAll() }
        func loadHotWindow(_ id: UUID, minTail: Int, hardCap: Int) async throws -> DesktopConversationWindow? {
            try await disk.loadHotWindow(id, minTail: minTail, hardCap: hardCap)
        }
        func loadOlderMessages(_ id: UUID, beforeSeq: Int64, limit: Int) async throws -> DesktopOlderMessagesPage {
            if failPrefixRead { throw CocoaError(.fileReadNoPermission) }
            if pausePage { await withCheckedContinuation { pageGate = $0 } }
            return try await disk.loadOlderMessages(id, beforeSeq: beforeSeq, limit: limit)
        }
        func loadOlderMessagesUntil(_ id: UUID, messageID: UUID, beforeSeq: Int64) async throws -> DesktopOlderMessagesPage {
            try await disk.loadOlderMessagesUntil(id, messageID: messageID, beforeSeq: beforeSeq)
        }
        func save(_ conversation: DesktopConversation) async throws -> DesktopConversation {
            writes += 1
            return try await disk.save(conversation)
        }
        func saveWindow(_ conversation: DesktopConversation, windowStartSeq: Int64) async throws -> DesktopConversationWindow {
            writes += 1
            if failSave { throw CocoaError(.fileWriteNoPermission) }
            return try await disk.saveWindow(conversation, windowStartSeq: windowStartSeq)
        }
        func updateMetadata(_ id: UUID, title: String?, isPinned: Bool?) async throws { writes += 1 }
        func delete(_ id: UUID) async throws {
            writes += 1
            if failDelete { failDelete = false; throw CocoaError(.fileWriteNoPermission) }
            try await disk.delete(id)
            throw DesktopConversationDeletionError.interactionCleanupFailed
        }
        func isReadOnlyLegacyFallback() async -> Bool { readOnly }
        func exportDocumentInWindow(_ conversation: DesktopConversation, windowStartSeq: Int64) async throws -> String {
            if failExport { throw CocoaError(.fileReadNoPermission) }
            return try await disk.exportDocumentInWindow(conversation, windowStartSeq: windowStartSeq)
        }
        func exportDocument(_ conversation: DesktopConversation) async throws -> String {
            try await disk.exportDocument(conversation)
        }
    }

    private func thread() -> DesktopConversation {
        DesktopConversation(title: "分页样本", messages: (0..<120).map { index in
            DesktopMessage(role: index.isMultiple(of: 2) ? .user : .assistant, text: "row-\(index)")
        })
    }

    private func open(_ storage: any DesktopConversationStorage,
                      insights: DesktopConversationInsights? = nil) async throws -> DesktopWorkspace {
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.window.\(UUID())")!,
            credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "test-model"
        try settings.saveProvider(config, apiKey: "test-key")
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: IdleProvider(), insights: insights)
        await workspace.waitUntilLoaded()
        return workspace
    }

    func testChatSyncDeduplicatesColdPrefixAndRollsBackFailedMerge() async throws {
        let dir = try makeTempDir("chat-sync")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        let thread = thread()
        _ = try await storage.disk.save(thread)
        let workspace = try await open(storage)
        let initial = try XCTUnwrap(workspace.selectedConversation)
        let window = try XCTUnwrap(workspace.conversationWindows[thread.id])
        XCTAssertTrue(window.hasOlder)
        var replay = try XCTUnwrap(thread.messages.first)
        replay.createdAt = Date().addingTimeInterval(3600)
        XCTAssertFalse(initial.messages.contains { $0.id == replay.id })
        let before = storage.writes
        let handled = try await workspace.mergeChat([replay], key: "primary", check: {})
        XCTAssertTrue(handled)
        XCTAssertEqual(storage.writes, before)
        let earlier = DesktopMessage(role: .assistant, text: "earlier", createdAt: .distantPast)
        storage.failSave = true
        do {
            _ = try await workspace.mergeChat([earlier], key: "primary", check: {})
            XCTFail("A failed write must not acknowledge the page")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown) }
        XCTAssertEqual(workspace.selectedConversation, initial)
        XCTAssertEqual(workspace.conversationWindows[thread.id], window)
        XCTAssertFalse(workspace.chatSyncBusy(thread.id))
        storage.failSave = false
        let retried = try await workspace.mergeChat([earlier], key: "primary", check: {})
        XCTAssertTrue(retried)
        let saved = try await storage.disk.load(thread.id)
        XCTAssertEqual(saved?.messages.map(\.id), [earlier.id] + thread.messages.map(\.id))
    }

    func testFailedDeleteRestoresWindowButFailedCleanupDoesNotResurrectConversation() async throws {
        let dir = try makeTempDir("rollback")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        let original = thread()
        _ = try await storage.disk.save(original)
        let workspace = try await open(storage)
        let state = try XCTUnwrap(workspace.conversationWindows[original.id])
        XCTAssertTrue(state.hasOlder)
        workspace.delete(original.id)
        _ = await workspace.flush()
        XCTAssertEqual(workspace.conversationWindows[original.id], state)
        let extra = DesktopMessage(role: .user, text: "after rollback")
        workspace.conversations[0].messages.append(extra)
        workspace.persist(workspace.conversations[0])
        _ = await workspace.flush()
        let full = try await storage.disk.load(original.id)
        XCTAssertEqual(full?.messages.map(\.id), original.messages.map(\.id) + [extra.id])
        workspace.delete(original.id)
        _ = await workspace.flush()
        XCTAssertNil(workspace.conversationWindows[original.id])
        XCTAssertNil(workspace.selectedConversation)
        XCTAssertTrue(workspace.errorMessage?.contains("清理失败") == true)
    }

    func testSidebarAndFindUseColdMatchesWithoutOverwritingLiveEdits() async throws {
        let dir = try makeTempDir("find")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = DesktopKMPConversationStorage(directory: dir)
        var original = thread()
        original.messages[3].text = "lighthouse old"
        original.messages[119].text = "lighthouse newest"
        _ = try await storage.save(original)
        let workspace = try await open(storage)
        let owner = original.id
        workspace.searchText = "lighthouse old"
        await workspace.waitUntilSearchComplete()
        XCTAssertEqual(workspace.sidebarResults.compactMap(\.messageID), [original.messages[3].id])
        workspace.conversations[0].messages[79].text = "new unsaved wording"
        workspace.searchText = "lighthouse"
        await workspace.waitUntilSearchComplete()
        XCTAssertEqual(workspace.sidebarResults.compactMap(\.messageID), [original.messages[3].id])

        var find = DesktopConversationFind()
        let older = try await workspace.earlierFindMatches("lighthouse", in: owner)
        let tail = try XCTUnwrap(workspace.selectedConversation).messages
        XCTAssertEqual(tail.count, 80)
        find.update("lighthouse", messages: tail, earlierMatches: older)
        XCTAssertEqual(find.matches, [original.messages[3].id])
        let target = try XCTUnwrap(find.currentMessageID)
        let loaded = await workspace.ensureMessageLoaded(target, in: owner)
        XCTAssertTrue(loaded)
        XCTAssertEqual(workspace.selectedConversation?.messages.first?.id, target)
        XCTAssertEqual(workspace.selectedConversation?.messages.last?.text, "new unsaved wording")
        workspace.searchText = "lighthouse newest"
        await workspace.waitUntilSearchComplete()
        XCTAssertTrue(workspace.sidebarResults.isEmpty)
        workspace.searchText = "new unsaved wording"
        await workspace.waitUntilSearchComplete()
        XCTAssertEqual(workspace.sidebarResults.compactMap(\.messageID), [tail[79].id])
    }

    func testReadableExportsKeepColdPrefixAndUnsavedTailOrReportReadFailure() async throws {
        let dir = try makeTempDir("readable")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        var original = thread()
        original.messages[3].text = "coldmarker"
        original.messages[119].text = "obsoletevalue"
        _ = try await storage.disk.save(original)
        let workspace = try await open(storage)
        storage.failSave = true
        workspace.conversations[0].messages[79].text = "editedmarker"
        workspace.conversations[0].messages.append(.init(role: .user, text: "unsavedmarker"))
        workspace.persist(workspace.conversations[0])
        let flushed = await workspace.flushConversationWrites()
        XCTAssertFalse(flushed)
        for format in DesktopReadableExportFormat.allCases {
            let url = dir.appendingPathComponent("result." + format.fileExtension)
            await workspace.exportReadableConversation(to: url, format: format)?.value
            let text: String
            switch format {
            case .markdown: text = try String(contentsOf: url, encoding: .utf8)
            case .pdf: text = try XCTUnwrap(PDFDocument(url: url)?.string)
            }
            XCTAssertTrue(text.contains("coldmarker"))
            XCTAssertTrue(text.contains("editedmarker"))
            XCTAssertTrue(text.contains("unsavedmarker"))
            XCTAssertFalse(text.contains("obsoletevalue"))
        }
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 81)
        storage.failPrefixRead = true
        let incomplete = dir.appendingPathComponent("incomplete.md")
        await workspace.exportReadableConversation(to: incomplete, format: .markdown)?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: incomplete.path))
        XCTAssertTrue(workspace.errorMessage?.contains("无法读取完整会话") == true)
    }

    func testPageThenReplacementThenJumpKeepBoundaryAndRowsTogether() async throws {
        let dir = try makeTempDir("interleaving")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        let original = thread()
        let id = original.id
        _ = try await storage.disk.save(original)
        let workspace = try await open(storage)
        storage.pausePage = true
        let page = Task { await workspace.loadOlderMessages(for: id, limit: 10) }
        while storage.pageGate == nil { await Task.yield() }
        let removed = original.messages[100].id
        var replacementGate: CheckedContinuation<Void, Never>?
        let mutation = try XCTUnwrap(workspace.mutateBranch(messageID: removed) { value, start, _ in
            XCTAssertEqual(value.messages.first?.id, original.messages[30].id)
            await withCheckedContinuation { replacementGate = $0 }
            return try await storage.disk.deleteMessageInWindow(value, windowStartSeq: start, messageID: removed)
        })
        await Task.yield()
        XCTAssertNil(replacementGate)
        storage.pausePage = false
        storage.pageGate?.resume()
        _ = await page.value
        while replacementGate == nil { await Task.yield() }
        let jump = Task { await workspace.ensureMessageLoaded(original.messages[3].id, in: id) }
        let more = Task { await workspace.loadOlderMessages(for: id, limit: 5) }
        await Task.yield()
        XCTAssertFalse(workspace.isLoadingOlderMessages(for: id))
        replacementGate?.resume()
        await mutation.value
        let located = await jump.value
        _ = await more.value
        XCTAssertTrue(located)
        let extra = DesktopMessage(role: .user, text: "after edit")
        workspace.conversations[0].messages.append(extra)
        workspace.persist(workspace.conversations[0])
        _ = await workspace.flush()
        let reopened = try await DesktopKMPConversationStorage(directory: dir).load(id)
        XCTAssertEqual(reopened?.messages.map(\.id), original.messages.map(\.id).filter { $0 != removed } + [extra.id])
    }

    func testReadOnlyFallbackSuppressesRecoveryAndWritesButAllowsExportAndQuit() async throws {
        let dir = try makeTempDir("readonly")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        var original = thread()
        original.messages[119].state = .streaming
        _ = try await storage.disk.save(original)
        storage.readOnly = true
        let workspace = try await open(storage)
        let before = try XCTUnwrap(workspace.selectedConversation)
        XCTAssertEqual(before.messages.last?.state, .cancelled)
        XCTAssertEqual(workspace.errorMessage, DesktopWorkspace.readOnlyMessage)
        workspace.draft = "keep draft"
        workspace.send()
        workspace.rename(original.id, title: "blocked")
        workspace.togglePin(original.id)
        workspace.delete(original.id)
        workspace.createConversation()
        workspace.persist(before)
        XCTAssertNil(workspace.deleteMessage(original.messages[100].id))
        XCTAssertFalse(workspace.isGenerating)
        XCTAssertEqual(workspace.selectedConversation, before)
        XCTAssertEqual(workspace.draft, "keep draft")
        let output = dir.appendingPathComponent("read-only-export.json")
        await workspace.exportConversation(to: output)?.value
        XCTAssertTrue(try String(contentsOf: output, encoding: .utf8).contains("row-3"))
        let flushed = await workspace.flush()
        XCTAssertTrue(flushed)
        XCTAssertEqual(storage.writes, 0)
    }

    func testPrefixFailureRejectsCompleteJSONAndBackupButAllowsExplicitRescue() async throws {
        let dir = try makeTempDir("incomplete")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = ControlledStorage(dir)
        _ = try await storage.disk.save(thread())
        storage.failExport = true
        let workspace = try await open(storage)
        let url = dir.appendingPathComponent("archive.json")
        await workspace.exportConversation(to: url)?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(workspace.errorMessage?.contains("无法完整导出") == true)
        do {
            _ = try await workspace.makeBackupData(password: nil)
            XCTFail("An incomplete backup must not be encoded")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileReadNoPermission.rawValue) }
        await workspace.exportConversation(to: url, loadedOnly: true)?.value
        let rescued = try await storage.disk.normalizeImport(String(contentsOf: url, encoding: .utf8))
        XCTAssertEqual(rescued.messages.count, 80)
        XCTAssertEqual(rescued.messages.last?.text, "row-119")
    }


    func testWindowAndBackupPreserveColdInteractionsAndRemapOnlyLocalReferences() async throws {
        let dir = try makeTempDir("interactions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = DesktopKMPConversationStorage(directory: dir)
        var original = thread()
        let owner = original.id
        let ref = original.messages[0].resolvedOrigin(in: owner)
        let remote = DesktopMessageOriginRef(conversationId: ref.conversationId, originLedgerId: "cloud:source", eventId: "remote")
        original.messages[0].originRef = ref
        original.messages[1].originRef = remote
        original.messages[1].replyTo = DesktopReplyTo(conversationId: ref.conversationId, originLedgerId: ref.originLedgerId,
            eventId: ref.eventId, role: "user", preview: "row-0")
        original.messages[1].reactions = [
            "user": .init(emoji: "👍", seq: 1, sourceLedgerId: ref.originLedgerId),
            "agent": .init(emoji: "❤️", seq: 2, sourceLedgerId: remote.originLedgerId)
        ]
        original.messages[1].botRelay = .init(hop: 1, fromID: "bot", fromName: "Bot")
        original.messages[119].reactions = ["user": .init(emoji: "OK")]
        original.messages[119].replyTo = original.messages[1].replyTo
        _ = try await storage.save(original)
        let workspace = try await open(DesktopKMPConversationStorage(directory: dir))
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 80)
        workspace.conversations[0].messages[79].reactions = [:]
        workspace.conversations[0].messages[79].replyTo = nil
        workspace.conversations[0].messages.append(.init(role: .user, text: "next"))
        workspace.persist(workspace.conversations[0])
        _ = await workspace.flush()
        let data = try await workspace.makeBackupData(password: nil)
        let payload = try DesktopBackup.decode(data, password: nil)
        let entry = try XCTUnwrap(payload.conversations.first)
        XCTAssertEqual(entry.interactions?.count, 2)
        let restored = try await workspace.backupCoordinator.restore(payload)
        let copy = try XCTUnwrap(restored.conversations.first)
        XCTAssertNotEqual(copy.id, owner)
        let reopened = DesktopKMPConversationStorage(directory: dir)
        let source = try await reopened.load(owner)
        XCTAssertEqual(source?.messages[1].reactions, original.messages[1].reactions)
        XCTAssertEqual(source?.messages[1].replyTo, original.messages[1].replyTo)
        XCTAssertEqual(source?.messages[1].botRelay, original.messages[1].botRelay)
        XCTAssertNil(source?.messages[119].replyTo)
        XCTAssertTrue(source?.messages[119].reactions.isEmpty == true)
        let pageCount = await workspace.loadOlderMessages(for: owner)
        XCTAssertEqual(pageCount, 40)
        XCTAssertEqual(workspace.selectedConversation?.messages[1].replyTo, original.messages[1].replyTo)
        let savedCopy = try await reopened.load(copy.id)
        let copied = try XCTUnwrap(savedCopy)
        XCTAssertEqual(copied.messages.count, 121)
        let newID = copy.id.uuidString.lowercased()
        XCTAssertEqual(copied.messages[0].originRef?.conversationId, newID)
        XCTAssertEqual(copied.messages[1].originRef, remote)
        XCTAssertEqual(copied.messages[1].replyTo?.conversationId, newID)
        XCTAssertEqual(copied.messages[1].replyTo?.eventId, ref.eventId)
        XCTAssertEqual(copied.messages[1].replyTo?.originLedgerId, "local:\(newID)")
        XCTAssertEqual(copied.messages[1].reactions["user"]?.sourceLedgerId, "local:\(newID)")
        XCTAssertEqual(copied.messages[1].reactions["agent"], original.messages[1].reactions["agent"])
        XCTAssertEqual(copied.messages[1].botRelay, original.messages[1].botRelay)
    }

    func testUnreadableInteractionFileIsNeverReplacedByAnotherConversation() async throws {
        let dir = try makeTempDir("sidecar-error")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("message-interactions-v1.json")
        let original = Data("{corrupt".utf8)
        try original.write(to: url)
        let storage = DesktopKMPConversationStorage(directory: dir)
        var other = thread()
        other.messages[0].reactions = ["user": .init(emoji: "👍")]
        do {
            _ = try await storage.save(other)
            XCTFail("A decode failure is not an empty interaction database")
        } catch { XCTAssertTrue(error.localizedDescription.contains("互动")) }
        XCTAssertEqual(try Data(contentsOf: url), original)
        try Data("{}".utf8).write(to: url)
        _ = try await storage.save(other)
        let loaded = try await storage.load(other.id)
        XCTAssertEqual(loaded?.messages.first?.reactions, other.messages[0].reactions)
    }

    func testColdCheckpointValidatesSelectedPathAcrossPagingAndBranchChange() async throws {
        let dir = try makeTempDir("checkpoint")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = DesktopKMPConversationStorage(directory: dir)
        let original = thread()
        _ = try await storage.save(original)
        let id = original.id
        let checkpoint = DesktopCompactCheckpoint(coveredMessageIDs: original.messages.prefix(50).map(\.id), handoff: "keep handoff")
        let folder = dir.appendingPathComponent("insights")
        try await DesktopConversationInsights(directory: folder).restoreRecord(
            JSONEncoder().encode(["compacts": [checkpoint]]), for: id)
        let workspace = try await open(storage, insights: DesktopConversationInsights(directory: folder))
        let config = try XCTUnwrap(workspace.settings.selectedProvider)
        for _ in 0..<2 {
            let window = try XCTUnwrap(workspace.selectedConversation)
            let prepared = workspace.insights.prepare(messages: window.messages, conversationID: id)
            XCTAssertEqual(prepared.map(\.id), [checkpoint.id] + original.messages.dropFirst(50).map(\.id))
            for version in [DesktopPromptRendererVersion.v1, .v2] {
                let request = try workspace.requestMessages(window.messages, conversationID: id, configuration: config,
                    rendererVersion: version)
                XCTAssertEqual(request.first { $0.id == checkpoint.id }?.role, .user)
                XCTAssertTrue(request.contains { $0.id == original.messages[50].id })
            }
            _ = await workspace.loadOlderMessages(for: id, limit: 15)
        }
        var limited = config
        let model = try XCTUnwrap(limited.models.firstIndex { $0.id == limited.selectedModel?.id })
        limited.models[model].contextWindowTokens = 4_096
        var history = try XCTUnwrap(workspace.selectedConversation?.messages)
        let old = try XCTUnwrap(history.firstIndex { $0.id == original.messages[50].id })
        history[old].estimatedTokens = 10_000
        for version in [DesktopPromptRendererVersion.v1, .v2] {
            let request = try workspace.requestMessages(history, conversationID: id, configuration: limited,
                rendererVersion: version)
            XCTAssertTrue(request.contains { $0.id == checkpoint.id && $0.role == .user })
            XCTAssertFalse(request.contains { $0.id == original.messages[50].id })
            XCTAssertTrue(request.contains { $0.id == original.messages[118].id })
        }
        let removal = try XCTUnwrap(workspace.deleteMessage(original.messages[25].id))
        await removal.value
        let changed = try XCTUnwrap(workspace.selectedConversation)
        XCTAssertFalse(changed.messages.contains { $0.id == original.messages[25].id })
        XCTAssertNil(workspace.insights.checkpoint(for: changed))
        let reopened = try await open(storage, insights: DesktopConversationInsights(directory: folder))
        XCTAssertNil(reopened.insights.checkpoint(for: try XCTUnwrap(reopened.selectedConversation)))
    }


    func testBackupRestoresHiddenVariantAndConfirmedDeletePrunesOnlyThatNode() async throws {
        let dir = try makeTempDir("variant")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = DesktopKMPConversationStorage(directory: dir)
        var original = thread()
        original.messages[1].reactions = ["agent": .init(emoji: "❤️")]
        original.messages[119].reactions = ["user": .init(emoji: "👍")]
        _ = try await storage.save(original)
        let loaded = try await storage.loadHotWindow(original.id)
        let tail = try XCTUnwrap(loaded)
        let previous = original.messages[119].id
        let next = UUID()
        let branch = try await storage.regenerateInWindow(tail.conversation, windowStartSeq: tail.windowStartSeq,
            messageID: previous, responseID: next)
        let workspace = try await open(storage)
        let backup = try await workspace.makeBackupData(password: nil)
        let result = try await workspace.backupCoordinator.restore(DesktopBackup.decode(backup, password: nil))
        let copy = try XCTUnwrap(result.conversations.first)
        let selected = try await storage.selectVariant(copy, messageID: next, variantID: previous)
        XCTAssertEqual(selected.messages.last?.reactions["user"]?.emoji, "👍")
        _ = try await storage.deleteMessageInWindow(branch.conversation, windowStartSeq: branch.windowStartSeq,
            messageID: next)
        let metadata = try DesktopMessageInteractionSidecarStore(directory: dir).metadata(for: original.id)
        XCTAssertNil(metadata[previous.uuidString.lowercased()])
        XCTAssertEqual(metadata[original.messages[1].id.uuidString.lowercased()]?.reactions["agent"]?.emoji, "❤️")
    }

}

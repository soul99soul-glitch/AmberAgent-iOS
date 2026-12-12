import CryptoKit
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSConversationSqliteMigrationTests: IOSConversationStoreTestCase {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makePngDataURL(seed: UInt8) -> String {
        var bytes = [UInt8](repeating: 0, count: 24_000)
        for idx in bytes.indices {
            bytes[idx] = UInt8(truncatingIfNeeded: idx &* 23 &+ Int(seed))
        }
        return "data:image/png;base64," + Data(bytes).base64EncodedString()
    }

    func testReadOnlyMigrationDoesNotPublishPartialBackup() async throws {
        let dir = try makeTempDir("UnreadableLegacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let unreadable = dir.appendingPathComponent(UUID().uuidString.lowercased() + ".json")
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        XCTAssertTrue(store.storage.isReadOnlyLegacyFallback)
        do {
            _ = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: dir)
            XCTFail("只读回退时不能把缺失的对话打包为成功备份")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("只读"))
        }
    }

    func testBackupCarriesImportedAudioWithoutReadingOtherLocalPaths() async throws {
        let dir = try makeTempDir("PortableMedia")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("voice.mp3")
        let bytes = Data(repeating: 42, count: 20_000)
        try bytes.write(to: source)
        let imported = try await ChatMediaAttachmentImporter.importFromFileURL(source)
        defer { try? FileManager.default.removeItem(at: imported.fileURL) }
        let outside = dir.appendingPathComponent("other.mp3")
        let unrelated = Data("unrelated".utf8)
        try unrelated.write(to: outside)
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let original = makeMessage(role: .user, parts: [
            MessageKt.mediaAudioPart(url: imported.fileURL.absoluteString, fileName: "voice.mp3", mime: "audio/mpeg",
                                     fileSizeBytes: KotlinLong(value: Int64(bytes.count)), durationSeconds: nil),
            UIMessagePart.Audio(url: outside.absoluteString, fileName: "other.mp3", mime: "audio/mpeg", metadata: nil)
        ])
        await store.saveCurrent(messages: [original])
        let zip = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: dir)
        let document = try XCTUnwrap(IOSSyncBackup.conversationDocuments(zipData: XCTUnwrap(zip)).first)
        XCTAssertTrue(document.contains("data:audio/mpeg;base64," + bytes.base64EncodedString()))
        XCTAssertFalse(document.contains(unrelated.base64EncodedString()))
        XCTAssertTrue(document.contains("voice.mp3"))
        XCTAssertEqual((store.currentMessages.first?.parts.first as? UIMessagePart.Audio)?.url, imported.fileURL.absoluteString)

        try FileManager.default.removeItem(at: imported.fileURL)
        let nextBackup = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: dir)
        XCTAssertNotNil(nextBackup, "已移除的附件不应阻断其余历史备份")
        let restored = IOSConversationStore(baseDirectory: dir.appendingPathComponent("restored"), lazyBlobHydration: true)
        _ = try await restored.importConversationDocuments([document])
        let id = try XCTUnwrap(store.currentConversation?.id)
        await restored.selectConversation(id: id)
        let audio = try XCTUnwrap(restored.currentMessages.first?.parts.first as? UIMessagePart.Audio)
        XCTAssertEqual(audio.fileName, "voice.mp3")
        XCTAssertEqual(audio.mime, "audio/mpeg")
        let playable = try XCTUnwrap(ChatAudioDescriptor(part: audio, id: "restored").playbackURL)
        XCTAssertEqual(try Data(contentsOf: playable), bytes)
    }

    /// Wave A acceptance #1, #2, #8:
    /// Migrates 3 legacy JSON files (branches, externalized blob, 1 corrupt file) into SQLite,
    /// preserves original JSON bytes untouched, and verifies backup zip includes post-migration writes.
    func testLegacyJsonMigrationPreservesOriginalsAndBackupIncludesPostMigrationWrites() async throws {
        let dir = try makeTempDir("IOSConversationSqliteMigration")
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyStorage = JsonConversationStorage(baseDir: ConversationFile(path: dir.path))

        // 1) Legacy conversation with branch variants
        let branchConvID = KotlinUuid.companion.random()
        let userMsg = UIMessage.companion.user(prompt: "分支问题")
        let ansA = UIMessage.companion.assistant(prompt: "回答甲")
        let ansB = UIMessage.companion.assistant(prompt: "回答乙")
        let branchConv = Conversation(
            id: branchConvID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            title: "历史分支会话",
            messageNodes: [
                MessageNode.companion.of(message: userMsg),
                MessageNode(id: KotlinUuid.companion.random(), messages: [ansA, ansB], selectIndex: 1, isFavorite: false),
            ],
            chatSuggestions: [],
            isPinned: true,
            autoApproveToolCalls: false,
            memoryMode: .enabled,
            createAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_001_000),
            updateAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_002_000),
            newConversation: false
        )
        _ = try await legacyStorage.saveConversation(conversation: branchConv)

        // 2) Legacy conversation with externalized screenshot blob
        let blobConvID = KotlinUuid.companion.random()
        let dataURL = makePngDataURL(seed: 7)
        let imgMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: [UIMessagePart.Image(url: dataURL, metadata: nil)],
            annotations: [],
            createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 12, day: 8, hour: 1, minute: 0, second: 0, nanosecond: 0
            ),
            finishedAt: nil, modelId: nil, usage: nil, translation: nil
        )
        let blobConv = Conversation(
            id: blobConvID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            title: "截图会话",
            messageNodes: [MessageNode.companion.of(message: imgMsg)],
            chatSuggestions: [],
            isPinned: false,
            autoApproveToolCalls: false,
            memoryMode: .enabled,
            createAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_003_000),
            updateAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 1_700_000_004_000),
            newConversation: false
        )
        _ = try await legacyStorage.saveConversation(conversation: blobConv)

        // 3) Corrupt legacy JSON file with valid UUID name
        let corruptID = KotlinUuid.companion.random()
        let corruptURL = dir.appendingPathComponent("\(corruptID.toHexDashString()).json")
        try Data("{broken json".utf8).write(to: corruptURL)

        let branchFileURL = dir.appendingPathComponent("\(branchConvID.toHexDashString()).json")
        let blobFileURL = dir.appendingPathComponent("\(blobConvID.toHexDashString()).json")
        let beforeHashes = [
            branchFileURL.lastPathComponent: try sha256Hex(of: branchFileURL),
            blobFileURL.lastPathComponent: try sha256Hex(of: blobFileURL),
            corruptURL.lastPathComponent: try sha256Hex(of: corruptURL),
        ]

        // Boot IOSConversationStore (SQLite) on the legacy directory
        let store = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: false)
        await store.bootstrap()

        XCTAssertTrue(store.isBootstrapped)
        XCTAssertNil(store.migrationStatusText)
        XCTAssertEqual(store.summaries.count, 2)
        XCTAssertEqual(store.summaries.first?.id, branchConvID)
        XCTAssertEqual(store.currentConversation?.id, branchConvID)
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["分支问题", "回答乙"])

        // Verify blob conversation resolves exact original data URL
        await store.selectConversation(id: blobConvID)
        let loadedImageURL = (store.currentMessages.first?.parts.first as? UIMessagePart.Image)?.url
        XCTAssertEqual(loadedImageURL, dataURL)

        // Verify original JSON files were NOT deleted, moved, or modified
        for (fileName, expectedHash) in beforeHashes {
            let fileURL = dir.appendingPathComponent(fileName)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            XCTAssertEqual(try sha256Hex(of: fileURL), expectedHash)
        }

        // Write a brand-new post-migration message into SQLite (frozen JSON on disk stays old)
        await store.selectConversation(id: branchConvID)
        let postMigrationReply = UIMessage.companion.user(prompt: "迁移后新写入的消息_2026")
        await store.saveCurrent(messages: store.currentMessages + [postMigrationReply])

        // Legacy JSON still unchanged on disk
        XCTAssertEqual(try sha256Hex(of: branchFileURL), beforeHashes[branchFileURL.lastPathComponent])

        // Backup zip exports from SQLite and MUST contain the post-migration message & inlined blob!
        let exportedZip = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: dir)
        let zip = try XCTUnwrap(exportedZip)
        let docs = try IOSSyncBackup.conversationDocuments(zipData: zip)
        XCTAssertEqual(docs.count, 2)
        XCTAssertTrue(docs.contains { $0.contains("迁移后新写入的消息_2026") })
        XCTAssertTrue(docs.contains { $0.contains(dataURL) && !$0.contains("amber-blob://") })
    }

    func testSnapshotCapturedBeforePagingPreservesPrependedHistory() async throws {
        let dir = try makeTempDir("IOSWindowBeforePaging")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let id = try XCTUnwrap(store.currentConversation?.id)
        let original = (0..<200).map { UIMessage.companion.user(prompt: "window-\($0)") }
        await store.saveCurrent(messages: original)
        await store.selectConversation(id: id)
        let baseline = store.writeBaseline(for: id)
        let tail = store.currentMessages
        let prepended = await store.loadOlderPage(for: id)
        XCTAssertEqual(prepended, 60)
        let next = UIMessage.companion.assistant(prompt: "after-page")
        let saved = await store.save(messages: tail + [next], to: id, ifUnchangedSince: baseline)
        XCTAssertTrue(saved)
        let exported = try await store.messagesForExport(for: id)
        XCTAssertEqual(exported?.map(\.id), (original + [next]).map(\.id))
    }

    /// Wave A acceptance #4, #6, #7 & §2.7:
    /// Verifies hot window loading, `loadOlderPage` without bumping `conversationSwitchedRevision`,
    /// full-conversation `branchIdentifier`, global FTS search, and execution line cascade deletion.
    func testHotWindowPagingBranchIdentifierFtsSearchAndExecutionLineCascadeDelete() async throws {
        let dir = try makeTempDir("IOSConversationSqliteWindow")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        let convID = try XCTUnwrap(store.currentConversation?.id)

        // Seed 130 nodes with a branched node at index 5 (outside the 80-node hot window)
        var nodes: [MessageNode] = []
        let earlyVariantA = UIMessage.companion.assistant(prompt: "早期分支A_羊毛")
        let earlyVariantB = UIMessage.companion.assistant(prompt: "早期分支B_SQLiteSearchTarget")
        let earlyBranchedNode = MessageNode(
            id: KotlinUuid.companion.random(),
            messages: [earlyVariantA, earlyVariantB],
            selectIndex: 1,
            isFavorite: false
        )
        for i in 0..<130 {
            if i == 5 {
                nodes.append(earlyBranchedNode)
            } else {
                nodes.append(MessageNode.companion.of(message: UIMessage.companion.user(prompt: "第\(i)条历史消息")))
            }
        }
        let fullConversation = Conversation(
            id: convID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            title: "长会话窗口测试",
            messageNodes: nodes,
            chatSuggestions: [],
            isPinned: false,
            autoApproveToolCalls: false,
            memoryMode: .enabled,
            createAt: store.nowInstant(),
            updateAt: store.nowInstant(),
            newConversation: false
        )
        let expectedFullBranchID = ConversationRecap.branchIdentifier(for: fullConversation)
        _ = try await store.storage.saveConversation(conversation: fullConversation)

        // Reopen in fresh store -> loads hot window (80 nodes), hasOlder = true
        let reopened = IOSConversationStore(baseDirectory: dir)
        await reopened.bootstrap()
        XCTAssertEqual(reopened.currentConversation?.id, convID)
        XCTAssertEqual(reopened.currentMessages.count, 80)
        XCTAssertTrue(reopened.hasOlder(for: convID))
        XCTAssertEqual(reopened.summaries.first(where: { $0.id == convID })?.messageCount, 130)

        // Full-conversation branchIdentifier matches ConversationRecap even when branched node is outside hot window!
        let dbBranchID = await reopened.branchIdentifier(for: convID)
        XCTAssertEqual(dbBranchID, expectedFullBranchID)
        XCTAssertEqual(reopened.currentRecapBranchID, expectedFullBranchID)

        // Saving inside hot window preserves all 50 pre-window nodes and updates summary count to 131
        let appended = UIMessage.companion.assistant(prompt: "热窗口末尾新回复")
        await reopened.saveCurrent(messages: reopened.currentMessages + [appended])
        XCTAssertEqual(reopened.currentMessages.count, 81)
        XCTAssertEqual(reopened.summaries.first(where: { $0.id == convID })?.messageCount, 131)
        let reloadedFull = try await reopened.storage.loadConversation(id: convID)
        XCTAssertEqual(reloadedFull?.messageNodes.count, 131)

        // loadOlderPage prepends older 50 nodes without bumping conversationSwitchedRevision
        let switchRevBefore = reopened.conversationSwitchedRevision
        let prepended = await reopened.loadOlderPage(for: convID)
        XCTAssertEqual(prepended, 50)
        XCTAssertEqual(reopened.currentMessages.count, 131)
        XCTAssertFalse(reopened.hasOlder(for: convID))
        XCTAssertEqual(reopened.conversationSwitchedRevision, switchRevBefore)

        // Global FTS search hits both 2-char Chinese ("羊毛") and 3+ char English ("sqlitesearchtarget")
        let twoCharResults = await reopened.searchConversations(query: "羊毛", limit: 20)
        XCTAssertTrue(twoCharResults.contains { $0.conversationId == convID && $0.kind == .message })
        let englishResults = await reopened.searchConversations(query: "sqlitesearchtarget", limit: 20)
        XCTAssertTrue(englishResults.contains { $0.conversationId == convID && $0.kind == .message })

        // Reserved Phase 3 API: createExecutionLine hidden from summaries & cascade deleted with parent
        let createdExecLineID = await reopened.createExecutionLine(parent: convID, title: "每日巡检线")
        let execLineID = try XCTUnwrap(createdExecLineID)
        await reopened.refreshSummaries()
        XCTAssertFalse(reopened.summaries.contains { $0.id == execLineID })
        let linesBeforeDelete = try await reopened.storage.executionLineIds(parentId: convID)
        XCTAssertEqual(linesBeforeDelete, [execLineID])

        let deleted = await reopened.deleteConversation(id: convID)
        XCTAssertTrue(deleted)
        let execAfterDelete = try await reopened.storage.loadConversation(id: execLineID)
        XCTAssertNil(execAfterDelete)
    }

    func testConversationExistsWithoutFullLoadTitleProjectionAndBlobWriteback() async throws {
        let dir = try makeTempDir("IOSConversationExistsAndWriteback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await store.bootstrap()
        let convID = try XCTUnwrap(store.currentConversation?.id)

        // 1) Inline PNG saved through ChatConversationPersistence.commit writes back the lazy
        //    `amber-blob://` UIMessage reference into live `state.messages` (ending cache-miss ping-pong).
        let dataURL = makePngDataURL(seed: 19)
        let inlineImageMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .user,
            parts: [UIMessagePart.Image(url: dataURL, metadata: nil)],
            annotations: [],
            createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 12, day: 8, hour: 2, minute: 0, second: 0, nanosecond: 0
            ),
            finishedAt: nil, modelId: nil, usage: nil, translation: nil
        )
        let runState = ChatConversationRunState(conversationId: convID)
        runState.messages = [inlineImageMsg]
        let saved = await ChatConversationPersistence.commit(
            runState.messages,
            targetConversationId: convID,
            pendingRegeneration: nil,
            store: store,
            writeBaseline: store.writeBaseline(for: convID),
            state: runState,
            isCurrentConversation: { $0 == convID },
            onBranchApplied: {}
        )
        XCTAssertTrue(saved)
        let syncedMsg = try XCTUnwrap(runState.messages.first)
        XCTAssertTrue(syncedMsg !== inlineImageMsg, "Externalized image message reference must be synced back to state.messages")
        let syncedURL = (syncedMsg.parts.first as? UIMessagePart.Image)?.url ?? ""
        XCTAssertTrue(syncedURL.hasPrefix("amber-blob://"), "Expected lazy amber-blob:// ref, got \(syncedURL)")

        // Follow-up save with an appended text message keeps the synced image UIMessage identity intact.
        let reply = UIMessage.companion.assistant(prompt: "收到图片")
        runState.messages.append(reply)
        let savedSecond = await ChatConversationPersistence.commit(
            runState.messages,
            targetConversationId: convID,
            pendingRegeneration: nil,
            store: store,
            writeBaseline: store.writeBaseline(for: convID),
            state: runState,
            isCurrentConversation: { $0 == convID },
            onBranchApplied: {}
        )
        XCTAssertTrue(savedSecond)
        XCTAssertTrue(runState.messages.first === syncedMsg, "Already-externalized image UIMessage must preserve reference identity across saves")

        // 2) currentTitle updates only when title actually changes.
        await store.renameConversation(id: convID, title: "固定标题")
        XCTAssertEqual(store.currentTitle, "固定标题")
        XCTAssertEqual(store.currentConversationID, convID)

        // 3) conversationExists(id:) hits memory summaries first, falls back to zero-decode SQLite SELECT 1,
        //    and never invokes full/hot-window message loads.
        var messageLoads = 0
        store.beforeMessageLoadForTesting = { _ in messageLoads += 1 }
        let existsInCache = await store.conversationExists(id: convID)
        XCTAssertTrue(existsInCache)

        let createdChildID = await store.createExecutionLine(parent: convID, title: "子执行线")
        let childID = try XCTUnwrap(createdChildID)
        XCTAssertFalse(store.summaries.contains { $0.id == childID })
        let existsInSqlite = await store.conversationExists(id: childID)
        XCTAssertTrue(existsInSqlite, "Non-summary SQLite conversation must be found via storage.conversationExists")

        let missingExists = await store.conversationExists(id: KotlinUuid.companion.random())
        XCTAssertFalse(missingExists)
        XCTAssertEqual(messageLoads, 0)

        let deleted = await store.deleteConversation(id: convID)
        XCTAssertTrue(deleted)
        let existsAfterDelete = await store.conversationExists(id: convID)
        XCTAssertFalse(existsAfterDelete)
    }
}

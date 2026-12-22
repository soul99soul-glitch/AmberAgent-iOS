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

    func testColdStartHistoryBenchmark228Sessions() async throws {
        let dir = try makeTempDir("IOSColdStartBench228")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seedStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)

        // Build 228 conversations: 227 background sessions + 1 long active session (400 rich nodes).
        let baseEpochMs: Int64 = 1_790_000_000_000
        var activeID: KotlinUuid!
        var listPreviews: [String: String] = [:]
        var listIcons: [String: String] = [:]

        let richMarkdown = """
        ### 阶段分析与执行总结

        本轮已完成多端协议对齐与本地性能排查，关键发现如下：

        1. **冷启动首屏阻塞**：在首屏消息上屏前串行等待全量会话索引、元数据文件与大窗口反序列化。
        2. **跨边界桥接开销**：一次性把数百条历史 `UIMessage` 跨 Kotlin/Native → ObjC → Swift 桥接，并在主线程遍历全部 `parts`。
        3. **解决方案**：首屏快车道直出最新窗口，剩余历史无缝后台补齐与按需分页。

        ```swift
        struct FastLaneSnapshot: Codable {
            let version: Int
            let conversationId: String
            let messageCount: Int
        }
        ```
        """
        let toolOutputPayload = String(repeating: "{\"title\":\"Amber Perf Result\",\"url\":\"https://example.com/perf\",\"snippet\":\"Detailed benchmark measurement payload for cold start latency analysis.\"}\n", count: 80)

        for idx in 0..<228 {
            let convID = KotlinUuid.companion.random()
            let isLatest = (idx == 227)
            if isLatest { activeID = convID }
            let nodeCount = isLatest ? 400 : 12
            var nodes: [MessageNode] = []
            nodes.reserveCapacity(nodeCount)
            for m in 0..<nodeCount {
                let isUser = (m % 2 == 0)
                if isUser {
                    let msg = makeMessage(
                        role: .user,
                        parts: [UIMessagePart.Text(text: "第 \(m) 轮提问：请帮我分析会话 #\(idx) 的历史记录并整理要点。", metadata: nil)]
                    )
                    nodes.append(MessageNode.companion.of(message: msg))
                } else {
                    var parts: [UIMessagePart] = []
                    if isLatest && m % 4 == 1 {
                        parts.append(UIMessagePart.Reasoning(
                            reasoning: "思考第 \(m) 轮问题上下文，核对历史工具输出与当前需求约束，整理结构化结论。" + String(repeating: "步骤细节分析。", count: 30),
                            createdAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseEpochMs + Int64(m * 1000)),
                            finishedAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseEpochMs + Int64(m * 1000 + 500)),
                            metadata: nil
                        ))
                        parts.append(UIMessagePart.Tool(
                            toolCallId: "call-\(idx)-\(m)",
                            toolName: "web_search",
                            input: "{\"query\":\"ios cold start optimization round \(m)\"}",
                            output: [UIMessagePart.Text(text: toolOutputPayload, metadata: nil)],
                            approvalState: ToolApprovalState.Auto.shared,
                            streamIndex: nil,
                            metadata: nil
                        ))
                    }
                    parts.append(UIMessagePart.Text(text: "第 \(m) 轮回复：\n" + richMarkdown, metadata: nil))
                    let msg = makeMessage(role: .assistant, parts: parts)
                    if isLatest && m == 5 {
                        let alt = makeMessage(role: .assistant, parts: [UIMessagePart.Text(text: "备选分支回答 \(m)", metadata: nil)])
                        nodes.append(MessageNode(id: KotlinUuid.companion.random(), messages: [msg, alt], selectIndex: 0, isFavorite: false))
                    } else {
                        nodes.append(MessageNode.companion.of(message: msg))
                    }
                }
            }
            let updatedAt = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseEpochMs + Int64(idx) * 60_000)
            let conv = Conversation(
                id: convID,
                assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
                title: isLatest ? "主活跃长对话（400条）" : "历史对话 #\(idx)",
                messageNodes: nodes,
                chatSuggestions: [],
                isPinned: false,
                autoApproveToolCalls: false,
                memoryMode: .enabled,
                createAt: updatedAt,
                updateAt: updatedAt,
                newConversation: false
            )
            _ = try await seedStore.storage.saveConversation(conversation: conv)
            let key = String(describing: convID)
            listPreviews[key] = "这是第 \(idx) 条会话的浓缩摘要预览文案，用于首页展示。"
            listIcons[key] = "sparkles"
        }

        // Seed an episode ending at node 0 so the active unsealed episode spans 399 nodes (realistic long unsealed session!).
        let activeLoadedOpt = try await seedStore.storage.loadConversation(id: activeID)
        let activeLoaded = try XCTUnwrap(activeLoadedOpt)
        let firstNode = try XCTUnwrap(activeLoaded.messageNodes.first)
        try await seedStore.storage.insertEpisode(row: ConversationEpisodeRow(
            conversationId: activeID,
            episodeId: "ep-0",
            ordinal: 1,
            startNodeId: firstNode.id,
            endNodeId: firstNode.id,
            startSeq: 0,
            endSeq: 0,
            startMessageId: firstNode.currentMessage.id.toHexDashString(),
            endMessageId: firstNode.currentMessage.id.toHexDashString(),
            turnCount: 1,
            startedAt: baseEpochMs,
            sealedAt: baseEpochMs + 1000,
            sealReason: "manual_new_topic",
            title: "早期话题",
            summary: "早期话题摘要",
            distillationStatus: "skipped"
        ))

        // Write auxiliary metadata JSONs (matching real app directory)
        try JSONEncoder().encode(listPreviews).write(to: dir.appendingPathComponent("list-previews.json"))
        try JSONEncoder().encode(listIcons).write(to: dir.appendingPathComponent("list-icons.json"))

        // Close pool completely to simulate killed-app cold start!
        try await seedStore.storage.close()

        let dbURL = dir.appendingPathComponent("amber-conversations.db")
        let dbSizeBytes = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.size] as? Int64) ?? 0

        // --- Measure Cold Start Breakdown ---
        let clock = ContinuousClock()
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000.0 + Double(duration.components.attoseconds) / 1e15
        }

        // 1) Breakdown of individual storage operations (from cold pool)
        let probeStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let tSummariesStart = clock.now
        let summaries = try await probeStore.storage.listSummaries()
        let tSummaries = ms(clock.now - tSummariesStart)

        let tHotDefaultStart = clock.now
        let winDefault = try await probeStore.storage.loadHotWindow(id: activeID, minTail: 80, hardCap: 400)
        let tHotDefault = ms(clock.now - tHotDefaultStart)

        try await probeStore.storage.close()
        let tHot20Start = clock.now
        let win20 = try await probeStore.storage.loadHotWindow(id: activeID, minTail: 20, hardCap: 20)
        let tHot20 = ms(clock.now - tHot20Start)

        let tBranchStart = clock.now
        _ = try await probeStore.storage.branchIdentifier(id: activeID)
        let tBranch = ms(clock.now - tBranchStart)

        // Helper to measure first-screen projection work after store bootstrap commits.
        func measureFirstScreenReady(
            store: IOSConversationStore,
            conversationID: KotlinUuid
        ) -> (bridgeMs: Double, taskCountMs: Double, summaryHistMs: Double, projMs: Double, loadedCount: Int) {
            let tBridgeStart = clock.now
            let bridgedMessages = store.currentMessages
            let tBridge = ms(clock.now - tBridgeStart)

            let tTaskCountStart = clock.now
            let taskCountCache = ChatTaskCountCache()
            _ = taskCountCache.counts(messages: bridgedMessages, isGenerationActive: false)
            let tTaskCount = ms(clock.now - tTaskCountStart)

            let tSummaryHistoryStart = clock.now
            let summaryHistoryCache = ChatListSummaryHistoryCache()
            _ = summaryHistoryCache.resolve(messages: bridgedMessages, conversationId: conversationID.toHexDashString())
            let tSummaryHistory = ms(clock.now - tSummaryHistoryStart)

            let tProjStart = clock.now
            let projCache = NativeTimelineProjectionCache()
            projCache.prepareDisplayTextsForWindowReset(
                messages: bridgedMessages,
                windowSize: NativeChatTimelineView.initialViewportPageSize
            )
            let contentHashCache = ChatRowContentHashCache()
            let startIdx = max(0, bridgedMessages.count - NativeChatTimelineView.initialViewportPageSize)
            let proj = projCache.projection(
                messages: bridgedMessages,
                event: .conversationSwitched,
                sourceRevision: 1,
                startIndex: startIdx,
                configurationIssue: nil,
                isGenerationActive: false,
                isLoading: false,
                isRecognizingImages: false,
                contextCompactState: .idle,
                contextCompactBoundaries: [],
                viewportState: ChatViewportState(),
                displaySettingSignature: 0,
                generativeUiSettingSignature: 0,
                renderStateRevision: 0,
                reasoningLevelLabel: nil,
                streamedMessageIDs: [],
                renderStateStore: ChatRenderStateStore(),
                variantInfoProvider: { _ in nil }
            ) { row, isStreaming in
                isStreaming ? contentHashCache.streamingTailLayoutToken(for: row) : contentHashCache.contentHash(for: row)
            }
            _ = projCache.chunks(for: proj)
            let tProj = ms(clock.now - tProjStart)
            return (tBridge, tTaskCount, tSummaryHistory, tProj, bridgedMessages.count)
        }

        // 2) BEFORE: Legacy full hot-window bootstrap() from cold pool
        try await probeStore.storage.close()
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("cold-start-tail-v1.bin"))
        let tBeforeTotalStart = clock.now
        let legacyStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let tBeforeInit = ms(clock.now - tBeforeTotalStart)
        let tBeforeBootStart = clock.now
        await legacyStore.bootstrap()
        let tBeforeBoot = ms(clock.now - tBeforeBootStart)
        let beforeScreen = measureFirstScreenReady(store: legacyStore, conversationID: activeID)
        let tBeforeTotal = ms(clock.now - tBeforeTotalStart)
        await legacyStore.awaitColdStartReconciliationForTesting()
        try await legacyStore.storage.close()

        // 3) AFTER Tier 1 (cache miss): bootstrapForColdStart() without binary cache
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("cold-start-tail-v1.bin"))
        let tMissTotalStart = clock.now
        let missStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let tMissInit = ms(clock.now - tMissTotalStart)
        let tMissBootStart = clock.now
        await missStore.bootstrapForColdStart()
        let tMissBoot = ms(clock.now - tMissBootStart)
        let missScreen = measureFirstScreenReady(store: missStore, conversationID: activeID)
        let tMissTotal = ms(clock.now - tMissTotalStart)
        await missStore.awaitColdStartReconciliationForTesting()
        try await missStore.storage.close()

        // 4) AFTER Tier 0 (cache hit): bootstrapForColdStart() with binary tail cache from completely cold SQLite pool
        let cacheFileURL = dir.appendingPathComponent("cold-start-tail-v1.bin")
        let cacheSizeBytes = (try? FileManager.default.attributesOfItem(atPath: cacheFileURL.path)[.size] as? Int64) ?? 0
        XCTAssertGreaterThan(cacheSizeBytes, 0, "Tier 1 follow-up must have warmed cold-start-tail-v1.bin")

        let tHitTotalStart = clock.now
        let hitStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let tHitInit = ms(clock.now - tHitTotalStart)
        let tHitBootStart = clock.now
        await hitStore.bootstrapForColdStart()
        let tHitBoot = ms(clock.now - tHitBootStart)
        let hitScreen = measureFirstScreenReady(store: hitStore, conversationID: activeID)
        let tHitTotal = ms(clock.now - tHitTotalStart)

        let revisionAfterFrame1 = hitStore.currentRevision
        await hitStore.awaitColdStartReconciliationForTesting()

        let bootSpeedup = tBeforeBoot / max(tHitBoot, 0.01)
        let totalSpeedup = tBeforeTotal / max(tHitTotal, 0.01)
        let missSpeedup = tBeforeTotal / max(tMissTotal, 0.01)

        print("""
        [COLD-START-BENCH] === 228 sessions (active=400 rich nodes, ep0->399 unsealed, db=\(dbSizeBytes / 1024) KB, cache=\(cacheSizeBytes / 1024) KB) ===
        [COLD-START-BENCH] summaries=\(summaries.count) winDefault=\(winDefault?.conversation.messageNodes.count ?? 0) win20=\(win20?.conversation.messageNodes.count ?? 0)
        [COLD-START-BENCH] cold listSummaries(228):        \(String(format: "%.2f", tSummaries)) ms
        [COLD-START-BENCH] loadHotWindow(80..400 active):  \(String(format: "%.2f", tHotDefault)) ms
        [COLD-START-BENCH] cold loadHotWindow(20 nodes):   \(String(format: "%.2f", tHot20)) ms
        [COLD-START-BENCH] branchIdentifier:               \(String(format: "%.2f", tBranch)) ms
        [COLD-START-BENCH] --- BEFORE: Legacy bootstrap() (loaded=\(beforeScreen.loadedCount)) ---
        [COLD-START-BENCH]   store.init=\(String(format: "%.2f", tBeforeInit))ms | bootstrap=\(String(format: "%.2f", tBeforeBoot))ms | bridge=\(String(format: "%.2f", beforeScreen.bridgeMs))ms | taskCount=\(String(format: "%.2f", beforeScreen.taskCountMs))ms | summaryHist=\(String(format: "%.2f", beforeScreen.summaryHistMs))ms | proj(12)=\(String(format: "%.2f", beforeScreen.projMs))ms
        [COLD-START-BENCH]   TOTAL BEFORE:                 \(String(format: "%.2f", tBeforeTotal)) ms
        [COLD-START-BENCH] --- AFTER Tier 1 (Cache Miss, loaded=\(missScreen.loadedCount)) ---
        [COLD-START-BENCH]   store.init=\(String(format: "%.2f", tMissInit))ms | bootstrap=\(String(format: "%.2f", tMissBoot))ms | bridge=\(String(format: "%.2f", missScreen.bridgeMs))ms | taskCount=\(String(format: "%.2f", missScreen.taskCountMs))ms | summaryHist=\(String(format: "%.2f", missScreen.summaryHistMs))ms | proj(12)=\(String(format: "%.2f", missScreen.projMs))ms
        [COLD-START-BENCH]   TOTAL AFTER (Cache Miss):     \(String(format: "%.2f", tMissTotal)) ms (\(String(format: "%.1f", missSpeedup))x faster)
        [COLD-START-BENCH] --- AFTER Tier 0 (Binary Tail Cache Hit, loaded=\(hitScreen.loadedCount)) ---
        [COLD-START-BENCH]   store.init=\(String(format: "%.2f", tHitInit))ms | bootstrap=\(String(format: "%.2f", tHitBoot))ms | bridge=\(String(format: "%.2f", hitScreen.bridgeMs))ms | taskCount=\(String(format: "%.2f", hitScreen.taskCountMs))ms | summaryHist=\(String(format: "%.2f", hitScreen.summaryHistMs))ms | proj(12)=\(String(format: "%.2f", hitScreen.projMs))ms
        [COLD-START-BENCH]   TOTAL AFTER (Cache Hit):      \(String(format: "%.2f", tHitTotal)) ms
        [COLD-START-BENCH] === SPEEDUP: bootstrap=\(String(format: "%.1f", bootSpeedup))x | end-to-end=\(String(format: "%.1f", totalSpeedup))x ===
        """)

        XCTAssertEqual(summaries.count, 228)
        XCTAssertEqual(hitStore.currentConversation?.id, activeID)
        XCTAssertEqual(hitStore.currentMessages.count, 24)
        XCTAssertTrue(hitStore.hasOlder(for: activeID))
        XCTAssertEqual(hitStore.summaries.count, 228)
        XCTAssertEqual(hitStore.currentRevision, revisionAfterFrame1, "Fresh cache hit must not reload or flicker during background reconciliation")
        XCTAssertNil(hitStore.lastIOError)
        try await hitStore.storage.close()
    }

    func testColdStartCacheHitReconcilesSummariesPagesSeamlesslyAndKeepsFullSendContext() async throws {
        let dir = try makeTempDir("IOSColdStartPagingAndContext")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seedStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let baseMs: Int64 = 1_795_000_000_000
        let olderConvID = KotlinUuid.companion.random()
        let activeID = KotlinUuid.companion.random()

        _ = try await seedStore.storage.saveConversation(conversation: Conversation(
            id: olderConvID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            title: "旧对话",
            messageNodes: [MessageNode.companion.of(message: makeMessage(role: .user, parts: [UIMessagePart.Text(text: "old", metadata: nil)]))],
            chatSuggestions: [],
            isPinned: false,
            autoApproveToolCalls: false,
            memoryMode: .enabled,
            createAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseMs),
            updateAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseMs),
            newConversation: false
        ))

        let nodes = (0..<120).map { idx in
            MessageNode.companion.of(message: makeMessage(
                role: idx % 2 == 0 ? .user : .assistant,
                parts: [UIMessagePart.Text(text: "turn-\(idx)", metadata: nil)]
            ))
        }
        _ = try await seedStore.storage.saveConversation(conversation: Conversation(
            id: activeID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            title: "活跃长对话",
            messageNodes: nodes,
            chatSuggestions: [],
            isPinned: false,
            autoApproveToolCalls: false,
            memoryMode: .enabled,
            createAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseMs + 1000),
            updateAt: KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: baseMs + 5000),
            newConversation: false
        ))
        _ = try await seedStore.storage.refreshColdStartTailCache(id: activeID, limit: 24)
        try await seedStore.storage.close()

        // Cold launch hits Tier 0 immediately
        let coldStore = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await coldStore.bootstrapForColdStart()
        XCTAssertTrue(coldStore.isBootstrapped)
        XCTAssertEqual(coldStore.currentConversation?.id, activeID)
        XCTAssertEqual(coldStore.currentMessages.count, 24)
        XCTAssertEqual(coldStore.currentMessages.first?.toText(), "turn-96")
        XCTAssertEqual(coldStore.currentMessages.last?.toText(), "turn-119")
        XCTAssertTrue(coldStore.hasOlder(for: activeID))
        XCTAssertTrue(coldStore.isColdStartTailOnly(for: activeID))

        // Immediate LLM send right after cold start must expand active context to full hot window (>= 80) + new user message
        let newUserMsg = makeMessage(role: .user, parts: [UIMessagePart.Text(text: "turn-120-immediate", metadata: nil)])
        let contextForSend = await coldStore.activeContextMessages(
            for: activeID,
            currentWindowMessages: coldStore.currentMessages + [newUserMsg]
        )
        XCTAssertEqual(contextForSend.count, 81)
        XCTAssertEqual(contextForSend.first?.toText(), "turn-40")
        XCTAssertEqual(contextForSend.last?.toText(), "turn-120-immediate")

        // Background reconciliation populates all summaries without disturbing currentConversation
        let revBeforeReconcile = coldStore.currentRevision
        let listed = await coldStore.visibleSummariesForListing()
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(coldStore.currentRevision, revBeforeReconcile)

        // Seamless paging prepends exact earlier messages in order with zero gaps or duplicates
        let firstPageCount = await coldStore.loadOlderPage(for: activeID)
        XCTAssertEqual(firstPageCount, 60)
        XCTAssertEqual(coldStore.currentMessages.count, 84)
        XCTAssertEqual(coldStore.currentMessages.first?.toText(), "turn-36")
        XCTAssertTrue(coldStore.hasOlder(for: activeID))

        let secondPageCount = await coldStore.loadOlderPage(for: activeID)
        XCTAssertEqual(secondPageCount, 36)
        XCTAssertEqual(coldStore.currentMessages.count, 120)
        XCTAssertEqual(coldStore.currentMessages.first?.toText(), "turn-0")
        XCTAssertEqual(coldStore.currentMessages.last?.toText(), "turn-119")
        XCTAssertFalse(coldStore.hasOlder(for: activeID))
        XCTAssertFalse(coldStore.isColdStartTailOnly(for: activeID))
        XCTAssertEqual(coldStore.currentMessages.map { $0.toText() }, (0..<120).map { "turn-\($0)" })

        try await coldStore.storage.close()
    }

    func testColdStartCacheConsistencyAcrossMutationsAndStaleAutoHeal() async throws {
        let dir = try makeTempDir("IOSColdStartConsistency")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await store.bootstrapForColdStart()
        await store.awaitColdStartReconciliationForTesting()
        let convID = try XCTUnwrap(store.currentConversation?.id)

        // Save, rename, pin -> cache stays automatically in sync
        await store.saveCurrent(messages: [
            makeMessage(role: .user, parts: [UIMessagePart.Text(text: "hello-v1", metadata: nil)])
        ])
        await store.renameConversation(id: convID, title: "重命名标题")
        await store.togglePin(id: convID)
        await store.awaitColdStartReconciliationForTesting()
        try await store.storage.close()

        // Reopen cold -> cache must reflect latest message, title, pin immediately
        let reopened1 = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await reopened1.bootstrapForColdStart()
        XCTAssertEqual(reopened1.currentTitle, "重命名标题")
        XCTAssertEqual(reopened1.currentMessages.map { $0.toText() }, ["hello-v1"])
        XCTAssertEqual(reopened1.summaries.first?.isPinned, true)
        await reopened1.awaitColdStartReconciliationForTesting()

        // Simulate stale cache (e.g. external write mutated DB after cache snapshot was written)
        let staleCacheBytes = try Data(contentsOf: dir.appendingPathComponent("cold-start-tail-v1.bin"))
        await reopened1.saveCurrent(messages: [
            makeMessage(role: .user, parts: [UIMessagePart.Text(text: "hello-v1", metadata: nil)]),
            makeMessage(role: .assistant, parts: [UIMessagePart.Text(text: "external-v2", metadata: nil)]),
        ])
        try await reopened1.storage.close()
        // Overwrite cache file with the older snapshot to simulate a stale cache on disk
        try staleCacheBytes.write(to: dir.appendingPathComponent("cold-start-tail-v1.bin"), options: .atomic)

        let reopened2 = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let bgRevBefore = reopened2.backgroundContentRevision
        await reopened2.bootstrapForColdStart()
        // Tier 0 renders fast stale snapshot first
        XCTAssertEqual(reopened2.currentMessages.map { $0.toText() }, ["hello-v1"])
        // Background reconciliation detects stamp mismatch and auto-heals silently
        await reopened2.awaitColdStartReconciliationForTesting()
        XCTAssertEqual(reopened2.currentMessages.map { $0.toText() }, ["hello-v1", "external-v2"])
        XCTAssertGreaterThan(reopened2.backgroundContentRevision, bgRevBefore)

        // Next cold start hits the newly healed cache directly
        try await reopened2.storage.close()
        let reopened3 = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await reopened3.bootstrapForColdStart()
        XCTAssertEqual(reopened3.currentMessages.map { $0.toText() }, ["hello-v1", "external-v2"])
        await reopened3.awaitColdStartReconciliationForTesting()
        try await reopened3.storage.close()
    }

    func testColdStartCorruptCacheFallsBackSilentlyAndRebuilds() async throws {
        let dir = try makeTempDir("IOSColdStartCorruptFallback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seed = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await seed.bootstrapForColdStart()
        await seed.awaitColdStartReconciliationForTesting()
        let convID = try XCTUnwrap(seed.currentConversation?.id)
        await seed.saveCurrent(messages: (0..<35).map { idx in
            makeMessage(
                role: idx % 2 == 0 ? .user : .assistant,
                parts: [UIMessagePart.Text(text: "msg-\(idx)", metadata: nil)]
            )
        })
        await seed.awaitColdStartReconciliationForTesting()
        try await seed.storage.close()

        // Corrupt the binary cache file with garbage bytes
        let cacheURL = dir.appendingPathComponent("cold-start-tail-v1.bin")
        try Data("AMBT\u{0000}\u{0000}\u{0000}\u{0001}corrupted-garbage-payload".utf8).write(to: cacheURL, options: .atomic)

        // Cold start must silently fall back to SQLite tail with zero IO error and rebuild valid cache
        let recovered = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        await recovered.bootstrapForColdStart()
        XCTAssertTrue(recovered.isBootstrapped)
        XCTAssertNil(recovered.lastIOError)
        XCTAssertEqual(recovered.currentConversation?.id, convID)
        XCTAssertEqual(recovered.currentMessages.count, 24)
        XCTAssertEqual(recovered.currentMessages.first?.toText(), "msg-11")
        XCTAssertEqual(recovered.currentMessages.last?.toText(), "msg-34")
        XCTAssertTrue(recovered.hasOlder(for: convID))

        await recovered.awaitColdStartReconciliationForTesting()
        try await recovered.storage.close()

        // Rebuilt cache must now be valid and hit Tier 0 cleanly
        let nextLaunch = IOSConversationStore(baseDirectory: dir, lazyBlobHydration: true)
        let snapshot = try await nextLaunch.storage.readColdStartTailCache()
        XCTAssertNotNullSnapshot(snapshot, expectedID: convID, expectedCount: 24)
        await nextLaunch.bootstrapForColdStart()
        XCTAssertEqual(nextLaunch.currentMessages.last?.toText(), "msg-34")
        XCTAssertNil(nextLaunch.lastIOError)
        await nextLaunch.awaitColdStartReconciliationForTesting()
        try await nextLaunch.storage.close()
    }

    private func XCTAssertNotNullSnapshot(
        _ snapshot: ColdStartTailSnapshot?,
        expectedID: KotlinUuid,
        expectedCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let snapshot else {
            XCTFail("Expected non-nil ColdStartTailSnapshot", file: file, line: line)
            return
        }
        XCTAssertEqual(snapshot.window.conversation.id, expectedID, file: file, line: line)
        XCTAssertEqual(snapshot.window.conversation.messageNodes.count, expectedCount, file: file, line: line)
    }
}

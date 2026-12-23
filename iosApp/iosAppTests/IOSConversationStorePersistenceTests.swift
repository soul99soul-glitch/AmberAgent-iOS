import XCTest
import SwiftUI
import UIKit
import AVFoundation
@preconcurrency import Shared
@testable import iosApp


@MainActor
final class IOSConversationStorePersistenceTests: IOSConversationStoreTestCase {
    func testScreenshotDataURLsLiveInBlobsAndBackupsStaySelfContained() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreBlobs-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var bytes = [UInt8](repeating: 0, count: 40_000)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7) }
        let payload = Data(bytes).base64EncodedString()
        let dataURL = "data:image/png;base64," + payload
        let screenshot = UIMessage(
            id: KotlinUuid.companion.random(), role: .assistant,
            parts: [UIMessagePart.Image(url: dataURL, metadata: nil)],
            annotations: [],
            createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 10, day: 16, hour: 0, minute: 0, second: 0, nanosecond: 0),
            finishedAt: nil, modelId: nil, usage: nil, translation: nil
        )
        func imageURLs(_ store: IOSConversationStore) -> [String] {
            store.currentMessages.flatMap { $0.parts }.compactMap { ($0 as? UIMessagePart.Image)?.url }
        }

        let store = IOSConversationStore(baseDirectory: source)
        await store.bootstrap()
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "shot"), screenshot])
        let id = try XCTUnwrap(store.currentConversation?.id)

        // On disk: small JSON with a reference, decoded bytes in the blob directory.
        let exportedRaw = try await store.storage.exportConversationDocument(id: id)
        let raw = try XCTUnwrap(exportedRaw)
        XCTAssertTrue(raw.contains("amber-blob://"))
        XCTAssertFalse(raw.contains(String(payload.prefix(512))))
        let blobDirectory = source.appendingPathComponent("\(id).blobs")
        let blobs = try FileManager.default.contentsOfDirectory(atPath: blobDirectory.path)
        XCTAssertEqual(blobs.count, 1)
        XCTAssertEqual(try Data(contentsOf: blobDirectory.appendingPathComponent(blobs[0])), Data(bytes))

        // Upper layers still see the exact inline data URL after a restart.
        let restarted = IOSConversationStore(baseDirectory: source)
        await restarted.bootstrap()
        await restarted.selectConversation(id: id)
        XCTAssertEqual(imageURLs(restarted), [dataURL])

        // Backups inline the blob so they restore anywhere (including older versions).
        let exportedZip = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: source)
        let zip = try XCTUnwrap(exportedZip)
        let documents = try IOSSyncBackup.conversationDocuments(zipData: zip)
        XCTAssertEqual(documents.count, 1)
        XCTAssertTrue(documents[0].contains(dataURL))
        XCTAssertFalse(documents[0].contains("amber-blob://"))

        let destination = IOSConversationStore(baseDirectory: target)
        await destination.bootstrap()
        _ = try await destination.importConversationDocuments(documents)
        await destination.selectConversation(id: id)
        XCTAssertEqual(imageURLs(destination), [dataURL])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("\(id).blobs").path))

        // Corrupt or unreadable blobs fail backup; the store keeps a detectable
        // placeholder and the original reference.
        let blobURL = blobDirectory.appendingPathComponent(blobs[0])
        let blobBytes = try Data(contentsOf: blobURL)
        var changedBytes = blobBytes
        changedBytes[changedBytes.startIndex] ^= 1
        for corruptBytes in [changedBytes, Data()] {
            try corruptBytes.write(to: blobURL)
            do {
                _ = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: source)
                XCTFail("Corrupt blob must fail backup export")
            } catch {}
            let corrupted = IOSConversationStore(baseDirectory: source)
            await corrupted.bootstrap()
            await corrupted.selectConversation(id: id)
            let image = try XCTUnwrap(
                corrupted.currentMessages.flatMap { $0.parts }.compactMap { $0 as? UIMessagePart.Image }.first
            )
            XCTAssertTrue(image.isMissingBlobPlaceholder())
            XCTAssertNotNil(image.metadata?[ConversationBlobsKt.MISSING_BLOB_METADATA_KEY])
        }
        try FileManager.default.removeItem(at: blobURL)
        try FileManager.default.createDirectory(at: blobURL, withIntermediateDirectories: false)
        do {
            _ = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: source)
            XCTFail("Unreadable blob directory must fail backup export")
        } catch {}
        let unreadable = IOSConversationStore(baseDirectory: source)
        await unreadable.bootstrap()
        await unreadable.selectConversation(id: id)
        let placeholder = try XCTUnwrap(
            unreadable.currentMessages.flatMap { $0.parts }.compactMap { $0 as? UIMessagePart.Image }.first
        )
        XCTAssertTrue(placeholder.isMissingBlobPlaceholder())
        XCTAssertNotNil(placeholder.metadata?[ConversationBlobsKt.MISSING_BLOB_METADATA_KEY])
        try FileManager.default.removeItem(at: blobURL)
        try blobBytes.write(to: blobURL)

        // Deleting the conversation removes its blobs.
        let deleted = await restarted.deleteConversation(id: id)
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blobDirectory.path))
    }

    func testSendMessagePersistsAcrossStoreRestart() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStorePhase2Acceptance-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let firstStore = IOSConversationStore(baseDirectory: baseDirectory)
        await firstStore.bootstrap()
        let firstConversationId = try XCTUnwrap(firstStore.currentConversation?.id)

        let firstViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        firstViewModel.conversationStore = firstStore
        firstViewModel.reloadFromStore()
        firstViewModel.inputText = "phase2 persistence acceptance"
        firstViewModel.sendMessage()

        let didPersistBeforeRestart = await waitFor {
            firstStore.currentMessages.map { $0.toText() } == ["phase2 persistence acceptance"]
        }
        XCTAssertTrue(didPersistBeforeRestart)

        let restartedStore = IOSConversationStore(baseDirectory: baseDirectory)
        await restartedStore.bootstrap()
        XCTAssertEqual(restartedStore.currentConversation?.id, firstConversationId)

        let restartedViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        restartedViewModel.conversationStore = restartedStore
        restartedViewModel.reloadFromStore()

        XCTAssertEqual(restartedViewModel.messages.map { $0.toText() }, ["phase2 persistence acceptance"])
    }

    func testSelectedFileContextPersistsAcrossStoreRestart() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreFileContext-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let firstStore = IOSConversationStore(baseDirectory: baseDirectory)
        await firstStore.bootstrap()
        let firstConversationId = try XCTUnwrap(firstStore.currentConversation?.id)

        let documentStore = DocumentAccessStore()
        _ = documentStore.registerPickedFile(try makeTempFile(text: "Persistent selected file body"))
        let executor = IOSLocalToolExecutor(
            permissionStore: IOSPermissionStore(userDefaults: isolatedDefaults()),
            documentStore: documentStore
        )
        let firstViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            localToolExecutor: executor,
            autoGenerateResponses: false
        )
        firstViewModel.conversationStore = firstStore
        firstViewModel.reloadFromStore()

        await firstViewModel.attachSelectedFilePreviewToNextMessage()
        firstViewModel.inputText = "Use this file"
        firstViewModel.sendMessage()

        let didPersistBeforeRestart = await waitFor {
            firstStore.currentMessages.first?.toText().contains("[文件上下文]") == true
        }
        XCTAssertTrue(didPersistBeforeRestart)

        let restartedStore = IOSConversationStore(baseDirectory: baseDirectory)
        await restartedStore.bootstrap()
        XCTAssertEqual(restartedStore.currentConversation?.id, firstConversationId)

        let restartedViewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        restartedViewModel.conversationStore = restartedStore
        restartedViewModel.reloadFromStore()

        let text = try XCTUnwrap(restartedViewModel.messages.first?.toText())
        XCTAssertTrue(text.contains("Use this file"))
        XCTAssertTrue(text.contains("[文件上下文]"))
        XCTAssertTrue(text.contains("来源文件："))
        XCTAssertTrue(text.contains("Persistent selected file body"))
    }

    /// P2.5 回归防线:后台生成/工具回填落盘必须 bump 定向的 backgroundContentRevision +
    /// 把目标会话 id 加入 pendingBackgroundContentConversationIds,但绝不能碰
    /// conversationSwitchedRevision(否则会复发"每次落盘重灌历史"的甩回老 bug)。
    /// 同时锁定普通前台落盘(saveCurrent/save)不得触碰这个定向信号。
    func testBackgroundCompletionBumpsDirectedSignalWithoutTouchingSwitchRevision() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreBackgroundCompletion-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let convId = try XCTUnwrap(store.currentConversation?.id)

        let baseMessages = [UIMessage.companion.user(prompt: "q")]
        await store.saveCurrent(messages: baseMessages)

        // 基线:先确认普通前台落盘(saveCurrent)不碰 backgroundContentRevision。
        XCTAssertEqual(store.backgroundContentRevision, 0, "普通前台落盘不应 bump backgroundContentRevision")
        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.isEmpty,
            "普通前台落盘不应往 pendingBackgroundContentConversationIds 塞任何 id"
        )

        let switchBaseline = store.conversationSwitchedRevision

        // 1) saveBackgroundCompletion 成功落盘后:backgroundContentRevision +1、
        //    pendingBackgroundContentConversationIds 含目标会话、conversationSwitchedRevision 不变。
        let completedMessages = baseMessages + [UIMessage.companion.assistant(prompt: "背景生成结果")]
        await store.saveBackgroundCompletion(
            baseMessages: baseMessages,
            completedMessages: completedMessages,
            to: convId
        )
        XCTAssertEqual(store.backgroundContentRevision, 1, "saveBackgroundCompletion 应 bump backgroundContentRevision")
        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.contains(String(describing: convId)),
            "saveBackgroundCompletion 应把目标会话加入 pendingBackgroundContentConversationIds"
        )
        XCTAssertEqual(
            store.conversationSwitchedRevision, switchBaseline,
            "saveBackgroundCompletion 不应 bump conversationSwitchedRevision"
        )
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["q", "背景生成结果"])

        // 2) saveBackgroundToolCompletion 同上验证。
        let baseMessages2 = store.currentMessages
        let completedMessages2 = baseMessages2 + [UIMessage.companion.assistant(prompt: "工具回填结果")]
        await store.saveBackgroundToolCompletion(
            baseMessages: baseMessages2,
            completedMessages: completedMessages2,
            to: convId
        )
        XCTAssertEqual(store.backgroundContentRevision, 2, "saveBackgroundToolCompletion 应再次 bump backgroundContentRevision")
        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.contains(String(describing: convId)),
            "saveBackgroundToolCompletion 应把目标会话加入 pendingBackgroundContentConversationIds"
        )
        XCTAssertEqual(
            store.conversationSwitchedRevision, switchBaseline,
            "saveBackgroundToolCompletion 不应 bump conversationSwitchedRevision"
        )

        // 3) 再来一次普通前台落盘(save(messages:to:)):backgroundContentRevision 不应继续增长。
        await store.save(messages: store.currentMessages + [UIMessage.companion.user(prompt: "foreground edit")], to: convId)
        XCTAssertEqual(store.backgroundContentRevision, 2, "普通前台 save(messages:to:) 不应继续 bump backgroundContentRevision")
    }

    func testBackgroundToolCompletionPatchesExistingToolCallAndPreservesForegroundMessages() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreBackgroundToolParity-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let convId = try XCTUnwrap(store.currentConversation?.id)

        let user = UIMessage.companion.user(prompt: "查一下 amber")
        let pendingTool = assistantToolMessage()
        let baseMessages = [user, pendingTool]
        await store.saveCurrent(messages: baseMessages)

        let foreground = UIMessage.companion.user(prompt: "同时补一句前台消息")
        await store.saveCurrent(messages: baseMessages + [foreground])

        let completedTool = assistantToolMessage(output: [
            UIMessagePart.Text(text: "{\"result\":\"done\"}", metadata: nil)
        ])
        await store.saveBackgroundToolCompletion(
            baseMessages: baseMessages,
            completedMessages: [user, completedTool],
            to: convId
        )

        XCTAssertEqual(store.currentMessages.count, 3)
        XCTAssertEqual(store.currentMessages[0].toText(), "查一下 amber")
        XCTAssertEqual(store.currentMessages[2].toText(), "同时补一句前台消息")
        let tool = store.currentMessages[1].parts.compactMap { $0 as? UIMessagePart.Tool }.first
        let output = tool?.output.compactMap { $0 as? UIMessagePart.Text }.first?.text
        XCTAssertEqual(output, "{\"result\":\"done\"}")
        XCTAssertFalse(
            store.currentMessages.map { $0.toText() }.contains { $0.contains("后台工具执行已完成") },
            "能原地补齐 tool output 时不应追加 notice 气泡"
        )
    }

    func testBackgroundSaveReportsFailureAfterConversationWasDeleted() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreBackgroundSaveResult-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let deletedId = try XCTUnwrap(store.currentConversation?.id)
        let baseMessages = [UIMessage.companion.user(prompt: "base")]
        await store.saveCurrent(messages: baseMessages)
        await store.deleteConversation(id: deletedId)

        let completionSaved = await store.saveBackgroundCompletion(
            baseMessages: baseMessages,
            completedMessages: baseMessages + [UIMessage.companion.assistant(prompt: "late")],
            to: deletedId
        )
        let toolSaved = await store.saveBackgroundToolCompletion(
            baseMessages: baseMessages,
            completedMessages: baseMessages,
            to: deletedId
        )

        XCTAssertFalse(completionSaved)
        XCTAssertFalse(toolSaved)
    }

    func testDeleteFailureDoesNotCommitOwnerCleanupOrSwitchConversation() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreDeleteFailure-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        store.beforeDeleteForTesting = {
            throw NSError(domain: "IOSConversationStoreTests", code: 1)
        }
        var didCommitOwnerCleanup = false

        let didDelete = await store.deleteConversation(id: conversationId) { _ in
            didCommitOwnerCleanup = true
        }

        XCTAssertFalse(didDelete)
        XCTAssertFalse(didCommitOwnerCleanup)
        XCTAssertEqual(store.currentConversation?.id, conversationId)
        XCTAssertTrue(store.summaries.contains(where: { $0.id == conversationId }))
    }

    /// 观察合并丢通知防线:两会话在同一 tick 先后落盘时,单值信号会被后落盘的覆盖,
    /// 先落的那个会话丢失通知。集合语义天然免疫——两个 id 都应留在待通知集合里。
    func testPendingBackgroundContentConversationIdsSurvivesSameTickMultiConversationLanding() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStorePendingMerge-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let firstConvId = try XCTUnwrap(store.currentConversation?.id)
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "q1")])

        await store.newConversation()
        let secondConvId = try XCTUnwrap(store.currentConversation?.id)
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "q2")])

        // 会话一先落盘后台完成。
        await store.saveBackgroundCompletion(
            baseMessages: [UIMessage.companion.user(prompt: "q1")],
            completedMessages: [UIMessage.companion.user(prompt: "q1"), UIMessage.companion.assistant(prompt: "a1")],
            to: firstConvId
        )
        // 会话二紧接着（同 tick）落盘后台完成。
        await store.saveBackgroundCompletion(
            baseMessages: [UIMessage.companion.user(prompt: "q2")],
            completedMessages: [UIMessage.companion.user(prompt: "q2"), UIMessage.companion.assistant(prompt: "a2")],
            to: secondConvId
        )

        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.contains(String(describing: firstConvId)),
            "先落盘的会话一不应被后落盘的会话二覆盖丢失"
        )
        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.contains(String(describing: secondConvId)),
            "后落盘的会话二也应保留在待通知集合里"
        )
    }

    /// consumeBackgroundContentNotification 只应移除指定会话的待通知状态,不得误清其他会话。
    func testConsumeBackgroundContentNotificationOnlyRemovesSpecifiedConversation() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreConsumeSelective-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let firstConvId = try XCTUnwrap(store.currentConversation?.id)
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "q1")])

        await store.newConversation()
        let secondConvId = try XCTUnwrap(store.currentConversation?.id)
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "q2")])

        await store.saveBackgroundCompletion(
            baseMessages: [UIMessage.companion.user(prompt: "q1")],
            completedMessages: [UIMessage.companion.user(prompt: "q1"), UIMessage.companion.assistant(prompt: "a1")],
            to: firstConvId
        )
        await store.saveBackgroundCompletion(
            baseMessages: [UIMessage.companion.user(prompt: "q2")],
            completedMessages: [UIMessage.companion.user(prompt: "q2"), UIMessage.companion.assistant(prompt: "a2")],
            to: secondConvId
        )

        store.consumeBackgroundContentNotification(for: String(describing: firstConvId))

        XCTAssertFalse(
            store.pendingBackgroundContentConversationIds.contains(String(describing: firstConvId)),
            "consume 应移除指定会话的待通知状态"
        )
        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.contains(String(describing: secondConvId)),
            "consume 不应误清其他会话的待通知状态"
        )
    }

    /// 负向锁:普通前台落盘(saveCurrent/save)绝不能往 pendingBackgroundContentConversationIds 塞 id,
    /// 否则会误触发 ChatView 的后台内容上屏路径。
    func testForegroundSaveDoesNotPopulatePendingBackgroundContentConversationIds() async throws {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreForegroundNoPending-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDirectory) }

        let store = IOSConversationStore(baseDirectory: baseDirectory)
        await store.bootstrap()
        let convId = try XCTUnwrap(store.currentConversation?.id)

        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "q")])
        await store.save(messages: [UIMessage.companion.user(prompt: "q"), UIMessage.companion.assistant(prompt: "a")], to: convId)

        XCTAssertTrue(
            store.pendingBackgroundContentConversationIds.isEmpty,
            "普通前台落盘不应往 pendingBackgroundContentConversationIds 塞任何 id"
        )
    }

    func testCompactionSidecarLeavesTranscriptAndBackupImmutableAndIsCleanedOnRestoreAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreC4Compaction-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = IOSConversationStore(baseDirectory: source)
        await store.bootstrap()
        let messages: [UIMessage] = (1...8).flatMap { turn in
            [
                UIMessage.companion.user(prompt: "Turn \(turn) user message on iosApp/iosApp/AppShell.swift " + String(repeating: "context ", count: 30)),
                UIMessage.companion.assistant(prompt: "Turn \(turn) assistant reply with commit abc1234 " + String(repeating: "detail ", count: 30))
            ]
        }
        await store.saveCurrent(messages: messages)
        let convId = try XCTUnwrap(store.currentConversation?.id)
        let convIdString = String(describing: convId).lowercased()
        defer { try? IOSContextCompactionCoordinator.shared.removeCompacts(conversationIds: [convIdString]) }

        let exportedBeforeCompaction = try await store.storage.exportConversationDocument(id: convId)
        let transcriptBeforeCompaction = try XCTUnwrap(exportedBeforeCompaction)

        let compactsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("conversation-compacts", isDirectory: true)
        try FileManager.default.createDirectory(at: compactsDir, withIntermediateDirectories: true)
        let compactFile = compactsDir.appendingPathComponent("\(convIdString).json")
        defer { try? FileManager.default.removeItem(at: compactFile) }

        let coveredIds = messages.prefix(12).map { String(describing: $0.id) }
        let compactRecord: [String: Any] = [
            "id": "compact-c4-1",
            "conversationId": convIdString,
            "summary": """
            <compact_handoff version="1">
            {"goal":"Verify C4 immutability","progress":["completed turns 1-6"],"decisions":[],"open_items":[],"next_step":"continue turn 7","critical_facts":["iosApp/iosApp/AppShell.swift","abc1234"],"artifacts":["iosApp/iosApp/AppShell.swift"],"Verify":"true"}
            </compact_handoff>
            """,
            "level": 1,
            "sourceStartIndex": 0,
            "sourceEndIndex": 11,
            "sourceMessageIds": coveredIds,
            "tokenEstimate": 120,
            "createdAt": 1_000,
            "updatedAt": 1_000,
            "status": "completed"
        ]
        try JSONSerialization.data(withJSONObject: [compactRecord]).write(to: compactFile)

        let boundaries = IOSContextCompactionCoordinator().timelineBoundaries(
            conversationId: convId,
            messages: store.currentMessages
        )
        XCTAssertEqual(boundaries.count, 1, "压缩应生成会话级上下文摘要边界")
        XCTAssertTrue(FileManager.default.fileExists(atPath: compactFile.path))

        // C4: Original transcript on disk and in store must remain 100% immutable after compaction
        let exportedAfterCompaction = try await store.storage.exportConversationDocument(id: convId)
        let transcriptAfterCompaction = try XCTUnwrap(exportedAfterCompaction)
        XCTAssertEqual(transcriptAfterCompaction, transcriptBeforeCompaction, "压缩只写独立 sidecar，严禁改动原始会话数据")
        XCTAssertEqual(store.currentMessages.count, messages.count, "压缩不得裁剪 store.currentMessages 原文")

        // Backup exports full uncompacted conversation; restoring into a store clears stale local compaction sidecar
        let exportedZip = try await IOSSyncBackup.conversationsZip(fromStorage: store.storage, baseDirectory: source)
        let zip = try XCTUnwrap(exportedZip)
        let documents = try IOSSyncBackup.conversationDocuments(zipData: zip)
        XCTAssertEqual(documents.count, 1)

        _ = try await store.importConversationDocuments(documents)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: compactFile.path),
            "导入备份覆盖会话时应清理旧的本地压缩 sidecar"
        )
        XCTAssertTrue(
            IOSContextCompactionCoordinator().timelineBoundaries(
                conversationId: convId,
                messages: store.currentMessages
            ).isEmpty
        )

        // Re-write compact sidecar and then delete conversation: deletion must also remove compaction sidecar
        try JSONSerialization.data(withJSONObject: [compactRecord]).write(to: compactFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: compactFile.path))
        let didDelete = await store.deleteConversation(id: convId)
        XCTAssertTrue(didDelete)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: compactFile.path),
            "删除会话后应同步清理对应的压缩 sidecar"
        )
    }

}

@MainActor
final class VoiceMessageTests: IOSAgentToolEngineTestCase {
    func testVoiceReceiptReplacesRecordingButKeepsPendingWorkAndApproval() throws {
        let clip = VoiceClip(url: URL.temporaryDirectory.appending(path: "reply.mp3"), seconds: 20, transcript: "晚安")
        let audio = try clip.part()
        let user = userMessage("再发一条")
        func pending(_ name: String) -> UIMessagePart.Tool {
            UIMessagePart.Tool(toolCallId: name, toolName: name, input: "{}", output: [],
                               approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        }
        let recording = pending(VoiceMessageTool.name)
        let search = pending("web_search")
        func entry(_ parts: [UIMessagePart]) throws -> NativeTimelineEntry {
            let message = IOSChatForegroundFixtures.assistantMessage(parts: parts)
            let id = ChatMessageProjector.messageId(for: message)
            let projection = NativeTimelineProjector.build(messages: [user, message], event: .toolResultAppended,
                isGenerationActive: true, streamedMessageIDs: [id], liveTaskTailIDs: [id])
            return try XCTUnwrap(projection.messageEntry(for: id))
        }
        func status(_ row: NativeTimelineEntry, _ kind: ChatActivityIslandState.Kind, tool: UIMessagePart.Tool?) -> Bool {
            let activity = ChatTimelineActivity(anchorMessageID: row.messageId ?? row.id, hasAssistant: true,
                presentation: .activity(kind: kind, title: "录一段话给你…", systemImage: "mic", tint: .amber),
                tool: tool, taskSlot: nil, plannedStages: [], stagePlanStartedUptime: nil,
                liveReasoningSummary: nil, tracksTaskLiveness: false, showsThought: false)
            return activity.shouldDisplayBelow(row)
        }
        XCTAssertTrue(try entry([recording]).isGlobalStatusOnly)
        let row = try entry([audio])
        XCTAssertFalse(row.isGlobalStatusOnly)
        XCTAssertFalse(row.isAwaitingSegmentedFirstBlock)
        XCTAssertFalse(row.isAssistantContinuation)
        XCTAssertFalse(status(row, .tool, tool: recording))
        XCTAssertFalse(status(row, .generating, tool: nil))
        XCTAssertFalse(status(row, .thinking, tool: nil))
        XCTAssertTrue(status(row, .awaitingUser, tool: nil))
        XCTAssertTrue(status(row, .tool, tool: search))
        XCTAssertTrue(status(try entry([audio, search]), .tool, tool: recording))
        let captioned = try entry([UIMessagePart.Text(text: "听听看", metadata: nil), audio])
        XCTAssertFalse(status(captioned, .tool, tool: recording))
        XCTAssertFalse(captioned.isAwaitingSegmentedFirstBlock)
    }

    func testVoiceBarFadesOnceWithoutRestartingSegmentedHeader() async throws {
        let suite = "VoiceEntrance-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        preferences.set(true, forKey: IOSDisplayPreferenceKeys.agentName)
        IOSChatRenderPreferences.shared.syncFromDefaults(preferences)
        defer { IOSChatRenderPreferences.shared.syncFromDefaults(.standard) }
        let clip = VoiceClip(url: URL.temporaryDirectory.appending(path: "bar.mp3"), seconds: 20, transcript: "晚安")
        let message = IOSChatForegroundFixtures.assistantMessage(parts: [try clip.part()])
        let id = ChatMessageProjector.messageId(for: message)
        let host = UIHostingController(rootView: MessageBubbleView(message: message, isGenerating: true,
            isChatGenerationActive: true, isLastMessage: true, hasEverStreamed: true)
            .frame(width: 345, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            .environment(\.scenePhase, .active))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let key = "\(id):voice:bar.mp3"
        for _ in 0..<50 where !ChatLiveEntranceRegistry.hasRevealed(key) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ChatLiveEntranceRegistry.hasRevealed(key))
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed("\(id):segmented-header"))
        XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 345, height: 500)).height,
                             VoiceMessageBar.barHeight + ChatLayout.assistantPartSpacing)
    }

    func testProactiveVoiceKeepsOnlyDistinctCaption() throws {
        let json = #"{"seq":3,"id":"ev1","kind":"proactive_message","text":"听听看","voiceMessage":{"version":"voice-msg-v1","maxDurationSeconds":60,"estimatedDurationSeconds":3,"transcript":"早点睡","pureVoice":false}}"#
        let event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(json.utf8))
        let voice = try XCTUnwrap(event.voiceMessage)
        XCTAssertFalse(voice.pureOnly(event.text))
        XCTAssertTrue(voice.pureOnly("  早点睡\n"))
        XCTAssertTrue(voice.pureOnly("  "))
    }

    func testCloudVoiceUsesSystemClipWithoutAttachmentOrPaidProvider() async throws {
        let eventID = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: eventID))
        defer { defaults.removePersistentDomain(forName: eventID) }
        let store = IOSSharedSettingsStore(userDefaults: defaults, loadCredential: { _ in nil },
                                          storeCredential: { _, _ in false }, deleteCredential: { _ in false })
        XCTAssertEqual(store.activeTtsProfile().provider, .system)
        let voice = DialogueVoiceMessage(version: "voice-msg-v1", transcript: "今晚早点休息。", estimatedDurationSeconds: 2,
                                         maxDurationSeconds: 60, audioAttachmentId: nil, pureVoice: true)
        XCTAssertTrue(voice.pureOnly("不重复显示"))
        let clip = try await VoiceMessageTool.resolve(voice.transcript, store: store, eventID: eventID)
        defer { try? FileManager.default.removeItem(at: clip.url) }
        XCTAssertTrue((1...60).contains(clip.seconds))
        XCTAssertEqual(clip.transcript, voice.transcript)
        let file = try AVAudioFile(forReading: clip.url)
        XCTAssertGreaterThan(Double(file.length) / file.fileFormat.sampleRate, 0.25)
        let cached = try await VoiceMessageTool.resolve(voice.transcript, store: nil, eventID: eventID)
        XCTAssertEqual(cached, clip)

        let liveKey = "cloud-entry:\(eventID)"
        let historyKey = "history-entry:\(eventID)"
        let row = CloudVoiceRow(eventID: eventID, voice: voice, text: "不重复显示") { text in
            XCTFail("纯语音不得重复显示文字")
            return Text(verbatim: text)
        }
        let host = UIHostingController(rootView: VStack {
            row.chatLiveEntrance(key: historyKey, isLive: false)
            row.chatLiveEntrance(key: liveKey, isLive: true)
        }.environment(\.scenePhase, .active))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let suffix = ":voice:\(clip.url.lastPathComponent)"
        for _ in 0..<50 where !ChatLiveEntranceRegistry.hasRevealed(liveKey + suffix) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ChatLiveEntranceRegistry.hasRevealed(liveKey + suffix))
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(historyKey + suffix))
        XCTAssertFalse(ChatLiveEntranceRegistry.hasRevealed(suffix))
    }

    func testVoiceBarLayout() throws {
        let bars = VStack(alignment: .leading, spacing: 8) {
            ForEach([1, 14, 60], id: \.self) { seconds in
                VoiceMessageBar(clip: VoiceClip(url: URL.temporaryDirectory.appending(path: "\(seconds).mp3"),
                                               seconds: seconds, transcript: "你好"))
            }
        }.padding(12).frame(width: 320, alignment: .leading).background(Color.white)
        let renderer = ImageRenderer(content: bars)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThanOrEqual(image.size.height, 3 * VoiceMessageBar.barHeight + 40)
        let attachment = XCTAttachment(image: image)
        attachment.name = "VoiceBars"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testInteraction() {
        var state = VoiceBarInteraction()
        let id = UUID().uuidString
        let layout = ChatTimelineRowLayoutInvalidation.self
        let global = layout.unscopedGenerationForTesting()
        let chunk = layout.currentChunkToken(orderedMessageIDs: [id], layoutSignature: 0)
        XCTAssertEqual(state.transcriptLabel, "转文字")
        state.toggleTranscript(rowID: id)
        XCTAssertTrue(state.expanded)
        XCTAssertEqual(state.transcriptLabel, "收起文字")
        XCTAssertEqual(layout.rowGenerationForTesting(id), 1)
        XCTAssertTrue(layout.remeasuresOnChildUpdate(id))
        XCTAssertNotEqual(chunk, layout.currentChunkToken(orderedMessageIDs: [id], layoutSignature: 0))
        XCTAssertFalse(state.observe(0))
        XCTAssertFalse(state.heard)
        XCTAssertTrue(state.observe(0.2))
        XCTAssertTrue(state.heard)
        XCTAssertFalse(state.observe(0.4))
        state.toggleTranscript(rowID: id)
        XCTAssertFalse(state.expanded)
        XCTAssertTrue(state.heard)
        XCTAssertEqual(layout.rowGenerationForTesting(id), 2)
        state.toggleTranscript(rowID: nil)
        XCTAssertEqual(layout.unscopedGenerationForTesting(), global)
    }

    func testLimits() throws {
        XCTAssertNoThrow(try VoiceMessageTool.check(String(repeating: "好", count: 192), speed: 0.8))
        XCTAssertThrowsError(try VoiceMessageTool.check(String(repeating: "好", count: 193), speed: 0.8))
        XCTAssertEqual(try VoiceMessageTool.duration(0.25), 1)
        XCTAssertEqual(try VoiceMessageTool.duration(60), 60)
        for seconds in [60.001, .nan, .infinity, 0] {
            XCTAssertThrowsError(try VoiceMessageTool.duration(seconds))
        }
    }

    func testVoiceOnlyToolPersistsAndProjectsTranscript() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = VoiceClip(url: root.appending(path: "test.mp3"), seconds: 14, transcript: "想你了")
        let name = VoiceMessageTool.name
        let provider = ScriptedProvider([toolCallMessage(toolCallId: "voice", toolName: name, input: #"{"text":"想你了"}"#)])
        let engine = IOSAgentToolEngine(provider: provider,
            executors: [name: RecordingExecutor(.filledParts([try clip.part()]))], configuration: .init(maxSteps: 4))
        let result = await engine.run(providerSetting: makeProviderSetting(),
                                      messages: [userMessage("在吗")], params: makeParams(tools: [name]))
        XCTAssertEqual(provider.callCount, 1)
        let messages = result.messages
        XCTAssertFalse(ChatGenerationSupport.isEmptyAssistantResponse(messages))
        let store = IOSConversationStore(baseDirectory: root)
        await store.bootstrap()
        await store.saveCurrent(messages: messages)
        let restarted = IOSConversationStore(baseDirectory: root)
        await restarted.bootstrap()
        let last = try XCTUnwrap(restarted.currentMessages.last)
        XCTAssertEqual(last.parts.count, 1)
        let audio = try XCTUnwrap(last.parts.first as? UIMessagePart.Audio)
        XCTAssertEqual(VoiceClip(audio), clip)
        XCTAssertEqual(IOSMediaAttachmentRequestBudget.apply([last]).first?.toText(), "[语音消息 14s] 想你了")
        XCTAssertEqual(VoiceClip.history(last).toText(), "[语音消息 14s] 想你了")
    }

    func testCloudVoiceFallbackAndCache() async throws {
        let json = #"{"seq":3,"id":"ev1","role":"assistant","kind":"assistant_reply","voiceMessage":{"version":"voice-msg-v1","maxDurationSeconds":60,"estimatedDurationSeconds":3,"transcript":"早点睡","pureVoice":true}}"#
        let event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(json.utf8))
        let voice = try XCTUnwrap(event.voiceMessage)
        XCTAssertTrue(voice.pureOnly(event.text))
        XCTAssertEqual(event.text, voice.transcript)
        let key = UUID().uuidString
        do {
            _ = try await VoiceMessageTool.resolve(voice.transcript, store: nil, eventID: key)
            XCTFail("Unexpected synthesis")
        } catch VoiceMessageTool.Failure.unavailable {}
        XCTAssertNotEqual(VoiceMessageTool.cacheName(key), VoiceMessageTool.cacheName("other"))
        XCTAssertEqual(VoiceMessageBar.barHeight, 44)
        XCTAssertLessThan(VoiceMessageBar.waveWidth(1), VoiceMessageBar.waveWidth(60))
    }
}

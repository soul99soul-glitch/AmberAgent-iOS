import XCTest
@testable import AmberMac

@MainActor final class DesktopBackupTests: XCTestCase {
    @MainActor private final class Storage: DesktopConversationStorage {
        let memory: DesktopMemoryConversationStorage
        var saves = 0
        var failAtSave: Int?
        var beforeSaveFailure: (() -> Void)?
        var holdFirstSave = false
        var saveGate: CheckedContinuation<Void, Never>?
        var memoryMappings: [[Int: Int]] = []
        init(_ values: [DesktopConversation]) { memory = DesktopMemoryConversationStorage(values) }
        func loadAll() async throws -> [DesktopConversation] { memory.values }
        func save(_ value: DesktopConversation) async throws -> DesktopConversation {
            saves += 1
            if saves == failAtSave {
                beforeSaveFailure?()
                throw DesktopRuntimeError.message("disk failure")
            }
            let saved = try await memory.save(value)
            if holdFirstSave, saves == 1 { await withCheckedContinuation { saveGate = $0 } }
            return saved
        }
        func delete(_ id: UUID) async throws { try await memory.delete(id) }
        func remapMemoryCitations(_ value: DesktopConversation, mapping: [Int: Int]) async throws -> DesktopConversation {
            memoryMappings.append(mapping)
            return value
        }
    }
    private final class Provider: DesktopTextProvider {
        var run: DesktopGeneration?
        func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
            let value = DesktopGeneration(); run = value; return value
        }
    }

    private func payload(_ values: [DesktopConversation]) throws -> DesktopBackupPayload {
        DesktopBackupPayload(conversations: try values.map {
            .init(id: $0.id, document: try DesktopJSON.encode(DesktopConversationExport(conversation: $0)),
                files: [.init(path: "outputs/result.txt", data: Data("original file".utf8))])
        })
    }
    private func coordinator(_ storage: Storage, directory: URL,
                             artifactShelf: DesktopArtifactShelf = DesktopArtifactShelf()) -> DesktopBackupCoordinator {
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.backup.\(UUID().uuidString)")!, credentials: DesktopMemoryCredentials())
        return DesktopBackupCoordinator(storage: storage, files: DesktopWorkspaceFiles(directory: directory.appendingPathComponent("files")),
            insights: DesktopConversationInsights(directory: directory.appendingPathComponent("insights")), settings: settings,
            knowledge: DesktopKnowledgeStore(directory: directory.appendingPathComponent("knowledge")), artifactShelf: artifactShelf)
    }

    func testEncryptedAndPlainRoundTripAndWrongPassword() throws {
        let original = DesktopConversation(title: "private title", messages: [DesktopMessage(role: .user, text: "private body")])
        let value = try payload([original])
        let encrypted = try DesktopBackup.encode(value, password: "correct password")
        XCTAssertFalse(String(decoding: encrypted, as: UTF8.self).contains("private body"))
        let restored = try DesktopBackup.decode(encrypted, password: "correct password")
        XCTAssertEqual(restored.conversations[0].document, value.conversations[0].document)
        XCTAssertEqual(restored.conversations[0].files, value.conversations[0].files)
        XCTAssertThrowsError(try DesktopBackup.decode(encrypted, password: "wrong password"))
        XCTAssertThrowsError(try DesktopBackup.decode(encrypted, password: nil))
        let spaces = try DesktopBackup.encode(value, password: "   ")
        XCTAssertThrowsError(try DesktopBackup.decode(spaces, password: nil))
        XCTAssertEqual(try DesktopBackup.decode(spaces, password: "   ").conversations[0].id, original.id)
        let plain = try DesktopBackup.encode(value, password: nil)
        XCTAssertEqual(try DesktopBackup.decode(plain, password: nil).conversations[0].id, original.id)
    }

    func testCorruptDuplicateAndTraversalArchivesAreRejected() throws {
        let conversation = DesktopConversation()
        var value = try payload([conversation])
        let encoded = try DesktopBackup.encode(value, password: "secret")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json["payload"] = Data("corrupt".utf8).base64EncodedString()
        XCTAssertThrowsError(try DesktopBackup.decode(JSONSerialization.data(withJSONObject: json), password: "secret"))
        value.conversations.append(value.conversations[0])
        XCTAssertThrowsError(try DesktopBackup.encode(value, password: nil))
        value = try payload([conversation])
        for path in ["../escape", "/tmp/escape", "a//b", "a/../b", "a\\b"] {
            value.conversations[0].files = [.init(path: path, data: Data())]
            XCTAssertThrowsError(try DesktopBackup.encode(value, password: nil))
        }
        value.conversations[0].files = [.init(path: "same", data: Data()), .init(path: "same", data: Data())]
        XCTAssertThrowsError(try DesktopBackup.encode(value, password: nil))
    }

    func testEmptyRestorePersistsChatAndKeepsMaterialFilesSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "restore.primary.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopMemoryConversationStorage([])
        let files = DesktopWorkspaceFiles(directory: root)
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: Provider(),
                                         initialConversations: [], files: files)
        var backup = try payload([DesktopConversation(messages: [.init(role: .user, text: "原对话")])])
        backup.preferences = .init(settings)
        let data = try DesktopBackup.encode(backup, password: nil)
        let task = try XCTUnwrap(workspace.importBackup(data: data, password: nil))
        await task.value
        let primary = try XCTUnwrap(workspace.primaryConversationID)
        let materials = try XCTUnwrap(workspace.recordPreview?.id)
        XCTAssertNotEqual(primary, materials)
        XCTAssertEqual(workspace.selectedID, primary)
        XCTAssertEqual(workspace.chatTargets, [primary: "primary"])
        XCTAssertEqual(defaults.string(forKey: DesktopWorkspace.primaryConversationKey), primary.uuidString)
        let directory = try XCTUnwrap(files.locations.existingDirectory(for: materials))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("configuration/preferences.json").path))
        let reopened = DesktopWorkspace(settings: settings, storage: storage, provider: Provider(), files: files)
        await reopened.waitUntilLoaded()
        XCTAssertEqual(reopened.selectedID, primary)
        XCTAssertTrue(reopened.recoveryMaterialIDs.contains(materials))
    }

    func testRestoreCreatesNewOwnerAndKeepsOriginalAndFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "existing", messages: [DesktopMessage(role: .user, text: "original")])
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let result = try await service.restore(payload([original]))
        let restored = try XCTUnwrap(result.conversations.first)
        XCTAssertNotEqual(restored.id, original.id)
        XCTAssertEqual(restored.messages, original.messages)
        XCTAssertEqual(storage.memory.values.first { $0.id == original.id }, original)
        let file = try await service.files.read(conversationID: restored.id, path: "outputs/result.txt")
        XCTAssertEqual(String(data: file, encoding: .utf8), "original file")
        let originalFiles = try await service.files.list(conversationID: original.id)
        XCTAssertTrue(originalFiles.isEmpty)
    }

    func testFailedRestoreRollsBackOnlyNewRecordsAndFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "untouched", messages: [DesktopMessage(role: .assistant, text: "existing pin")])
        let storage = Storage([original])
        storage.failAtSave = 2
        let shelfURL = directory.appendingPathComponent("artifact-shelf.json")
        let shelf = DesktopArtifactShelf(fileURL: shelfURL)
        shelf.pin(messageID: original.messages[0].id, kind: .message, text: "existing pin", in: original.id)
        let service = coordinator(storage, directory: directory, artifactShelf: shelf)
        let existingMemory = try service.knowledge.saveMemory(DesktopMemoryRecord(content: "keep this memory"))
        var incoming = DesktopMemoryRecord(content: "must roll back")
        incoming.id = existingMemory.id
        let copyOne = DesktopConversation(title: "copy one", messages: [DesktopMessage(role: .assistant, text: "copy one pin")])
        let copyTwo = DesktopConversation(title: "copy two", messages: [DesktopMessage(role: .assistant, text: "copy two pin")])
        var value = try payload([copyOne, copyTwo])
        value.memories = [incoming]
        value.conversations[0].pins = [.init(messageID: copyOne.messages[0].id, kind: .message, text: "copy one pin")]
        value.conversations[1].pins = [.init(messageID: copyTwo.messages[0].id, kind: .message, text: "copy two pin")]
        do {
            _ = try await service.restore(value)
            XCTFail("Second write must fail")
        } catch {}
        XCTAssertEqual(storage.memory.values, [original])
        XCTAssertEqual(service.knowledge.memories, [existingMemory])
        let allocated = try XCTUnwrap(storage.memoryMappings.first?[incoming.id])
        let later = try service.knowledge.saveMemory(DesktopMemoryRecord(content: "new memory after rollback"))
        XCTAssertGreaterThan(later.id, allocated)
        let fileRoot = directory.appendingPathComponent("files")
        let owners = FileManager.default.fileExists(atPath: fileRoot.path) ? try FileManager.default.contentsOfDirectory(atPath: fileRoot.path) : []
        XCTAssertTrue(owners.isEmpty)
        let reopenedShelf = DesktopArtifactShelf(fileURL: shelfURL)
        XCTAssertEqual(reopenedShelf.pinsByConversation.count, 1)
        XCTAssertEqual(reopenedShelf.pins(for: original.id).map(\.text), ["existing pin"])
    }

    func testRestoreRollsBackWhenArtifactShelfPersistenceFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let blockedParent = directory.appendingPathComponent("blocked-shelf")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: blockedParent)
        let shelf = DesktopArtifactShelf(fileURL: blockedParent.appendingPathComponent("artifact-shelf.json"))
        let original = DesktopConversation(title: "untouched", messages: [DesktopMessage(role: .assistant, text: "pinned")])
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory, artifactShelf: shelf)
        var value = try payload([original])
        value.conversations[0].pins = [.init(messageID: original.messages[0].id, kind: .message, text: "pinned")]

        do {
            _ = try await service.restore(value)
            XCTFail("Shelf persistence failure must fail restore")
        } catch {}

        XCTAssertEqual(storage.memory.values, [original])
        XCTAssertTrue(shelf.pinsByConversation.isEmpty)
        let fileRoot = directory.appendingPathComponent("files")
        let owners = FileManager.default.fileExists(atPath: fileRoot.path)
            ? try FileManager.default.contentsOfDirectory(atPath: fileRoot.path) : []
        XCTAssertTrue(owners.isEmpty)
    }

    func testRestoreReportsShelfCleanupFailureAfterLaterRestoreFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shelfDirectory = directory.appendingPathComponent("shelf", isDirectory: true)
        try FileManager.default.createDirectory(at: shelfDirectory, withIntermediateDirectories: true)
        let shelfURL = shelfDirectory.appendingPathComponent("artifact-shelf.json")
        let shelf = DesktopArtifactShelf(fileURL: shelfURL)
        let original = DesktopConversation(title: "untouched")
        let first = DesktopConversation(title: "copy one", messages: [DesktopMessage(role: .assistant, text: "one")])
        let second = DesktopConversation(title: "copy two", messages: [DesktopMessage(role: .assistant, text: "two")])
        let storage = Storage([original])
        storage.failAtSave = 2
        let service = coordinator(storage, directory: directory, artifactShelf: shelf)
        var value = try payload([first, second])
        value.conversations[0].pins = [.init(messageID: first.messages[0].id, kind: .message, text: "one")]
        value.conversations[1].pins = [.init(messageID: second.messages[0].id, kind: .message, text: "two")]
        storage.beforeSaveFailure = {
            try? FileManager.default.removeItem(at: shelfURL)
            try? FileManager.default.removeItem(at: shelfDirectory)
            try? Data("blocked".utf8).write(to: shelfDirectory)
        }

        do {
            _ = try await service.restore(value)
            XCTFail("Second conversation failure must fail restore")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("部分本次副本清理失败"))
        }

        XCTAssertEqual(storage.memory.values, [original])
        XCTAssertTrue(shelf.pinsByConversation.isEmpty)
    }

    func testFreshUnconfiguredProviderIsPreservedAsMaterialAndDoesNotBreakRestore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "original")
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let snapshot = try await service.snapshot(current: [original])
        XCTAssertTrue(snapshot.providers.isEmpty)
        XCTAssertEqual(snapshot.unconfiguredProviders.count, 1)
        let result = try await service.restore(snapshot)
        XCTAssertEqual(result.providerCount, 0)
        let owner = try XCTUnwrap(result.knowledgeConversationID)
        let raw = try await service.files.read(conversationID: owner, path: "configuration/unconfigured-providers.json")
        let templates = try JSONDecoder().decode([DesktopProviderConfiguration].self, from: raw)
        XCTAssertEqual(templates.first?.modelID, "")
        XCTAssertEqual(service.settings.providers.count, 1)
    }

    func testInvalidInsightRecordIsRejectedBeforeAnyWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "untouched")
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        var value = try payload([DesktopConversation()])
        value.conversations[0].insights = Data("corrupt".utf8)
        do { _ = try await service.restore(value); XCTFail("Invalid insights") } catch {}
        XCTAssertEqual(storage.saves, 0)
        XCTAssertEqual(storage.memory.values, [original])
    }

    func testCancellationAfterFirstDurableWriteRollsBackNewOwner() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "untouched")
        let storage = Storage([original])
        storage.holdFirstSave = true
        let service = coordinator(storage, directory: directory)
        let value = try payload([DesktopConversation(title: "copy one"), DesktopConversation(title: "copy two")])
        let task = Task { try await service.restore(value) }
        while storage.saveGate == nil { await Task.yield() }
        task.cancel()
        storage.saveGate?.resume()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(storage.memory.values, [original])
        let root = directory.appendingPathComponent("files")
        let owners = FileManager.default.fileExists(atPath: root.path) ? try FileManager.default.contentsOfDirectory(atPath: root.path) : []
        XCTAssertTrue(owners.isEmpty)
    }

    func testSnapshotAndRestoreKeepActualInsightRecordWithCopiedConversation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "known", messages: [DesktopMessage(role: .user, text: "question")])
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let provider = Provider()
        let config = DesktopProviderConfiguration(name: "test", kind: .openAI, baseURL: "http://localhost/v1", modelID: "test")
        service.insights.generate(.recap, conversation: original, configuration: config, apiKey: "", provider: provider, isCurrent: { _ in true })
        while provider.run == nil { await Task.yield() }
        provider.run?.yield(.snapshot(text: "saved recap", reasoning: ""))
        provider.run?.yield(.complete)
        await service.insights.waitUntilIdle(original.id)
        let value = try await service.snapshot(current: [original])
        XCTAssertNotNil(value.conversations.first?.insights)
        let result = try await service.restore(value)
        let restored = try XCTUnwrap(result.conversations.first { $0.title == original.title })
        XCTAssertEqual(service.insights.value(.recap, for: restored)?.text, "saved recap")
        XCTAssertEqual(service.insights.value(.recap, for: original)?.text, "saved recap")
    }

    func testRestoringSyncedUidTwiceReusesCitationTargetAndRollsBackOnlyNewRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "source")
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        var shared = DesktopMemoryRecord(content: "共享偏好")
        shared.id = 7
        shared.uid = UUID().uuidString.lowercased()
        shared.syncedRev = 3
        var value = try payload([original])
        value.memories = [shared]
        _ = try await service.restore(value)
        let existing = try XCTUnwrap(service.knowledge.memories.first)
        let replay = try await service.restore(value)
        XCTAssertEqual(replay.memoryCount, 0)
        XCTAssertEqual(storage.memoryMappings.last, [7: existing.id])
        var topic = DesktopMemoryRecord(content: "新主题", kind: .topic)
        topic.id = 8
        topic.memberIds = [7]
        value.memories.append(topic)
        storage.failAtSave = storage.saves + 1
        do {
            _ = try await service.restore(value)
            XCTFail("Expected restore to fail")
        } catch {}
        XCTAssertEqual(service.knowledge.memories, [existing])
        XCTAssertEqual(storage.memoryMappings.last?[7], existing.id)
        XCTAssertNotEqual(storage.memoryMappings.last?[8], existing.id)
    }

    func testRestoredMemoryIDsAndSourcesUseCopiedConversationNamespace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "original", messages: [DesktopMessage(role: .user, text: "source")])
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let existing = try service.knowledge.saveMemory(DesktopMemoryRecord(content: "existing memory"))
        var incoming = DesktopMemoryRecord(content: "restored memory")
        incoming.id = existing.id
        incoming.sourceConversationId = original.id.uuidString
        incoming.sourceMessageIds = original.messages.map { $0.id.uuidString }
        var value = try payload([original])
        value.memories = [incoming]
        let result = try await service.restore(value)
        let copy = try XCTUnwrap(result.conversations.first)
        let memory = try XCTUnwrap(service.knowledge.memories.first { $0.content == incoming.content })
        XCTAssertNotEqual(memory.id, existing.id)
        XCTAssertEqual(UUID(uuidString: memory.sourceConversationId ?? ""), copy.id)
        XCTAssertEqual(memory.sourceMessageIds, incoming.sourceMessageIds)
        XCTAssertEqual(storage.memoryMappings, [[incoming.id: memory.id]])
        XCTAssertEqual(service.knowledge.memories.first { $0.id == existing.id }, existing)
    }

    func testCancelledRestoreDoesNotWriteAnything() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "untouched")
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let value = try payload([DesktopConversation()])
        let task = Task { try await service.restore(value) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(storage.saves, 0)
        XCTAssertEqual(storage.memory.values, [original])
    }

    func testCompactionNeverOverwritesOriginalTranscriptInStorageExportOrBackupAndStripsCredentials() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = DesktopConversation(title: "长对话保留验证", messages: [
            DesktopMessage(role: .user, text: "第一轮原始问题：如何设计网关协议？"),
            DesktopMessage(role: .assistant, text: "第一轮原始回答：使用 SPKI 指纹固定与一次性配对票据。"),
            DesktopMessage(role: .user, text: "第二轮原始问题：高风险审批如何约束？"),
            DesktopMessage(role: .assistant, text: "第二轮原始回答：手机端仅允许拒绝，返回 403 阻止批准。"),
            DesktopMessage(role: .user, text: "第三轮原始问题：数据保留有什么要求？"),
            DesktopMessage(role: .assistant, text: "第三轮原始回答：压缩摘要只作为请求投影，不覆盖原消息。")
        ])
        let storage = Storage([original])
        let service = coordinator(storage, directory: directory)
        let provider = Provider()
        let config = DesktopProviderConfiguration(name: "OpenAI", kind: .openAI, baseURL: "https://api.openai.com/v1", modelID: "gpt-4.1")
        try service.settings.saveProvider(config, apiKey: "sk-live-secret-do-not-backup-999")

        // Generate compaction checkpoint covering earlier turns
        service.insights.generate(.compact, conversation: original, configuration: config, apiKey: "sk-live-secret-do-not-backup-999", provider: provider, isCurrent: { _ in true })
        while provider.run == nil { await Task.yield() }
        provider.run?.yield(.snapshot(text: "【压缩摘要】已讨论网关配对与高风险审批。", reasoning: ""))
        provider.run?.yield(.complete)
        await service.insights.waitUntilIdle(original.id)

        // 1. Request projection uses compaction summary, but original conversation messages remain intact
        let projected = service.insights.prepare(messages: original.messages, conversationID: original.id)
        XCTAssertTrue(projected.first?.text.contains("【压缩摘要】") == true)
        XCTAssertLessThan(projected.count, original.messages.count)
        XCTAssertEqual(original.messages.count, 6)
        XCTAssertEqual(storage.memory.values.first?.messages.map(\.text), original.messages.map(\.text))

        // 2. JSON, Markdown, and PDF exports all contain the full original messages
        let exportedJSON = try await storage.exportDocument(original)
        XCTAssertTrue(exportedJSON.contains("第一轮原始问题：如何设计网关协议？"))
        XCTAssertTrue(exportedJSON.contains("第二轮原始回答：手机端仅允许拒绝，返回 403 阻止批准。"))
        XCTAssertFalse(exportedJSON.contains("【压缩摘要】"))

        let exportedMarkdown = DesktopConversationExport.markdown(original)
        XCTAssertTrue(exportedMarkdown.contains("第一轮原始问题：如何设计网关协议？"))
        XCTAssertTrue(exportedMarkdown.contains("第三轮原始回答：压缩摘要只作为请求投影，不覆盖原消息。"))

        let pdfData = try DesktopConversationExport.pdfData(original)
        XCTAssertGreaterThan(pdfData.count, 500)
        XCTAssertEqual(String(decoding: pdfData.prefix(5), as: UTF8.self), "%PDF-")

        // 3. Backup archive preserves full original transcript + compaction checkpoint, while stripping API keys
        let snapshot = try await service.snapshot(current: [original])
        let plainArchive = try DesktopBackup.encode(snapshot, password: nil)
        let plainString = String(decoding: plainArchive, as: UTF8.self)
        let payloadString = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        XCTAssertFalse(plainString.contains("sk-live-secret-do-not-backup-999"), "API key must never be serialized into backup envelope")
        XCTAssertFalse(payloadString.contains("sk-live-secret-do-not-backup-999"), "API key must never be serialized into backup payload")
        XCTAssertTrue(payloadString.contains("第一轮原始问题：如何设计网关协议？"))
        let decodedPayload = try DesktopBackup.decode(plainArchive, password: nil)
        XCTAssertTrue(decodedPayload.conversations.first?.document.contains("第一轮原始问题：如何设计网关协议？") == true)

        let restoredResult = try await service.restore(snapshot)
        let restored = try XCTUnwrap(restoredResult.conversations.first { $0.title == original.title })
        XCTAssertEqual(restored.messages.map(\.text), original.messages.map(\.text))
        XCTAssertEqual(service.insights.value(.compact, for: restored)?.text, "【压缩摘要】已讨论网关配对与高风险审批。")
        XCTAssertTrue(restoredResult.message.contains("配置不含密钥"))
    }

    func testDeleteConversationCleansUpStorageInsightsPinsAndManagedFilesWhilePreservingExternalFolder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let externalFolder = FileManager.default.temporaryDirectory.appendingPathComponent("amber-ext-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: externalFolder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: externalFolder)
        }
        let externalFile = externalFolder.appendingPathComponent("user-important.txt")
        try Data("do not delete user file".utf8).write(to: externalFile)

        let managedConv = DesktopConversation(title: "受管会话", messages: [DesktopMessage(role: .assistant, text: "产物内容")])
        let externalConv = DesktopConversation(title: "外部目录会话", messages: [DesktopMessage(role: .user, text: "读取外部项目")])
        let storage = Storage([managedConv, externalConv])
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: "amber.delete.\(UUID().uuidString)")!, credentials: DesktopMemoryCredentials())
        let files = DesktopWorkspaceFiles(
            directory: directory.appendingPathComponent("workspaces", isDirectory: true),
            locationsFile: directory.appendingPathComponent("locations.json")
        )
        let insights = DesktopConversationInsights(directory: directory.appendingPathComponent("insights", isDirectory: true))
        let shelf = DesktopArtifactShelf(fileURL: directory.appendingPathComponent("shelf.json"))
        let provider = Provider()

        let workspace = DesktopWorkspace(
            settings: settings, storage: storage, provider: provider,
            initialConversations: [managedConv, externalConv],
            insights: insights, files: files, artifactShelf: shelf
        )

        // Populate associated data for managedConv
        _ = try await files.write(conversationID: managedConv.id, path: "notes/draft.md", data: Data("managed file".utf8))
        shelf.pin(messageID: managedConv.messages[0].id, kind: .message, text: "产物内容", in: managedConv.id)
        let config = DesktopProviderConfiguration(name: "test", kind: .openAI, baseURL: "http://localhost/v1", modelID: "test")
        insights.generate(.recap, conversation: managedConv, configuration: config, apiKey: "", provider: provider, isCurrent: { _ in true })
        while provider.run == nil { await Task.yield() }
        provider.run?.yield(.snapshot(text: "recap text", reasoning: ""))
        provider.run?.yield(.complete)
        await insights.waitUntilIdle(managedConv.id)
        XCTAssertNotNil(insights.value(.recap, for: managedConv))
        XCTAssertEqual(shelf.pins(for: managedConv.id).count, 1)

        // Bind externalFolder to externalConv
        workspace.select(externalConv.id)
        workspace.openWorkspaceFolder(externalFolder)
        XCTAssertTrue(files.isExternal(externalConv.id))

        // Delete managedConv and flush
        workspace.delete(managedConv.id)
        _ = await workspace.flush()
        XCTAssertFalse(storage.memory.values.contains { $0.id == managedConv.id })
        XCTAssertNil(insights.value(.recap, for: managedConv))
        XCTAssertTrue(shelf.pins(for: managedConv.id).isEmpty)
        do {
            _ = try await files.list(conversationID: managedConv.id)
            XCTFail("Deleted conversation workspace should no longer be accessible")
        } catch {}

        // Delete externalConv and verify external user folder is untouched
        workspace.delete(externalConv.id)
        _ = await workspace.flush()
        XCTAssertFalse(storage.memory.values.contains { $0.id == externalConv.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalFile.path), "external user folder file must never be deleted")
        XCTAssertEqual(try String(contentsOf: externalFile, encoding: .utf8), "do not delete user file")
    }

    func testManagedBackupIncludesDeepAndBuildFilesBeyondBrowserLimitAndSkipsLinks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = DesktopConversation(title: "files")
        let service = coordinator(Storage([original]), directory: dir)
        let root = try await service.files.commandDirectory(conversationID: original.id)
        for number in 0...DesktopWorkspaceFiles.listingLimit {
            try Data().write(to: root.appendingPathComponent("\(number).txt"))
        }
        let deep = "dist/a/b/c/d/e/f/g/h/i/result.txt"
        _ = try await service.files.write(conversationID: original.id, path: deep, data: Data("delivered".utf8))
        try Data().write(to: root.appendingPathComponent(".amber-import-" + UUID().uuidString))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shortcut"), withDestinationURL: root)
        let listing = try await service.files.listing(conversationID: original.id)
        XCTAssertTrue(listing.truncated)
        let backup = try await service.snapshot(current: [original])
        let entries = try XCTUnwrap(backup.conversations.first?.files)
        XCTAssertEqual(entries.count, 2_002)
        XCTAssertTrue(entries.contains { $0.path == "2000.txt" })
        XCTAssertEqual(entries.first { $0.path == deep }?.data, Data("delivered".utf8))
        XCTAssertFalse(entries.contains { $0.path.hasPrefix("shortcut") || $0.path.hasPrefix(".amber-import-") })
    }

}

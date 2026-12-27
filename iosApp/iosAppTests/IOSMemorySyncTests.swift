import Foundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSMemorySyncTests: XCTestCase {
    private func makeIsolatedContext(
        initialData: Data? = nil,
        asyncDebouncedWrites: Bool = false,
        transport: @escaping @Sendable (URLRequest, Bool) async throws -> (Data, URLResponse)
    ) throws -> (IOSMemoryPersistence, MacGatewayStore, URL, UserDefaults, [MemoryRecord]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSMemorySyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("memories.json")
        if let initialData {
            try initialData.write(to: fileURL)
        }

        let originalRecords = IosMemoryFactory.shared.snapshotRecords()
        IosMemoryFactory.shared.replaceAll(records: [])

        let persistence = IOSMemoryPersistence(fileURL: fileURL, asyncDebouncedWrites: asyncDebouncedWrites)
        persistence.load()

        let suite = "IOSMemorySyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud, loadToken: { _ in nil }, deleteToken: { _ in })
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "fp",
            token: "tok-test",
            transport: transport
        )
        store.configureForTesting(
            connection: MacGatewayConnection(
                gatewayId: "gw-ios-test",
                name: "Cloud",
                addrs: ["127.0.0.1"],
                port: 47821,
                fingerprint: "fp",
                deviceId: "iphone-1"
            ),
            client: client
        )
        return (persistence, store, root, defaults, originalRecords)
    }

    nonisolated private static func httpResponse(url: URL, status: Int, body: Data) -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }

    func testFullMemoryStartsAtZeroAndKeepsScopedOriginsAcrossReload() async throws {
        let (persistence, store, root, defaults, original) = try makeIsolatedContext { request, _ in
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.query?.contains("since=0") == true)
            let page = IOSCloudMemoryChangesResponse(items: [
                .init(uid: "remote", rev: 1, scope: "core", kind: "user", content: "偏好绿茶",
                      originDeviceId: "mac", originDeviceName: "Mac"),
                .init(uid: "bot", rev: 2, scope: "long_term", kind: "note", content: "独立项目",
                      originDeviceId: "android", originDeviceName: "Xiaomi 18", agentId: "bot:x"),
                .init(uid: "removed", rev: 3, scope: "core", kind: "user", content: "", deleted: true)
            ], nextRev: 3, hasMore: false)
            return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: original)
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertFalse(store.cloudChatSyncEnabled)
        XCTAssertFalse(store.cloudFullMemorySyncEnabled)
        let coordinator = IOSCloudMemorySyncCoordinator.forStore(store)
        coordinator.setMemoryCursor(2, defaults: defaults, gatewayId: "gw-ios-test")
        coordinator.setMemorySyncEnabled(false, defaults: defaults, gatewayId: "gw-ios-test")
        defaults.set(true, forKey: store.syncPreference("cloudFullMemorySyncEnabled"))
        await store.syncCloudMemoryIfNeeded(trigger: .toggleEnabled, observedRev: nil, persistence: persistence)
        XCTAssertEqual(store.cloudMemoryCursor(), 3)
        persistence.load()
        XCTAssertEqual(persistence.records.map(\.syncAgentId), ["global", "bot:x"])
        XCTAssertEqual(persistence.records.last?.originDeviceName, "Xiaomi 18")
        XCTAssertTrue(persistence.tombstones.contains { $0.uid == "removed" && !$0.dirty })
        let prompt = ChatMemoryContextBuilder.staticCoreMemoryResult(records: persistence.records, runtime: nil).prompt
        XCTAssertTrue(prompt?.contains("[来自 Mac 分身] 偏好绿茶") == true)
        XCTAssertTrue(prompt?.contains("以本机最新事实为准") == true)
        XCTAssertTrue(persistence.dirtySyncRecords().isEmpty)
        XCTAssertFalse(store.cloudChatSyncEnabled)
        try persistence.applyRemoteSyncChanges([
            .init(uid: "bot", rev: 1, scope: "long_term", kind: "note", content: "", deleted: true, agentId: "bot:x"),
            .init(uid: "bot", rev: 4, scope: "core", kind: "note", content: "", deleted: true),
            .init(uid: "local", rev: 5, scope: "core", kind: "user", content: "手机本地",
                  originDeviceId: "iphone-1", originDeviceName: "iPhone")
        ])
        XCTAssertTrue(persistence.records.contains { $0.isBotMemory && $0.content == "独立项目" })
        XCTAssertNil(persistence.records.last?.remoteName(currentDeviceId: nil))
    }

    func testChatBotRetirementAndTerminalPayload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("bots.json")
        let bots = SpecialistBotStore(storageURL: file)
        let bot = try bots.create(name: "专职", instructions: "测试")
        XCTAssertFalse(bots.canSyncPrimary(bot.conversationId))
        try bots.delete(id: bot.id)
        let reopened = SpecialistBotStore(storageURL: file)
        XCTAssertFalse(reopened.canSyncPrimary(bot.conversationId))
        XCTAssertNil(try reopened.syncedBot(id: bot.id))

        let instant = KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: 0)
        let tool = UIMessagePart.Tool(toolCallId: "x", toolName: "terminal_execute", input: "private",
            output: [UIMessagePart.Text(text: "secret", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let message = UIMessage(id: KotlinUuid.companion.random(), role: .assistant,
            parts: [UIMessagePart.Text(text: "过程", metadata: nil), tool,
                    UIMessagePart.Reasoning(reasoning: "hidden", createdAt: instant, finishedAt: instant, metadata: nil),
                    UIMessagePart.Text(text: "最终答案", metadata: nil),
                    UIMessagePart.Image(url: "data:image/png;base64,private", metadata: nil)],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil)
        let payload = try XCTUnwrap(IOSChatSync.upload(message, botId: "x"))
        XCTAssertEqual(payload.conversationKey, "bot:x")
        XCTAssertEqual(payload.text, "最终答案")
        XCTAssertEqual(payload.attachmentPlaceholders, ["[图片 · 仅存于 iPhone]"])
    }

    func testSyncedKeepaliveSkipsOnlyAssistantWaitingText() throws {
        let wait = ChatAsyncTaskSlot.keepaliveDefaultText
        func incoming(_ role: String, attachments: [String] = []) throws -> UIMessage? {
            let row = IOSChatSyncMessage(clientMessageId: "old", conversationKey: "primary", botId: nil,
                role: role, text: wait, attachmentPlaceholders: attachments, createdAtMs: 1000, originDeviceId: "peer")
            return try IOSChatSync.incoming(row, deviceId: "local")
        }
        XCTAssertNil(try incoming("assistant"))
        XCTAssertEqual(try incoming("user")?.toText(), wait)
        XCTAssertEqual(try incoming("assistant", attachments: ["[图片]"])?.toText(), "[图片]")
        let message = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Text(text: wait, metadata: nil),
            UIMessagePart.Image(url: "data:image/png;base64,AA==", metadata: nil)
        ])
        let payload = try XCTUnwrap(IOSChatSync.upload(message, botId: nil, terminal: true))
        XCTAssertTrue(payload.text.isEmpty)
        XCTAssertEqual(payload.attachmentPlaceholders.count, 1)
    }

    func testChatBackfillAndReplayedPageAreTextOnlyAndIdempotent() async throws {
        actor Requests {
            var uploads: [Data] = []
            func add(_ data: Data) { uploads.append(data) }
        }
        let calls = Requests()
        let local = UIMessage.companion.user(prompt: "问题\n\n[文件上下文]\n来源文件：private\n内容：secret\n[/文件上下文]")
        let localId = local.id.toHexDashString()
        let rejected = UIMessage.companion.user(prompt: "单条拒收")
        let rejectedId = rejected.id.toHexDashString()
        let replyTime = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        let (persistence, gateway, root, defaults, original) = try makeIsolatedContext { request, _ in
            let url = try XCTUnwrap(request.url)
            let json: String
            if request.httpMethod == "POST" {
                await calls.add(try XCTUnwrap(request.httpBody))
                json = #"{"results":[{"clientMessageId":"\#(localId)","seq":1,"status":"accepted"},{"clientMessageId":"\#(rejectedId)","seq":0,"status":"rejected"}]}"#
            } else {
                json = #"{"items":[{"seq":2,"originDeviceId":"mac","originDeviceName":"Mac","clientMessageId":"m","conversationKey":"primary","role":"assistant","text":"回复","attachmentPlaceholders":["[图片 · 仅存于 Mac]"],"createdAtMs":\#(replyTime)}],"nextSeq":2,"latestSeq":2,"hasMore":false}"#
            }
            return Self.httpResponse(url: url, status: 200, body: Data(json.utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: original)
            try? FileManager.default.removeItem(at: root)
        }
        let store = IOSConversationStore(baseDirectory: root.appendingPathComponent("chats"))
        await store.bootstrap()
        let partial = UIMessage.companion.assistant(prompt: "未完成")
        await store.saveCurrent(messages: [local, rejected, partial])
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        model.conversationStore = store
        model.reloadFromStore()
        gateway.bindChatSync(model: model, store: store)
        defaults.set(true, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        await gateway.chatSync.sync(gateway)
        await gateway.chatSync.sync(gateway)
        let uploads = await calls.uploads
        XCTAssertEqual(uploads.count, 1)
        let body = String(decoding: try XCTUnwrap(uploads.first), as: UTF8.self)
        XCTAssertTrue(body.contains("[文件 · 仅存于 iPhone]"))
        XCTAssertFalse(body.contains("secret"))
        XCTAssertFalse(body.contains("未完成"))
        XCTAssertEqual(store.currentMessages.count, 4)
        XCTAssertTrue(gateway.notice?.text.contains("拒收") == true)
        XCTAssertEqual(store.currentMessages.prefix(3).map(\.id), [local.id, rejected.id, partial.id])
        let incoming = try XCTUnwrap(model.messages.last)
        XCTAssertTrue(IOSChatSync.contextMessage(incoming).toText().hasPrefix("[来自 Mac] "))
        XCTAssertFalse(incoming.toText().contains("[来自 Mac]"))
        XCTAssertNil(IOSChatSync.upload(incoming, botId: nil))
        gateway.setChatSync(false)
        XCTAssertFalse(gateway.cloudFullMemorySyncEnabled)
        XCTAssertEqual(store.currentMessages.count, 4)
        XCTAssertTrue(persistence.records.isEmpty)
    }

    func testInitialWindowDefersBusyRunAndMergesWithoutBreakingToolContinuation() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let (_, gateway, root, defaults, original) = try makeIsolatedContext { request, _ in
            let url = try XCTUnwrap(request.url)
            let probe = url.query == "afterSeq=0&limit=1"
            XCTAssertTrue(probe || url.query == "afterSeq=301&limit=200")
            let data = probe ? #"{"items":[],"nextSeq":1,"latestSeq":501,"hasMore":true}"# :
                #"{"items":[{"seq":302,"originDeviceId":"mac","originDeviceName":"Mac","clientMessageId":"a","conversationKey":"primary","role":"user","text":"旧","attachmentPlaceholders":[],"createdAtMs":1},{"seq":501,"originDeviceId":"mac","originDeviceName":"Mac","clientMessageId":"b","conversationKey":"primary","role":"user","text":"远端","attachmentPlaceholders":[],"createdAtMs":\#(now - 1000)}],"nextSeq":501,"latestSeq":501,"hasMore":false}"#
            return Self.httpResponse(url: url, status: 200, body: Data(data.utf8))
        }
        defer {
            gateway.chatSync.stop()
            IosMemoryFactory.shared.replaceAll(records: original)
            try? FileManager.default.removeItem(at: root)
        }
        let store = IOSConversationStore(baseDirectory: root.appendingPathComponent("history"))
        await store.bootstrap()
        let id = try XCTUnwrap(store.currentConversation?.id)
        let tool = UIMessagePart.Tool(toolCallId: "tool", toolName: "terminal_execute", input: "{}",
            output: [UIMessagePart.Text(text: "raw", metadata: nil)], approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil, metadata: nil)
        let call = UIMessage(id: KotlinUuid.companion.random(), role: .assistant, parts: [tool], annotations: [],
            createdAt: chatLocalDateTime(Date().addingTimeInterval(-3)), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil)
        let answer = UIMessage.companion.assistant(prompt: "工具续答")
        let last = UIMessage.companion.user(prompt: "本机")
        await store.saveCurrent(messages: [call, answer, last])
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        model.conversationStore = store
        model.reloadFromStore()
        gateway.bindChatSync(model: model, store: store)
        defaults.set(true, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        defaults.set(true, forKey: gateway.syncPreference("chat.backfilled"))
        model.currentRun.state.isLoading = true
        await gateway.chatSync.sync(gateway)
        XCTAssertNil(defaults.object(forKey: gateway.syncPreference("chat.cursor")))
        XCTAssertEqual(gateway.chatSync.waitingForIdle, id)
        XCTAssertEqual(store.currentMessages.count, 3)
        model.currentRun.state.isLoading = false
        model.currentRun.state.pendingAssistantRegeneration = PendingAssistantRegeneration(conversationId: id,
            targetNodeId: KotlinUuid.companion.random(), selectedMessageId: answer.id, precedingUserId: last.id, originalTail: [answer])
        await gateway.chatSync.sync(gateway)
        XCTAssertNil(defaults.object(forKey: gateway.syncPreference("chat.cursor")))
        model.currentRun.state.pendingAssistantRegeneration = nil
        model.notifyConversationMayBeIdleForReturnResult(id)
        for _ in 0..<100 where defaults.integer(forKey: gateway.syncPreference("chat.cursor")) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(defaults.integer(forKey: gateway.syncPreference("chat.cursor")), 501)
        XCTAssertEqual(model.messages.map(\.id), store.currentMessages.map(\.id))
        XCTAssertEqual(model.messages.count, 4)
        let remote = try XCTUnwrap(model.messages.first(where: IOSChatSync.isRemote))
        XCTAssertEqual(model.messages.map(\.id), [call.id, answer.id, remote.id, last.id])
        let prefixed = IOSChatSync.contextMessage(remote)
        XCTAssertEqual(ChatRuntimeContextBuilder.realUserText(of: prefixed), "[来自 Mac] 远端")
        XCTAssertTrue(IOSChatSync.isRemote(prefixed))
    }

    func testEditedUserImageAndMultipleTerminalBubblesUsePendingIDs() async throws {
        let (_, gateway, root, defaults, original) = try makeIsolatedContext { _, _ in throw URLError(.notConnectedToInternet) }
        defer {
            gateway.chatSync.stop()
            IosMemoryFactory.shared.replaceAll(records: original)
            try? FileManager.default.removeItem(at: root)
        }
        let store = IOSConversationStore(baseDirectory: root.appendingPathComponent("edited"))
        await store.bootstrap()
        let id = try XCTUnwrap(store.currentConversation?.id)
        let local = UIMessage.companion.user(prompt: "original")
        await store.saveCurrent(messages: [local])
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        model.conversationStore = store
        gateway.bindChatSync(model: model, store: store)
        defaults.set(true, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        let edited = UIMessage.companion.user(prompt: "编辑\u{0} Bearer abcdefghijklmnop")
        let saved = await store.appendVariantAndTruncateAfter(messageIndex: 0, message: edited, conversationId: id)
        XCTAssertTrue(saved)
        let redacted = try XCTUnwrap(IOSChatSync.upload(edited, botId: nil))
        XCTAssertFalse(redacted.text.contains("\0"))
        XCTAssertFalse(redacted.text.contains("abcdefghijklmnop"))
        let image = UIMessagePart.Tool(toolCallId: "im", toolName: "generate_image", input: "{}",
            output: [UIMessagePart.Image(url: "data:image/png;base64,secret", metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let generated = UIMessage(id: KotlinUuid.companion.random(), role: .assistant, parts: [image], annotations: [],
            createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(), modelId: nil, usage: nil, translation: nil)
        let payload = try XCTUnwrap(IOSChatSync.upload(generated, botId: nil))
        XCTAssertEqual(payload.attachmentPlaceholders, ["[图片 · 仅存于 iPhone]"])
        XCTAssertTrue(payload.text.isEmpty)
        let reply = UIMessage.companion.assistant(prompt: "第二段")
        let old = UIMessage.companion.assistant(prompt: "基线")
        gateway.chatSync.enqueueCompleted([old, generated, reply, ChatGenerationSupport.outputLimitNotice()],
            excluding: [old.id.toHexDashString()], in: id, gateway: gateway)
        let pending = try XCTUnwrap(defaults.dictionary(forKey: gateway.syncPreference("chat.pending")))
        XCTAssertEqual(Set(pending.keys), Set([edited, generated, reply].map { $0.id.toHexDashString() }))
    }

    func testForgetClearsPairingAndKeepsIndependentMemoryCursors() throws {
        let (persistence, gateway, root, defaults, original) = try makeIsolatedContext { _, _ in throw URLError(.badURL) }
        let previousID = IOSMemoryPersistence.shared.localSyncDeviceId
        defer {
            IOSMemoryPersistence.shared.localSyncDeviceId = previousID
            IosMemoryFactory.shared.replaceAll(records: original)
            try? FileManager.default.removeItem(at: root)
        }
        let id = try XCTUnwrap(gateway.connection?.gatewayId)
        let coordinator = IOSCloudMemorySyncCoordinator.forStore(gateway)
        coordinator.bindPersistence(persistence, store: gateway)
        coordinator.setMemoryCursor(19, defaults: defaults, gatewayId: id)
        let fullKey = gateway.syncPreference("cloudFullMemorySyncEnabled")
        let chatKey = gateway.syncPreference("cloudChatSyncEnabled")
        defaults.set(true, forKey: fullKey)
        defaults.set(true, forKey: chatKey)
        XCTAssertEqual(gateway.cloudMemoryCursor(), 0)
        coordinator.setMemoryCursor(40, defaults: defaults, gatewayId: id)
        defaults.set(false, forKey: fullKey)
        XCTAssertEqual(gateway.cloudMemoryCursor(), 19)
        defaults.set(true, forKey: fullKey)
        XCTAssertEqual(gateway.cloudMemoryCursor(), 40)
        persistence.localSyncDeviceId = "iphone-1"
        IOSMemoryPersistence.shared.localSyncDeviceId = "iphone-1"
        XCTAssertTrue(gateway.forgetIfRevoked(MacGatewayError.unauthorized, for: gateway.client))
        XCTAssertNil(gateway.connection)
        XCTAssertNil(persistence.localSyncDeviceId)
        XCTAssertNil(IOSMemoryPersistence.shared.localSyncDeviceId)
        XCTAssertFalse(defaults.bool(forKey: fullKey))
        XCTAssertFalse(defaults.bool(forKey: chatKey))
        XCTAssertFalse(coordinator.isMemorySyncEnabled(defaults: defaults, gatewayId: id))
    }

    func testLegacyMigrationPushAndPullRespectsI2NoLoopAndFilters() async throws {
        let legacyJSON = """
        [
          {"id":1,"content":"喜欢美式咖啡","scope":"long_term","kind":"user","assistantId":"__long_term__","createdAt":100,"updatedAt":200},
          {"id":2,"content":"今天买牛奶","scope":"short_term","kind":"project","assistantId":"__short_term__","createdAt":100,"updatedAt":200}
        ]
        """

        actor Recorder {
            var pushedOps: [IOSCloudMemoryBatchOp] = []
            var changesCalls: [String] = []
            func appendOps(_ ops: [IOSCloudMemoryBatchOp]) { pushedOps.append(contentsOf: ops) }
            func appendQuery(_ q: String) { changesCalls.append(q) }
        }
        let recorder = Recorder()

        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext(initialData: Data(legacyJSON.utf8)) { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/memory/batch" {
                let req = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: request.httpBody ?? Data())
                await recorder.appendOps(req.ops)
                let results = req.ops.map {
                    IOSCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 5)
                }
                let data = try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 5))
                return Self.httpResponse(url: url, status: 200, body: data)
            }
            if request.httpMethod == "GET", path == "/v2/memory/changes" {
                await recorder.appendQuery(url.query ?? "")
                let page = IOSCloudMemoryChangesResponse(
                    items: [
                        IOSCloudSyncMemory(
                            uid: "cloud-uid-ios-1",
                            rev: 6,
                            scope: "core",
                            kind: "user",
                            content: "云端同步下来的偏好",
                            pinned: true,
                            createdAtMs: 300,
                            updatedAtMs: 400,
                            originDeviceId: "cloud"
                        )
                    ],
                    nextRev: 6,
                    hasMore: false
                )
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
            }
            return Self.httpResponse(url: url, status: 404, body: Data("{}".utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }

        // Default switch is ON.
        XCTAssertTrue(store.isCloudMemorySyncEnabled)

        var mutationNotifications = 0
        await store.syncCloudMemoryIfNeeded(trigger: .launch, observedRev: nil, persistence: persistence, nowMs: 10_000)
        // Rebind to verify fromSync does NOT fire mutation callback (I2).
        persistence.onLocalSyncableMutation = { mutationNotifications += 1 }

        // Only long_term record was pushed; short_term was filtered.
        let pushedOps = await recorder.pushedOps
        XCTAssertEqual(pushedOps.count, 1)
        XCTAssertEqual(pushedOps[0].record?.content, "喜欢美式咖啡")

        let migratedMeta = try XCTUnwrap(persistence.syncMeta(for: 1))
        XCTAssertFalse(migratedMeta.uid.isEmpty)
        XCTAssertEqual(migratedMeta.syncedRev, 5)
        XCTAssertFalse(migratedMeta.dirty)

        // Remote record applied cleanly without dirty or local callback.
        let remoteRecord = try XCTUnwrap(persistence.records.first(where: { $0.content == "云端同步下来的偏好" }))
        let remoteMeta = try XCTUnwrap(persistence.syncMeta(for: remoteRecord.id))
        XCTAssertEqual(remoteMeta.uid, "cloud-uid-ios-1")
        XCTAssertEqual(remoteMeta.syncedRev, 6)
        XCTAssertFalse(remoteMeta.dirty)
        XCTAssertEqual(store.cloudMemoryCursor(), 6)
        XCTAssertEqual(mutationNotifications, 0)
    }

    func testNextBatchRechecksPrivacyAndWithdrawalSurvivesLostAcknowledgement() async throws {
        actor Transport {
            var batches: [[IOSCloudMemoryBatchOp]] = []
            var waitingForRequest: CheckedContinuation<Void, Never>?
            var releaseRequest: CheckedContinuation<Void, Never>?

            func waitForFirstRequest() async {
                if batches.isEmpty {
                    await withCheckedContinuation { waitingForRequest = $0 }
                }
            }

            func completeFirstRequest() { releaseRequest?.resume(); releaseRequest = nil }

            func record(_ ops: [IOSCloudMemoryBatchOp]) async {
                batches.append(ops)
                if batches.count == 1 {
                    waitingForRequest?.resume()
                    waitingForRequest = nil
                    await withCheckedContinuation { releaseRequest = $0 }
                }
            }
        }
        let transport = Transport()
        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext { request, _ in
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "POST" {
                let ops = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: try XCTUnwrap(request.httpBody)).ops
                await transport.record(ops)
                let results = ops.map { IOSCloudMemoryBatchOpResult(opId: $0.opId, uid: $0.uid, status: "applied", rev: 9) }
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 9)))
            }
            return Self.httpResponse(url: url, status: 200, body: Data(#"{"items":[],"nextRev":9,"hasMore":false}"#.utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        for i in 0...50 {
            _ = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "同步记录 \(i)",
                                                 assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        }
        let isolated = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "独立助手",
                                                         assistantId: "private-assistant")
        XCTAssertTrue(persistence.persist(previousRecords: []))
        let first = try XCTUnwrap(persistence.records.first)
        let last = persistence.records[50]
        let sentUid = try XCTUnwrap(persistence.syncMeta(for: first.id)).uid
        let withheldUid = try XCTUnwrap(persistence.syncMeta(for: last.id)).uid
        let isolatedUid = try XCTUnwrap(persistence.syncMeta(for: isolated.id)).uid
        let coordinator = IOSCloudMemorySyncCoordinator.forStore(store)
        coordinator.debounceDuration = .seconds(3600)
        let task = Task { await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence) }
        await transport.waitForFirstRequest()
        // The first request reached the cloud. Its response may disappear after a switch change or process exit.
        persistence.load()
        let prior = persistence.records
        _ = IosMemoryFactory.shared.updateContent(id: first.id, content: "我的密码已更新")
        XCTAssertTrue(persistence.persist(previousRecords: prior))
        XCTAssertTrue(persistence.setLocalOnly(true, for: last.id))
        store.setCloudMemorySyncEnabled(false, persistence: persistence)
        await transport.completeFirstRequest()
        await task.value
        let initial = await transport.batches
        XCTAssertEqual(initial.count, 1)
        XCTAssertEqual(store.cloudMemoryCursor(), 0)

        persistence.load()
        coordinator.setMemorySyncEnabled(true, defaults: store.defaults, gatewayId: store.connection?.gatewayId)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        let batches = await transport.batches
        let sent = batches.flatMap { $0 }
        XCTAssertFalse(sent.contains { $0.uid == withheldUid || $0.uid == isolatedUid })
        XCTAssertFalse(sent.contains { $0.record?.content == "我的密码已更新" })
        XCTAssertTrue(sent.contains { $0.uid == sentUid && $0.op == "delete" && $0.record == nil })
        XCTAssertEqual(persistence.records.first { $0.id == first.id }?.content, "我的密码已更新")
        XCTAssertNotEqual(persistence.syncMeta(for: first.id)?.uid, sentUid)
    }

    func testPullKeepsPendingEditAndFiltersPrivateCloudRecords() throws {
        let (persistence, _, root, _, originalRecords) = try makeIsolatedContext { _, _ in throw URLError(.badURL) }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        var remote = IOSCloudSyncMemory(uid: "shared", rev: 4, scope: "long_term", kind: "note", content: "共享旧版")
        try persistence.applyRemoteSyncChanges([remote])
        let record = try XCTUnwrap(persistence.records.first)
        let before = persistence.records
        _ = IosMemoryFactory.shared.updateContent(id: record.id, content: "编辑后的新版")
        XCTAssertTrue(persistence.persist(previousRecords: before))
        remote.rev = 5
        try persistence.applyRemoteSyncChanges([
            remote, IOSCloudSyncMemory(uid: "private", rev: 6, scope: "core", kind: "note", content: "我的密码已更换"),
            IOSCloudSyncMemory(uid: "short", rev: 7, scope: "short_term", kind: "note", content: "短期条目")
        ])
        XCTAssertEqual(persistence.records.map(\.content), ["编辑后的新版"])
        XCTAssertEqual(persistence.dirtySyncRecords().first?.baseRev, 4)
        try persistence.markUnsyncedRecordsDirtyAfterReset(knownCloudUids: [])
        XCTAssertEqual(persistence.dirtySyncRecords().first?.baseRev, 4)
    }

    func testFailedPageWriteKeepsCursorForRetry() async throws {
        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext(asyncDebouncedWrites: true) { request, _ in
            let item = IOSCloudSyncMemory(uid: "disk-test", rev: 12, scope: "core", kind: "note", content: "磁盘恢复后可读")
            let page = IOSCloudMemoryChangesResponse(items: [item], nextRev: 12, hasMore: false)
            return Self.httpResponse(url: try XCTUnwrap(request.url), status: 200, body: try JSONEncoder().encode(page))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("memories.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        XCTAssertEqual(store.cloudMemoryCursor(), 0)
        XCTAssertTrue(persistence.records.isEmpty)
        try FileManager.default.removeItem(at: file)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence)
        XCTAssertEqual(store.cloudMemoryCursor(), 12)
        let reopened = IOSMemoryPersistence(fileURL: file)
        reopened.load()
        XCTAssertEqual(reopened.records.first?.content, "磁盘恢复后可读")
    }

    func testDuplicateConflictLocalOnlySensitiveTombstoneAndResetRequired() async throws {
        actor MockServer {
            var pushedUids: [String] = []
            var pushedOps: [String] = []
            var mode: String = "mixed"
            var dupUid: String = ""
            var conflictUid: String = ""

            func configure(dupUid: String, conflictUid: String) {
                self.dupUid = dupUid
                self.conflictUid = conflictUid
            }

            func setMode(_ mode: String, clearPushed: Bool = false) {
                self.mode = mode
                if clearPushed { pushedUids.removeAll() }
            }

            func recordBatch(_ ops: [IOSCloudMemoryBatchOp]) -> (mode: String, dupUid: String, conflictUid: String) {
                pushedUids.append(contentsOf: ops.map(\.uid))
                pushedOps.append(contentsOf: ops.map(\.op))
                return (mode, dupUid, conflictUid)
            }

            func currentMode() -> String { mode }
        }
        let server = MockServer()

        let (persistence, store, root, _, originalRecords) = try makeIsolatedContext { request, _ in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "POST", path == "/v2/memory/batch" {
                let req = try JSONDecoder().decode(IOSCloudMemoryBatchRequest.self, from: request.httpBody ?? Data())
                let state = await server.recordBatch(req.ops)
                if state.mode == "network_error" {
                    throw URLError(.notConnectedToInternet)
                }

                let results = req.ops.map { op -> IOSCloudMemoryBatchOpResult in
                    if op.op == "delete" {
                        return IOSCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 13)
                    }
                    if op.uid == state.dupUid {
                        return IOSCloudMemoryBatchOpResult(
                            opId: op.opId,
                            uid: op.uid,
                            status: "duplicate",
                            rev: 10,
                            canonicalUid: "canonical-ios-uid",
                            current: IOSCloudSyncMemory(uid: "canonical-ios-uid", rev: 10, scope: "long_term", kind: "note", content: "去重记忆", pinned: true, updatedAtMs: 500)
                        )
                    }
                    if op.uid == state.conflictUid {
                        return IOSCloudMemoryBatchOpResult(
                            opId: op.opId,
                            uid: op.uid,
                            status: "conflict",
                            rev: 11,
                            current: IOSCloudSyncMemory(uid: op.uid, rev: 11, scope: "long_term", kind: "note", content: "云端胜出文本", updatedAtMs: 600)
                        )
                    }
                    return IOSCloudMemoryBatchOpResult(opId: op.opId, uid: op.uid, status: "applied", rev: 12)
                }
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(IOSCloudMemoryBatchResponse(results: results, memoryRev: 12)))
            }
            if request.httpMethod == "GET", path == "/v2/memory/changes" {
                let query = url.query ?? ""
                let mode = await server.currentMode()
                if mode == "reset" && !query.contains("since=0") {
                    let page = IOSCloudMemoryChangesResponse(items: [], nextRev: 15, hasMore: false, resetRequired: true)
                    return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
                }
                let page = IOSCloudMemoryChangesResponse(items: [], nextRev: 15, hasMore: false, resetRequired: false)
                return Self.httpResponse(url: url, status: 200, body: try JSONEncoder().encode(page))
            }
            return Self.httpResponse(url: url, status: 404, body: Data("{}".utf8))
        }
        defer {
            IosMemoryFactory.shared.replaceAll(records: originalRecords)
            try? FileManager.default.removeItem(at: root)
        }

        // Create localOnly, sensitive, dup, conflict records
        var prev = IosMemoryFactory.shared.snapshotRecords()
        let localOnlyRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "仅本机不上传", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        XCTAssertTrue(persistence.setLocalOnly(true, for: localOnlyRec.id))

        prev = IosMemoryFactory.shared.snapshotRecords()
        _ = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "密码是 998877", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        prev = IosMemoryFactory.shared.snapshotRecords()
        let dupRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "去重记忆", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        prev = IosMemoryFactory.shared.snapshotRecords()
        let conflictRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "旧冲突文本", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))

        let dupUid = try XCTUnwrap(persistence.syncMeta(for: dupRec.id)?.uid)
        let conflictUid = try XCTUnwrap(persistence.syncMeta(for: conflictRec.id)?.uid)
        await server.configure(dupUid: dupUid, conflictUid: conflictUid)

        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 1_000)

        // Only dupRec & conflictRec were pushed; localOnly & sensitive were skipped.
        let initialPushed = await server.pushedUids
        XCTAssertEqual(Set(initialPushed), Set([dupUid, conflictUid]))
        XCTAssertEqual(persistence.syncMeta(for: dupRec.id)?.uid, "canonical-ios-uid")
        XCTAssertEqual(persistence.records.first(where: { $0.id == dupRec.id })?.pinned, true)
        XCTAssertEqual(persistence.records.first(where: { $0.id == conflictRec.id })?.content, "云端胜出文本")

        // Delete synced record -> becomes dirty tombstone -> sync pushes "delete" -> confirmed -> purged after 30 days.
        prev = IosMemoryFactory.shared.snapshotRecords()
        IosMemoryFactory.shared.deleteMemory(id: conflictRec.id)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        XCTAssertTrue(persistence.records.allSatisfy { $0.id != conflictRec.id })
        XCTAssertEqual(persistence.tombstones.count, 1)
        XCTAssertTrue(persistence.tombstones[0].dirty)

        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 2_000)
        let pushedOps = await server.pushedOps
        XCTAssertTrue(pushedOps.contains("delete"))
        XCTAssertEqual(persistence.tombstones.first?.dirty, false)
        XCTAssertEqual(persistence.tombstones.first?.deletedConfirmedAtMs, 2_000)

        let purged = try persistence.purgeExpiredTombstones(nowMs: 2_000 + 30 * 24 * 60 * 60 * 1_000 + 1)
        XCTAssertEqual(purged, 1)
        XCTAssertTrue(persistence.tombstones.isEmpty)

        // resetRequired re-dirties local synced record unknown to cloud and pushes it.
        await server.setMode("reset", clearPushed: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 5_000)
        let resetPushed = await server.pushedUids
        XCTAssertTrue(resetPushed.contains("canonical-ios-uid"))

        // Network error must keep dirty = true for retry.
        prev = IosMemoryFactory.shared.snapshotRecords()
        let offlineRec = IosMemoryFactory.shared.addMemory(scope: .longTerm, kind: .note, content: "断网时新增iOS记忆", assistantId: IosMemoryFactory.shared.LONG_TERM_MEMORY_ID)
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        await server.setMode("network_error", clearPushed: true)
        await store.syncCloudMemoryIfNeeded(trigger: .manualRefresh, observedRev: nil, persistence: persistence, nowMs: 6_000)
        XCTAssertEqual(persistence.syncMeta(for: offlineRec.id)?.dirty, true)
    }
}

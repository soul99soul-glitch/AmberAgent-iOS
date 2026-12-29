import XCTest
import SwiftUI
import SQLite3
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSCollabStepTests: XCTestCase {
    private func branch(_ events: [CrossDeviceJSONValue], approval: String? = nil) -> IOSCollabItem.Branch {
        .init(workItemId: nil, callId: nil, roundtripId: nil, request: nil, result: nil,
              timeline: events, attachmentRefs: nil, errorCode: nil, approvalStatus: approval)
    }

    func testCompletedTimelineUsesGreenChecks() {
        let lines = ["等待设备接手", "正在琢磨…", "已完成"]
        let events = zip(["queued", "running", "completed"], lines).map { phase, text in
            CrossDeviceJSONValue.object(["phase": .string(phase), "statusLine": .string(text)])
        }
        let steps = IOSCollabStep.groups([branch(events)], phase: "completed", approvalStatus: nil)[0]
        XCTAssertEqual(steps.map(\.text), lines)
        XCTAssertEqual(steps.map(\.state.rawValue), Array(repeating: "checkmark.circle.fill", count: 3))
        XCTAssertEqual(steps.first?.state.color, AmberTheme.accentGreen)
    }

    func testLastStepReflectsTaskAndApproval() {
        let pending = branch([.object(["phase": .string("queued")]),
                              .object(["phase": .string("executing"), "statusLine": .string(" ")])])
        func states(_ phase: String, approval: String? = nil) -> [IOSCollabStep.State] {
            IOSCollabStep.groups([pending], phase: phase, approvalStatus: approval)[0].map(\.state)
        }
        XCTAssertEqual(states("running"), [.passed, .active])
        XCTAssertEqual(states("completed"), [.passed, .passed])
        XCTAssertEqual(states("waiting_approval"), [.passed, .approval])
        XCTAssertEqual(states("running", approval: "pending"), [.passed, .approval])
        XCTAssertEqual(states("failed"), [.passed, .failed])
        XCTAssertEqual(states("cancelled"), [.passed, .cancelled])
        XCTAssertEqual(IOSCollabStep.groups([pending], phase: "running", approvalStatus: nil)[0].map(\.text),
                       ["等待接手", "执行中"])
    }

    func testOnlyAdjacentDuplicatesCollapseWithinEachBranch() {
        let running = CrossDeviceJSONValue.object(["phase": .string("running")])
        let branches = [
            branch([running, .object(["phase": .string("queued")]), running, running]),
            branch([running], approval: "pending"),
            branch([.object(["status": .string("waiting_approval")]), .object(["status": .string("error")])]),
            branch([.object(["phase": .string("cancelled"), "status": .string("failed")])]),
            branch([running, .object(["status": .string("done"), "statusLine": .string("执行中")])])
        ]
        let groups = IOSCollabStep.groups(branches, phase: "running", approvalStatus: nil)
        XCTAssertEqual(groups[0].map(\.text), ["执行中", "等待接手", "执行中"])
        XCTAssertEqual(groups.map { $0.map(\.state) }, [
            [.passed, .passed, .active], [.approval], [.approval, .failed], [.cancelled], [.passed]
        ])
    }
}

/// No live provider, network, device data or application defaults.
@MainActor
final class IOSCollabDeliveryTests: IOSChatKernelRunHostTestCase {
    private let suite = "collab-" + UUID().uuidString
    private var defaults: UserDefaults!
    private var root: URL!
    private(set) var store: IOSConversationStore!
    private(set) var gateway: MacGatewayStore!
    private var model: ChatViewModel!
    private var probe: DeviceReportProbe!
    private var provider: HostScriptedProvider!
    private(set) var conversation: String!
    private let server = DeliveryServer()

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: suite)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        provider = HostScriptedProvider(rounds: [textRound("这是主动追问的回答")])
        try await reopen()
    }

    private func reopen() async throws {
        if let store { try await store.storage.close() }
        store = IOSConversationStore(baseDirectory: root)
        await store.bootstrap()
        conversation = try XCTUnwrap(store.currentConversation?.id.toHexDashString())
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let entry = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "test", apiKey: "test", baseUrl: "https://example.invalid/v1", modelName: "test", modelId: "gpt-test"))
        settings.setCurrentChatModelId(try XCTUnwrap(entry.models.first).id.description())
        model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings,
            searchTransport: IOSForegroundNoopSearchTransport(), autoGenerateResponses: true)
        model.kernelTextProviderOverrideForTesting = provider
        model.conversationStore = store
        model.reloadFromStore()
        gateway = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", token: "test",
            transport: { [server] request, _ in try await server.respond(request) })
        gateway.configureForTesting(connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"],
            port: 47821, fingerprint: "test", deviceId: "ios"), client: client)
        gateway.collabModel = model
        probe = DeviceReportProbe(model: model, store: gateway)
        gateway.activeCrossDeviceAssistantMessageInserter = { _, _, _, _, _, _ in
            XCTFail("Delivery bypassed SQLite")
            return false
        }
    }

    override func tearDown() async throws {
        gateway?.chatSync.stop()
        try await store?.storage.close()
        defaults?.removePersistentDomain(forName: suite)
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private func packet(_ task: String, source: String = "mac", target: String? = nil, body: String = "相同结果") -> IOSHandoffItem {
        IOSHandoffItem(id: "packet-" + task, kind: "return_result", roundtripId: task,
            targetConversationId: target ?? conversation, summary: body,
            messages: [.init(role: "assistant", text: body)], sourceDeviceId: source,
            sourceDeviceName: "Mac", sourcePlatform: "macos", targetDeviceId: "ios",
            createdAtMs: 100, expiresAtMs: 9_999_999_999_999)
    }

    private func expect(_ packet: IOSHandoffItem, negotiated: Bool = false) {
        PendingDeviceReply.track(.init(conversationId: packet.targetConversationId!, target: packet.sourceDeviceId,
            negotiatedDelivery: negotiated), id: packet.resolvedRoundtripKey, defaults: defaults)
    }

    private func row(_ task: String, version: Int32 = 1) -> IOSCollabDelivery {
        IOSCollabDelivery(taskId: task, eventId: "result-\(task)-\(version)",
            origin: .init(deviceId: "ios", conversationId: conversation), executor: "mac", owner: "ios",
            aliases: .init(roundtripId: task), resultVersion: version, messageKind: "raw_result",
            deliveryId: "delivery-\(task)-\(version)", claimEpoch: 0, state: "committed", resultRef: "task:\(task)")
    }

    private func handoff(_ packet: IOSHandoffItem, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await gateway.receiveReturnResultHandoff(packet)
        XCTAssertTrue(ok, file: file, line: line)
    }

    private func commit(_ row: IOSCollabDelivery, text: String = "结果") async throws -> IOSCollabProjection {
        try await gateway.commitDelivery(row, key: "handoff:return:\(row.taskId)", source: "mac",
            conversation: conversation, text: text, label: "Mac", images: [], files: [], status: .done)
    }

    func testDispatchRequiresPersistedCardBeforePosting() async throws {
        gateway.activeCrossDeviceCardInserter = { _, _ in false }
        await gateway.refreshPairedDevicesCapabilities()
        let response = await gateway.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task",
            arguments: ["task": .string("检查")], conversationId: conversation)
        XCTAssertThrowsError(try response.get())
        XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").isEmpty)
    }

    func testDetailTextWinsOverTruncatedSummary() {
        let result = CrossDeviceJSONValue.object(["result": .object([
            "summary": .string("摘要"), "detailText": .string("全文")])])
        XCTAssertEqual(result.collabText, "全文")
    }

    func testCancelledSummaryKeepsExpectation() async throws {
        let record = try await centerRow("cancel", mode: "summary")
        gateway.collabSummaryGenerator = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return nil
        }
        await Task { await gateway.resumeCollabDeliveries() }.value
        let actions = await server.actions
        XCTAssertEqual(actions, ["claim"])
        let local = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        XCTAssertEqual(local?.summaryFailed, false)
        XCTAssertNotNil(PendingDeviceReply.load(defaults)[record.taskId])
    }

    func testLostResponseRestoresOriginalCardAndBusySSEFinishesOnIdle() async throws {
        await gateway.refreshPairedDevicesCapabilities()
        await server.setCallOutcome("lost")
        let response = await gateway.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task",
            arguments: ["task": .string("查看记录")], conversationId: conversation)
        XCTAssertThrowsError(try response.get())
        let pending = CrossDevicePendingCall.load(from: defaults, deviceId: "ios")
        let id = try XCTUnwrap(pending.keys.first)
        let cardID = try XCTUnwrap(model.messages.first?.id)
        try await reopen()
        XCTAssertEqual(model.messages.first?.id, cardID)
        model.generationActiveOverrideForTesting = { _ in true }
        let receipt = CrossDeviceInboxCallReceipt(callId: id, targetDeviceId: "mac", status: "completed")
        await gateway.handleCrossDeviceStreamEvent(.init(eventSeq: 1, eventId: "done", type: "device_call.completed",
            occurredAtMs: 200, conversationId: conversation, payloadData: try JSONEncoder().encode(receipt)))
        let waiting = try await store.pendingDeliveries(realm: "cloud")
        XCTAssertEqual(waiting.map(\.taskId), [id])
        model.generationActiveOverrideForTesting = nil
        gateway.recentCallReceipts = []
        await gateway.resumeIdleCrossDeviceResults(for: conversation)
        await gateway.resumeIdleCrossDeviceResults(for: conversation)
        XCTAssertEqual(model.messages.first?.id, cardID)
        XCTAssertEqual(model.messages.dropFirst().map { $0.toText() }, ["已封存的结果"])
        let actions = await server.actions
        XCTAssertEqual(actions, ["project", "ack"])
    }

    func testDispatchRejectionAndExpiryRetireOnlyRejectedPendingCall() async throws {
        await gateway.refreshPairedDevicesCapabilities()
        for outcome in ["refused", "forbidden"] {
            await server.setCallOutcome(outcome)
            let response = await gateway.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task",
                arguments: ["task": .string("查看记录")], conversationId: conversation)
            if outcome == "refused" { XCTAssertEqual(try response.get().error?.message, "设备离线") }
            else { XCTAssertThrowsError(try response.get()) }
            XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").isEmpty)
            XCTAssertEqual(model.messages.last.flatMap(ChatCrossDeviceCardMetadata.card(for:))?.status, .failed)
        }
        var expired = CrossDevicePendingCall(conversationId: conversation, deviceId: "mac", deviceName: "Mac",
            tool: "mac_run_task", continuationExpires: .distantPast, centerOnly: true)
        var calls = ["old": expired]
        expired.continuationExpires = nil
        calls["legacy"] = expired
        CrossDevicePendingCall.save(calls, to: defaults, deviceId: "ios")
        XCTAssertEqual(Array(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").keys), ["legacy"])
    }

    func testMissingRelayDoesNotBlockNextResultAndRecoversOnce() async throws {
        var first = packet("file", body: "附图")
        first.messages?[0].attachments = [.init(relayId: "picture", mimeType: "image/png", name: "picture.png")]
        let second = packet("later", body: "独立结果")
        expect(first)
        expect(second)
        gateway.activeReturnResultConversationBusy = { _ in true }
        _ = await gateway.receiveReturnResultHandoff(first)
        _ = await gateway.receiveReturnResultHandoff(second)
        gateway.activeReturnResultConversationBusy = { _ in false }
        await gateway.flushPendingReturnResultHandoffs(for: conversation)
        let missing = try await store.localCollabDetail(actor: "ios", task: "file", version: 1)
        XCTAssertEqual(missing?.missingAttachment, true)
        XCTAssertEqual(model.messages.map { $0.toText() }, ["独立结果"])
        XCTAssertNotNil(PendingDeviceReply.load(defaults)["file"])
        let deletes = await server.deletes
        XCTAssertEqual(deletes, ["packet-later"])
        await server.setRelayStatus(410)
        await gateway.resumeCollabDeliveries()
        XCTAssertEqual(model.messages.count, 1)
        await server.setRelayStatus(200)
        await gateway.resumeCollabDeliveries()
        let recovered = try await store.localCollabDetail(actor: "ios", task: "file", version: 1)
        XCTAssertEqual(recovered?.state, "acked")
        XCTAssertEqual(recovered?.deliveryId, missing?.deliveryId)
        XCTAssertEqual(recovered?.missingAttachment, false)
        XCTAssertEqual(model.messages.count, 2)
        let parts = try XCTUnwrap(model.messages.last?.parts)
        XCTAssertEqual((parts.first as? UIMessagePart.Text)?.text, "附图")
        XCTAssertEqual((parts.last as? UIMessagePart.Image)?.url, "data:image/png;base64,YWJj")
    }

    func testMissingCallAttachmentRestoresSameReceipt() async throws {
        let call = CrossDevicePendingCall(conversationId: conversation, deviceId: "mac", deviceName: "Mac", tool: "mac_run_task")
        CrossDevicePendingCall.save(["photo": call], to: defaults, deviceId: "ios")
        let receipt = CrossDeviceInboxCallReceipt(callId: "photo", targetDeviceId: "mac", status: "completed",
            result: .object(["detailText": .string("结果"), "relayId": .string("picture"), "mimeType": .string("image/png")]))
        let revision = gateway.collabBoardRevision
        let accepted = await gateway.writeBackCrossDeviceCall(receipt, now: 100)
        XCTAssertFalse(accepted)
        XCTAssertGreaterThan(gateway.collabBoardRevision, revision)
        let missing = try await store.localCollabDetail(actor: "ios", task: "photo", version: 1)
        XCTAssertEqual(missing?.missingAttachment, true)
        XCTAssertTrue(model.messages.isEmpty)
        await server.setRelayStatus(200)
        await gateway.resumeCollabDeliveries()
        let local = try await store.localCollabDetail(actor: "ios", task: "photo", version: 1)
        XCTAssertEqual(local?.missingAttachment, false)
        XCTAssertEqual(local?.state, "acked")
        XCTAssertEqual(local?.deliveryId, missing?.deliveryId)
        XCTAssertEqual(model.messages.count, 1)
    }

    func testSealedJSONAndCancelledPhaseSurviveHandoff() async throws {
        for (task, phase, text) in [("array", "completed", "[1,2]"),
            ("business", "completed", #"{"accepted":true,"ok":false,"status":"running"}"#),
            ("abort", "cancelled", "已停止")] {
            var incoming = packet(task, body: text)
            incoming.phase = phase
            var record = row(task)
            record.result = try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(incoming))
            await server.set(record)
            incoming.deliveryId = record.deliveryId
            expect(incoming, negotiated: true)
            gateway.registerOutgoingTask(roundtripId: task, conversationId: conversation, target: "mac", name: nil)
            await handoff(incoming)
            XCTAssertEqual(model.messages.last?.toText(), text)
            let local = try await store.localCollabDetail(actor: "ios", task: task, version: 1)
            XCTAssertEqual(local?.phase, phase)
            XCTAssertEqual(local?.state, "acked")
            XCTAssertEqual(gateway.crossDeviceTasks[task]?.snapshot.phase.rawValue, phase)
        }
    }

    func testRemoteNonUUIDAndExpiredAckMirror() async throws {
        var record = row("remote")
        record.owner = "mac"
        record.executor = "ios"
        record.origin = .init(deviceId: "mac", conversationId: "Mac/CaseSensitive:task")
        record.state = "acked"
        record.phase = "cancelled"
        record.missingAttachment = true
        await server.set(record)
        try await gateway.syncCollabCenter()
        let local = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        XCTAssertEqual(local?.origin.conversationId, "Mac/CaseSensitive:task")
        XCTAssertEqual(local?.missingAttachment, false)
        XCTAssertEqual(local?.state, "acked")
        XCTAssertEqual(local?.buckets.contains("running"), false)
        XCTAssertEqual(local?.buckets.contains("pending"), false)
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testCancelledSilentDeliveryFinishesOriginalCardWithoutAnswer() async throws {
        var record = try await centerRow("quiet-stop", mode: "silent")
        record.phase = "cancelled"
        await server.set(record)
        let card = CrossDeviceCard(kind: .result, cardId: "handoff:return:quiet-stop", sourceDeviceId: "mac",
            sourceDeviceName: "Mac", title: "检查", status: .running, createdAt: 100, payload: .init())
        let inserted = await model.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversation)
        XCTAssertTrue(inserted)
        try await gateway.settleCenterDelivery(record)
        XCTAssertEqual(model.messages.count, 1)
        XCTAssertEqual(model.messages.first.flatMap(ChatCrossDeviceCardMetadata.card(for:))?.statusDisplayText, "已取消")
        let local = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        XCTAssertEqual(local?.phase, "cancelled")
        XCTAssertEqual(local?.silentResult(actor: "ios"), false)
        XCTAssertEqual(local?.state, "acked")
        XCTAssertEqual(try store.collabCounts()["speak"], 0)
    }

    func testSummaryPendingAckSkipsCandidateAndGeneration() async throws {
        let row = try await centerRow("lost-ack", mode: "summary")
        await server.set(row, loseAck: true)
        gateway.collabSummaryGenerator = { _ in "汇总完成" }
        await gateway.resumeCollabDeliveries()
        let files = try FileManager.default.contentsOfDirectory(at: store.storageDirectoryURL,
            includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("collab-") && $0.pathExtension == "txt" }
        let file = try XCTUnwrap(files.first)
        try FileManager.default.removeItem(at: file)
        gateway.collabSummaryGenerator = { _ in XCTFail("不应重新生成"); return nil }
        await server.rejectNextDetail()
        let receipt = try await XCTUnwrap(gateway.client).delivery(task: row.taskId)
        try await gateway.settleCenterDelivery(receipt)
        let actions = await server.actions
        XCTAssertEqual(actions, ["claim", "prepare", "commit", "project", "ack", "ack"])
        XCTAssertNil(PendingDeviceReply.load(defaults)[row.taskId])
        XCTAssertEqual(model.messages.map { $0.toText() }, ["汇总完成"])
    }

    func testOldPairingAndRemovedSourceCannotClaimForegroundOrBackgroundReply() async throws {
        model.roundtripGateway = gateway
        await server.enableCenter()
        await gateway.refreshPairedDevicesCapabilities()
        let pending = IOSPendingRoundtripReplyStore(defaults: defaults)
        var incoming = packet("old")
        incoming.kind = "continue"
        incoming.autoReturn = true
        incoming.pairingDeviceId = "previous-device"
        incoming.sourceConversationId = "Mac-1"
        incoming.messages = [.init(role: "user", text: "之前的请求")]
        let ingested = await model.ingestCrossDeviceRoundtripMessage(incoming, triggerReplyImmediately: false,
            roundtripStore: pending)
        XCTAssertTrue(ingested)
        for _ in 0..<2 {
            await model.resumePendingCrossDeviceRoundtripReplies(roundtripStore: pending)
            let sent = await model.attemptBackgroundFastRoundtripReplies(roundtripStore: pending)
            XCTAssertFalse(sent)
            XCTAssertEqual(provider.callCount, 0)
            var record = try XCTUnwrap(pending.record(for: "old"))
            XCTAssertEqual(record.state, .pendingReply)
            record.pairingDeviceId = "ios"
            pending.upsert(record)
            gateway.pairedDevicesCapabilities = []
        }
    }

    func testSummaryFailureFromAuthorityAndDeletedOriginDoNotRegenerate() async throws {
        var row = try await centerRow("remote-fail", mode: "summary")
        row.summaryFailed = true
        await server.set(row)
        gateway.collabSummaryGenerator = { _ in XCTFail("禁止自动重试"); return nil }
        await gateway.resumeCollabDeliveries()
        XCTAssertNil(PendingDeviceReply.load(defaults)[row.taskId])
        let orphan = try await centerRow("deleted", mode: "summary")
        let removed = await store.deleteConversation(id: try XCTUnwrap(store.currentConversation?.id))
        XCTAssertTrue(removed)
        let revision = gateway.collabBoardRevision
        try await gateway.settleCenterDelivery(orphan)
        XCTAssertGreaterThan(gateway.collabBoardRevision, revision)
        XCTAssertNil(PendingDeviceReply.load(defaults)[orphan.taskId])
        let local = try await store.localCollabDetail(actor: "ios", task: orphan.taskId, version: 1)
        let remote = try await XCTUnwrap(gateway.client).collabDetail(task: orphan.taskId, actor: "ios")
        let merged = remote.merging(local: local, actor: "ios")
        XCTAssertEqual(merged.state, "orphaned")
        XCTAssertFalse(merged.retryable)
        XCTAssertFalse(merged.buckets.contains("running"))
        let actions = await server.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testCapabilitiesSurviveRefreshFailureAndOnlyDelegationsNegotiate() async throws {
        let client = try XCTUnwrap(gateway.client)
        _ = try await client.fetchDeviceCapabilities()
        await server.rejectCapabilities()
        do { _ = try await client.fetchDeviceCapabilitiesWithPeerDirect(); XCTFail("应返回 503") } catch {}
        do { _ = try await client.fetchDeviceCapabilities(); XCTFail("应返回 503") } catch {}
        let retained = await client.supportsCollabDelivery
        XCTAssertTrue(retained)
        for delegation in [false, true] {
            let request = MacGatewayCloudDialogueInputRequest(text: "核对", conversationId: conversation)
            _ = try await client.postDialogueMessage(request, delegation: delegation)
            _ = try await client.postWorkItemInput(workItemId: "task", request, delegation: delegation)
        }
        let negotiated = await server.dialogueFeatures
        XCTAssertEqual(negotiated, [false, false, true, true])
        _ = try? await client.fetchDeviceCapabilities(collabEnabled: false)
        let disabled = await client.supportsCollabDelivery
        XCTAssertFalse(disabled)
    }

    func testTaskRelayMetadataAndLegacyMarkerDoNotSurfaceAsFiles() async throws {
        var item = IOSRelayItemMetadata(id: "silent", kind: "file", sourceDeviceId: "mac", sourceDeviceName: "Mac",
            sourcePlatform: "macOS", mimeType: "application/pdf", byteSize: 123, createdAtMs: 100, expiresAtMs: 9999999999999)
        item.scope = "collaboration"
        item.taskId = "task"
        item.silent = true
        for index in 1...3 {
            await gateway.handleCrossDeviceStreamEvent(.init(eventSeq: Int64(index), eventId: item.id, type: "relay.created",
                occurredAtMs: 120, conversationId: nil, payloadData: try JSONEncoder().encode(item)))
            item.scope = nil
            item.taskId = nil
            item.silent = nil
            item.id = index == 1 ? "legacy" : "ordinary"
            item.textPreview = index == 1 ? CrossDeviceRoundtripAttachment.relayText : nil
        }
        XCTAssertEqual(gateway.relayInboxItems.map(\.id), ["ordinary"])
        XCTAssertEqual(model.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).map(\.cardId), ["file:in:ordinary"])
    }

    func testAuxiliarySummaryModelDropsBuiltInSearch() throws {
        let model = try XCTUnwrap(self.model.currentModel)
        let search = Model(modelId: model.modelId, displayName: model.displayName, id: model.id, type: model.type,
            customHeaders: [], customBodies: [], inputModalities: model.inputModalities,
            outputModalities: model.outputModalities, abilities: model.abilities,
            tools: Set<BuiltInTools>([BuiltInTools.Search.shared]), contextWindowTokens: nil, providerOverwrite: nil)
        let params = ChatViewModel.makeAuxiliaryTextGenerationParams(model: search.withoutBuiltInTools,
            assistantHeaders: [], assistantBodies: [])
        XCTAssertTrue(params.tools.isEmpty && params.model.tools.isEmpty)
        XCTAssertFalse(search.tools.isEmpty)
    }

    func test01TenDeliveriesAndRunningCardProduceOneFinal() async throws {
        var packet = packet("A")
        expect(packet, negotiated: true)
        var row = row("A")
        row.result = try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(packet))
        await server.set(row)
        packet.deliveryId = row.deliveryId
        let card = CrossDeviceCard(kind: .result, cardId: "handoff:return:A", sourceDeviceId: "mac",
            sourceDeviceName: "Mac", title: "检查", status: .running, createdAt: 100, payload: .init())
        let wrote = await model.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversation)
        XCTAssertTrue(wrote)
        let id = model.messages.first?.id
        for index in 0..<10 {
            packet.id = "return-\(index)"
            if index.isMultiple(of: 2) {
                await gateway.handleCrossDeviceStreamEvent(.init(eventSeq: Int64(index), eventId: packet.id,
                    type: "handoff.created", occurredAtMs: 110, conversationId: conversation,
                    payloadData: try JSONEncoder().encode(packet)))
            } else { await handoff(packet) }
        }
        let counts = try store.collabCounts()
        XCTAssertEqual(counts["final_visible_insert"], 1)
        XCTAssertEqual(counts["delivery_commit"], 1)
        XCTAssertEqual(counts["duplicate_suppressed"], 9)
        XCTAssertEqual(counts["report_start"], 0)
        XCTAssertEqual(counts["speak"], 0)
        XCTAssertEqual(counts.count, 9)
        XCTAssertEqual(model.messages.count, 2)
        XCTAssertEqual(model.messages.first?.id, id)
        XCTAssertEqual(model.messages.first.flatMap(ChatCrossDeviceCardMetadata.card(for:))?.status, .done)
        XCTAssertEqual(model.messages.last?.toText(), "相同结果")
        await probe.assertNoReport()
    }

    func test02LostAckAndRestartKeepOriginalVisibleID() async throws {
        var row = row("B")
        var packet = packet("B")
        row.result = try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(packet))
        await server.set(row, loseAck: true)
        packet.deliveryId = row.deliveryId
        expect(packet, negotiated: true)
        await handoff(packet)
        let visible = try XCTUnwrap(model.messages.first?.id)
        let pending = try await store.pendingDeliveries(realm: "cloud")
        XCTAssertEqual(pending.map(\.state), ["projected"])
        try await reopen()
        defaults.set(false, forKey: IOSCollabDelivery.feature)
        await gateway.resumeCollabDeliveries()
        await handoff(packet)
        let after = try await store.pendingDeliveries(realm: "cloud")
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(model.messages.map(\.id), [visible])
        let transitions = await server.actions
        XCTAssertEqual(transitions, ["project", "ack", "ack"])
        XCTAssertEqual(try store.collabCounts()["final_visible_insert"], 0)
        XCTAssertEqual(provider.callCount, 0)
    }

    func test03SyncBackfillAndMemoryExcludeInternalTurns() async throws {
        let user = UIMessage.companion.user(prompt: "直接聊天")
        let request = ChatCrossDeviceAttributionMetadata.makeIncomingUserMessage(dedupeKey: "roundtrip:in:C",
            text: "内部请求", sourceLabel: "Mac")
        let answer = UIMessage.companion.assistant(prompt: "内部回答")
        let raw = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: "handoff:return:C",
            text: "原始回执", sourceLabel: "Mac")
        let normal = UIMessage.companion.user(prompt: "我的偏好")
        await store.saveCurrent(messages: [user, request, answer, raw, normal])
        model.reloadFromStore()
        let current = try XCTUnwrap(store.currentConversation)
        let ids = current.currentMessages.map { $0.id.toHexDashString() }
        let sources = IOSMemoryExtractionCoordinator.sourceTexts(current, ids: ids)
        XCTAssertEqual(Set(sources.values), ["直接聊天", "我的偏好"])
        XCTAssertTrue(IOSMemoryExtractionCoordinator.assistantContext(current, ids: ids).isEmpty)
        gateway.bindChatSync(model: model, store: store)
        defaults.set(false, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        await gateway.chatSync.sync(gateway)
        let disabled = await server.uploads
        XCTAssertTrue(disabled.isEmpty)
        defaults.set(true, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        defaults.set([answer.id.toHexDashString(): conversation!], forKey: "chat.pending.gw.ios")
        await gateway.chatSync.sync(gateway)
        let uploads = await server.uploads
        XCTAssertEqual(Set(uploads.map(\.text)), ["直接聊天", "我的偏好"])
        XCTAssertTrue(uploads.allSatisfy { $0.scope == "chat" && $0.messageKind == "user_direct" })
        XCTAssertEqual(try store.collabCounts()["sync_export"], 2)
        XCTAssertEqual(provider.callCount, 0)
    }

    func test04RevisionsNeverRollBack() async throws {
        var progress = row("D")
        progress.messageKind = "progress"
        progress.revision = 5
        progress.eventId = "D:5"
        let newer = try await store.receiveDelivery(progress, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        XCTAssertEqual(newer.status, "progress")
        progress.revision = 2
        progress.eventId = "D:2"
        let older = try await store.receiveDelivery(progress, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        XCTAssertEqual(older.status, "stale")
        await server.set(row("D", version: 2))
        _ = try await commit(row("D", version: 2), text: "新版本")
        let stale = try await commit(row("D"), text: "旧版本")
        XCTAssertEqual(stale.status, "superseded")
        XCTAssertNotEqual(stale.inserted, true)
        XCTAssertEqual(model.messages.map { $0.toText() }, ["新版本"])
    }

    func test05OnlyOwnerMayPresentAndWrongSourceDoesNotConsumeID() async throws {
        let delivery = row("E")
        for (device, source) in [("mac", "mac"), ("ios", "other")] {
            do {
                _ = try await store.receiveDelivery(delivery, realm: "cloud", device: device, source: source, conversation: conversation)
                XCTFail("foreign actor")
            } catch {}
        }
        let before = try await store.projection(delivery)
        XCTAssertNil(before)
        await server.set(delivery)
        let final = try await commit(delivery)
        XCTAssertEqual(final.inserted, true)
        XCTAssertEqual(try store.collabCounts()["report_start"], 0)
    }

    func test06InterruptedReceiptCompletesOnRedelivery() async throws {
        let delivery = row("F")
        await server.set(delivery)
        _ = try await store.receiveDelivery(delivery, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        try await reopen()
        let waiting = try await store.pendingDeliveries(realm: "cloud")
        XCTAssertEqual(waiting.map(\.taskId), ["F"])
        _ = try await commit(delivery)
        _ = try await commit(delivery)
        XCTAssertEqual(model.messages.count, 1)
        let state = try await store.projection(delivery)
        XCTAssertEqual(state?.status, "acked")
    }

    func test07IdenticalIndependentRequestsRemainDistinct() async throws {
        for task in ["G1", "G2"] {
            let message = packet(task)
            expect(message)
            await handoff(message)
        }
        XCTAssertEqual(model.messages.map { $0.toText() }, ["相同结果", "相同结果"])
        XCTAssertEqual(Set(model.messages.map(\.id)).count, 2)
    }

    func test08OnlyExplicitFollowUpStartsProvider() async throws {
        let message = packet("H")
        expect(message)
        await handoff(message)
        await handoff(message)
        XCTAssertEqual(provider.callCount, 0)
        model.inputText = "请把刚才的结果再总结一次"
        XCTAssertTrue(model.sendMessage())
        let finished = await waitForCondition { [self] in
            !model.isLoading && model.messages.last?.toText() == "这是主动追问的回答"
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(provider.callCount, 1)
    }

    func test09InterleavedTargetsAndDeletionCannotRedirect() async throws {
        let other = KotlinUuid.companion.random()
        let created = await store.ensureConversation(id: other)
        XCTAssertNotNil(created)
        let a = packet("I1", body: "A")
        let b = packet("I2", source: "android", target: other.toHexDashString(), body: "B")
        expect(a)
        expect(b)
        var wrong = b
        wrong.targetConversationId = conversation
        let refused = await gateway.receiveReturnResultHandoff(wrong)
        XCTAssertFalse(refused)
        await handoff(b)
        await handoff(a)
        XCTAssertEqual(model.messages.map { $0.toText() }, ["A"])
        let second = try await store.loadConversationForOrchestration(other)
        XCTAssertEqual(second?.currentMessages.map { $0.toText() }, ["B"])
        let deleted = await store.deleteConversation(id: other)
        XCTAssertTrue(deleted)
        let late = packet("I3", target: other.toHexDashString(), body: "C")
        expect(late)
        let revision = gateway.collabBoardRevision
        await handoff(late)
        XCTAssertGreaterThan(gateway.collabBoardRevision, revision)
        let orphan = try await store.projection(row("I3"))
        XCTAssertEqual(orphan?.status, "orphaned")
        let reloaded = try await store.loadConversationForOrchestration(other)
        XCTAssertNil(reloaded)
        XCTAssertEqual(model.messages.map { $0.toText() }, ["A"])
    }

    func test10ExternalLoopAndUnknownRequiredVersionNeverEnterUserOrApprovalFlow() async throws {
        var request = packet("J")
        request.kind = "continue"
        request.autoReturn = true
        request.scope = "external"
        request.pairingDeviceId = "ios"
        var accepts = 0
        gateway.activeRoundtripMessageIngestor = { _, _ in accepts += 1; return true }
        for kind in ["user_direct", "approval", "receipt", "execute"] {
            request.messageKind = kind
            request.sourceDeviceName = UUID().uuidString
            gateway.incomingHandoffs = [request]
            _ = await gateway.processAutoAcceptIncomingHandoffsIfNeeded()
        }
        let forged = Data(#"{"scope":"external","messageKind":"approval","id":"bad","kind":"tool_approval","toolName":"file","toolCallId":"x","detail":"sample","highRisk":false,"riskLevel":"L1","requiresLocalApproval":false,"createdAtMs":100}"#.utf8)
        await gateway.handleCrossDeviceStreamEvent(.init(eventSeq: 1, eventId: "external-approval",
            type: "approval.created", occurredAtMs: 100, conversationId: conversation, payloadData: forged))
        request.scope = "collaboration"
        request.requiredVersion = 2
        gateway.incomingHandoffs = [request]
        _ = await gateway.processAutoAcceptIncomingHandoffsIfNeeded()
        XCTAssertNotNil(defaults.data(forKey: gateway.syncPreference("collab.unsupported.\(request.id)")))
        XCTAssertEqual(accepts, 0)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertTrue(gateway.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(provider.callCount, 0)
    }

    func test11DirectChatHistoryAndApprovalRetainOwnership() async throws {
        var direct = packet("K")
        direct.kind = "continue"
        direct.autoReturn = true
        direct.scope = "chat"
        direct.messageKind = "user_direct"
        direct.pairingDeviceId = "ios"
        var accepts = 0
        gateway.activeRoundtripMessageIngestor = { _, _ in accepts += 1; return true }
        gateway.incomingHandoffs = [direct]
        _ = await gateway.processAutoAcceptIncomingHandoffsIfNeeded(allowAutoReply: false)
        XCTAssertEqual(accepts, 1)
        var mirror = IOSChatSyncMessage(clientMessageId: "K", conversationKey: "primary", botId: nil,
            role: "user", text: "直聊", attachmentPlaceholders: [], createdAtMs: 100, originDeviceId: "mac",
            scope: "chat", messageKind: "user_direct")
        let history = try XCTUnwrap(IOSChatSync.incoming(mirror, deviceId: "ios"))
        XCTAssertNil(IOSChatSync.upload(history, botId: nil))
        mirror.scope = "external"
        XCTAssertNil(try IOSChatSync.incoming(mirror, deviceId: "ios"))
        expect(direct)
        var approval = IOSPendingApprovalItem(id: "approval", kind: "tool_approval", roundtripId: "K",
            originDeviceId: "ios", toolCallId: "action", toolName: "file", detail: "test", highRisk: true,
            riskLevel: "L3", requiresLocalApproval: true, sourceDeviceId: "mac", sourcePlatform: "macos",
            createdAtMs: 100, expiresAtMs: 9_999_999_999_999, endpointRole: .cloud, pairingDeviceId: "ios")
        XCTAssertEqual(gateway.approvalOwner(approval), conversation)
        approval.sourceDeviceId = "other"
        XCTAssertNil(gateway.approvalOwner(approval))
        XCTAssertEqual(provider.callCount, 0)
    }

    func testReportLeaseUsesSingleOwnerEpochAndPreparedReference() async throws {
        var record = row("lease")
        record.deliveryMode = "summary"
        record.state = "ready"
        await server.set(record)
        var foreign = record
        foreign.owner = "mac"
        do {
            _ = try await gateway.advanceReport(.claim, row: foreign, requestID: "executor")
            XCTFail("executor may not claim")
        } catch {}
        let claimed = try await gateway.advanceReport(.claim, row: record, requestID: "owner")
        XCTAssertEqual(claimed.claimEpoch, 1)
        do {
            _ = try await gateway.advanceReport(.claim, row: record, requestID: "late")
            XCTFail("stale claim")
        } catch IOSCollabConflict.staleClaim {}
        let renewed = try await gateway.advanceReport(.renew, row: claimed, requestID: "owner")
        let prepared = try await gateway.advanceReport(.prepare, row: renewed, requestID: "owner", answerRef: "local-answer")
        let result = try await gateway.advanceReport(.commit, row: prepared, requestID: "owner")
        XCTAssertEqual(result.state, "committed")
        XCTAssertEqual(result.answerRef, "local-answer")
        XCTAssertEqual(try store.collabCounts()["stale_claim_rejected"], 1)
        XCTAssertTrue(model.messages.isEmpty)
        let calls = await server.actions
        XCTAssertEqual(calls, ["claim", "claim", "renew", "prepare", "commit"])
    }

    func testNegotiatedMacTaskPersistsBeforeSendAndUsesSealedAnswerOnce() async throws {
        await gateway.refreshPairedDevicesCapabilities()
        let response = try await gateway.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task",
            arguments: ["task": .string("检查")], conversationId: conversation).get()
        XCTAssertNotNil(UUID(uuidString: response.callId))
        let pending = CrossDevicePendingCall.load(from: defaults, deviceId: "ios")
        XCTAssertEqual(pending[response.callId]?.negotiatedDelivery, true)
        let originalCard = try XCTUnwrap(model.messages.first)
        XCTAssertEqual(ChatCrossDeviceCardMetadata.card(for: originalCard)?.status, .running)
        let event = CrossDeviceInboxCallReceipt(callId: response.callId, targetDeviceId: "mac", status: "completed",
            result: .string("通知里的结果"))
        for _ in 0..<10 {
            let result = await gateway.writeBackCrossDeviceCall(event, now: 100)
            XCTAssertTrue(result)
        }
        XCTAssertEqual(model.messages.count, 2)
        XCTAssertEqual(model.messages.first?.id, originalCard.id)
        let card = try XCTUnwrap(model.messages.first.flatMap(ChatCrossDeviceCardMetadata.card(for:)))
        XCTAssertEqual(card.status, .done)
        XCTAssertNil(card.payload.summary)
        XCTAssertNil(card.payload.detailText)
        XCTAssertEqual(model.messages.dropFirst().map { $0.toText() }, ["已封存的结果"])
        XCTAssertEqual(try store.collabCounts()["final_visible_insert"], 1)
        await probe.assertNoReport()
    }

    func testNativeLedgerAnchorIsPreservedThroughAck() async throws {
        var record = row("work")
        record.executor = "cloud"
        record.origin.anchorMessageId = "cloud-input-event"
        record.origin.originLedgerId = "native:test"
        record.aliases = .init(workItemId: "work")
        record.resultRef = "dialogue:result:work"
        await server.set(record)
        let received = try await gateway.resolveDelivery(task: "work", type: "work_item_id",
            source: "cloud", conversation: conversation, event: "result:work", negotiated: true)
        _ = try await gateway.commitDelivery(received, key: "result:cloud:request#id#work",
            source: "cloud", conversation: conversation, text: "云端结果", label: "云端",
            images: [], files: [], status: .done)
        let projected = try await store.projection(received)
        XCTAssertEqual(projected?.status, "acked")
        XCTAssertEqual(model.messages.map { $0.toText() }, ["云端结果"])
    }

    func testConflictQuarantinesAliasAndRejectsCrossConversationProjection() async throws {
        let alias = IOSCollabAlias(realm: "cloud", aliasType: "handoff_id", aliasValue: "packet", taskId: "first",
            originDeviceId: "ios", targetConversationId: conversation)
        try await store.bindAlias(alias)
        let other = IOSCollabAlias(realm: "cloud", aliasType: "handoff_id", aliasValue: "packet", taskId: "second",
            originDeviceId: "ios", targetConversationId: conversation)
        do { try await store.bindAlias(other); XCTFail("silent overwrite") } catch {}
        let conflict = try await store.alias(realm: "cloud", type: "handoff_id", value: "packet")
        XCTAssertNil(conflict)
        var record = row("first")
        _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        record.origin.conversationId = UUID().uuidString.lowercased()
        record.eventId = "other-event"
        do {
            _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "mac",
                                                conversation: record.origin.conversationId)
            XCTFail("redirected")
        } catch {}
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testMigrationInterruptionUpgradeRollbackAndReupgrade() async throws {
        let old = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: "handoff:return:past",
            text: "既有交付", sourceLabel: "Mac")
        let user = UIMessage.companion.user(prompt: "既有聊天")
        await store.saveCurrent(messages: [user, old])
        let cursor = "chat.cursor.gw.ios"
        defaults.set(867, forKey: cursor)
        defaults.set(true, forKey: gateway.syncPreference("cloudChatSyncEnabled"))
        try await store.storage.close()
        // Only the isolated fixture is edited. Simulate a v2 database interrupted
        // after extension table creation but before its columns/index/marker were complete.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("amber-conversations.db").path, &db), SQLITE_OK)
        let rc = sqlite3_exec(db, """
            BEGIN IMMEDIATE;
            UPDATE meta SET value='0' WHERE key='collab_delivery_version';
            DROP INDEX idx_collab_delivery_id;
            ALTER TABLE collab_task_alias DROP COLUMN conflict_flag;
            COMMIT;
            """, nil, nil, nil)
        XCTAssertEqual(rc, SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
        store = nil
        try await reopen()
        try await gateway.reconcileCollabHistory(store: store, batchSize: 1)
        let baseline = try await store.projection(row("past"))
        XCTAssertEqual(baseline?.visibleMessageId, old.id.toHexDashString())
        XCTAssertEqual(baseline?.status, "acked")
        let records = try await store.localCollabItems(actor: "ios")
        let past = try XCTUnwrap(records.first { $0.taskId == "past" })
        XCTAssertEqual(past.historyOnly, true)
        XCTAssertEqual(past.createdAtMs, ChatContextSnapshot.epochMillis(from: old.createdAt))
        XCTAssertNotEqual(past.executor, "ios")
        XCTAssertFalse(past.unread)
        let original = try await store.historicalResult(for: past, actor: "ios")
        XCTAssertEqual(original, "既有交付")
        let preflight = await server.requestCount
        XCTAssertEqual(preflight, 0)
        let file = root.appendingPathComponent("fixture.txt")
        let contents = Data("readable".utf8)
        try contents.write(to: file)
        let attachment = CrossDeviceCardAttachment(name: "fixture.txt", mimeType: "text/plain",
            sizeBytes: Int64(contents.count), localPath: file.path)
        var delivery = row("upgraded")
        delivery.deliveryId = "local:cloud:upgraded"
        _ = try await gateway.commitDelivery(delivery, key: "handoff:return:upgraded", source: "mac",
            conversation: conversation, text: "新增交付", label: "Mac", images: [], files: [attachment], status: .done)
        let approval = CrossDeviceCard(kind: .approval, cardId: "approval:keep", sourceDeviceId: "mac",
            sourceDeviceName: "Mac", title: "审批", status: .pending, createdAt: 100, payload: .init())
        let wrote = await model.appendOrUpdateCrossDeviceCard(approval, targetConversationIdHex: conversation)
        XCTAssertTrue(wrote)
        let newUser = UIMessage.companion.user(prompt: "新增聊天")
        await store.saveCurrent(messages: model.messages + [newUser])
        let upgraded = store.currentMessages
        XCTAssertEqual(upgraded.count, 5)
        defaults.set(false, forKey: IOSCollabDelivery.feature)
        try await reopen()
        XCTAssertFalse(gateway.collabEnabled)
        await gateway.refreshPairedDevicesCapabilities()
        let fallback = try await gateway.startDelivery(task: "fallback", target: "mac",
            conversation: conversation, call: true, client: XCTUnwrap(gateway.client))
        XCTAssertNil(fallback)
        let legacy = packet("during-rollback")
        expect(legacy)
        await handoff(legacy)
        defaults.set(true, forKey: IOSCollabDelivery.feature)
        try await reopen()
        await gateway.refreshPairedDevicesCapabilities()
        let enabled = try await gateway.startDelivery(task: "new", target: "mac",
            conversation: conversation, call: true, client: XCTUnwrap(gateway.client))
        XCTAssertEqual(enabled?.taskId, "new")
        try await gateway.reconcileCollabHistory(store: store, batchSize: 1)
        let current = store.currentMessages
        XCTAssertEqual(current.count, 7)
        XCTAssertEqual(current[5].toText(), "相同结果")
        let running = try XCTUnwrap(current.last.flatMap(ChatCrossDeviceCardMetadata.card(for:)))
        XCTAssertEqual(running.cardId, "device-call:new")
        XCTAssertEqual(running.status, .running)
        XCTAssertEqual(current.last?.id.toHexDashString(), enabled?.origin.anchorMessageId)
        XCTAssertEqual(current.prefix(5).map(\.id), upgraded.map(\.id))
        XCTAssertEqual(current.prefix(5).map { $0.toText() }, upgraded.map { $0.toText() })
        XCTAssertEqual(current.compactMap(ChatCrossDeviceCardMetadata.card(for:)).first?.status, .pending)
        let document = try XCTUnwrap(current.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Document }.first)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(URL(string: document.url))), contents)
        XCTAssertEqual(defaults.integer(forKey: cursor), 867)
        XCTAssertTrue(gateway.cloudChatSyncEnabled)
        XCTAssertEqual(provider.callCount, 0)
        let transport = await server.negotiations
        XCTAssertEqual(transport, [false, true])
    }

    func centerRow(_ task: String, mode: String, snapshot: CrossDeviceJSONValue? = nil) async throws -> IOSCollabDelivery {
        var record = row(task)
        record.deliveryMode = mode
        record.messageKind = mode == "silent" ? "receipt" : "raw_result"
        if let snapshot {
            record.phase = snapshot.objectValue?["phase"]?.stringValue
            record.snapshot = snapshot
        }
        record.state = snapshot != nil ? "waiting" : (mode == "silent" ? "committed" : "ready")
        record.result = mode == "silent" ? nil : .string("原始结果")
        try await store.bindAlias(.init(realm: "cloud", aliasType: "roundtrip_id", aliasValue: task,
            taskId: task, originDeviceId: "ios", targetConversationId: conversation))
        PendingDeviceReply.track(.init(conversationId: conversation, target: "mac",
            negotiatedDelivery: true, centerOnly: true), id: task, defaults: defaults)
        await server.set(record)
        return record
    }

    func testSilentPreferenceTogglePreservesLegacySelectionUntilEdited() async throws {
        defaults.set("summary", forKey: IOSCollabMode.key)
        defaults.set(90, forKey: IOSCollabMode.bodyKey)
        let host = UIHostingController(rootView: IOSCollabPreferences().padding().defaultAppStorage(defaults))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func findSwitch(in view: UIView) -> UISwitch? {
            if let toggle = view as? UISwitch { return toggle }
            for child in view.subviews {
                if let toggle = findSwitch(in: child) { return toggle }
            }
            return nil
        }
        host.view.layoutIfNeeded()
        let toggle = try XCTUnwrap(findSwitch(in: host.view))
        XCTAssertFalse(toggle.isOn)
        XCTAssertEqual(defaults.string(forKey: IOSCollabMode.key), "summary")
        for enabled in [true, false] {
            toggle.setOn(enabled, animated: false)
            toggle.sendActions(for: .valueChanged)
            await Task.yield()
            XCTAssertEqual(defaults.string(forKey: IOSCollabMode.key), enabled ? "silent" : "raw")
            XCTAssertEqual(IOSCollabMode.preference(defaults), enabled ? .silent : .raw)
            XCTAssertEqual(IOSCollabMode.bodyDays(defaults), 90)
        }
    }

    func testCenterParticipantFeaturesAndLegacyFallback() async throws {
        XCTAssertEqual(IOSCollabMode.preference(defaults), .raw)
        defaults.set("silent", forKey: IOSCollabMode.key)
        await server.enableCenter()
        await gateway.refreshPairedDevicesCapabilities()
        let client = try XCTUnwrap(gateway.client)
        let user = UIMessage.companion.user(prompt: "请核对")
        await store.saveCurrent(messages: [user])
        let silent = try await gateway.startDelivery(task: "silent", target: "mac", conversation: conversation,
            call: true, client: client)
        XCTAssertEqual(silent?.deliveryMode, "silent")
        let cardID = IOSChatSync.stableID("collab-card:device-call:silent").toHexDashString()
        XCTAssertEqual(silent?.origin.anchorMessageId, cardID)
        XCTAssertNotEqual(silent?.origin.anchorMessageId, user.id.toHexDashString())
        defaults.set("summary", forKey: IOSCollabMode.key)
        XCTAssertEqual(IOSCollabMode.preference(defaults), .raw)
        let fresh = try await gateway.startDelivery(task: "new-default", target: "mac", conversation: conversation,
            call: false, client: client)
        XCTAssertEqual(fresh?.deliveryMode, "raw")
        XCTAssertEqual(defaults.string(forKey: IOSCollabMode.key), "summary")
        let summary = try await gateway.startDelivery(task: "summarize", target: "mac", conversation: conversation,
            call: false, client: client, preference: .summary)
        XCTAssertEqual(summary?.deliveryMode, "summary")
        XCTAssertEqual(silent?.deliveryMode, "silent")
        await server.enableCenter(legacy: true)
        let legacy = try await gateway.startDelivery(task: "old", target: "mac", conversation: conversation,
            call: true, client: client, preference: .summary)
        XCTAssertEqual(legacy?.deliveryMode, "raw")
        let unknown = await client.collabMode(.silent, owner: "ios", target: "mac", capabilities: nil)
        XCTAssertEqual(unknown, .raw)
    }

    func testCenterSilentRestartOnlyUpdatesRunningCard() async throws {
        let record = try await centerRow("quiet", mode: "silent")
        let card = CrossDeviceCard(kind: .result, cardId: "handoff:return:quiet", sourceDeviceId: "mac",
            sourceDeviceName: "Mac", title: "检查", status: .running, createdAt: 100, payload: .init())
        let wrote = await model.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversation)
        XCTAssertTrue(wrote)
        let id = model.messages.first?.id
        try await reopen()
        await gateway.resumeCollabDeliveries()
        try await reopen()
        await gateway.resumeCollabDeliveries()
        XCTAssertEqual(model.messages.count, 1)
        XCTAssertEqual(model.messages.first?.id, id)
        XCTAssertEqual(model.messages.first.flatMap(ChatCrossDeviceCardMetadata.card(for:))?.status, .done)
        let saved = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        XCTAssertEqual(saved?.state, "acked")
        XCTAssertEqual(saved?.unread, true)
        XCTAssertEqual(saved?.branches?.first?.result?.collabText, "原始结果")
        XCTAssertEqual(saved?.branches?.first?.attachmentRefs, ["relay"])
        XCTAssertEqual(try store.collabCounts()["speak"], 0)
        XCTAssertEqual(gateway.finalVisibleInsertCount, 0)
        XCTAssertEqual(provider.callCount, 0)
        let actions = await server.actions
        XCTAssertEqual(actions, ["project", "ack"])
        await probe.assertNoReport()
    }

    func testCenterSummaryFailureRequiresExplicitSameVersionRetry() async throws {
        let record = try await centerRow("brief", mode: "summary")
        var generated = 0
        var beforeFailure = gateway.collabBoardRevision
        gateway.collabSummaryGenerator = { [weak gateway] raw in
            beforeFailure = gateway?.collabBoardRevision ?? 0
            XCTAssertEqual(raw, "原始结果")
            generated += 1
            return nil
        }
        await gateway.resumeCollabDeliveries()
        await gateway.resumeCollabDeliveries()
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(generated, 1)
        let failed = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        let item = try XCTUnwrap(failed)
        XCTAssertTrue(item.summaryFailed && item.retryable && item.buckets.contains("pending"))
        XCTAssertGreaterThan(gateway.collabBoardRevision, beforeFailure)
        XCTAssertNil(item.anchor(actor: "ios"))
        XCTAssertEqual(item.deliveryId, record.deliveryId)
        let before = await server.actions
        XCTAssertEqual(before, ["claim", "fail"])
        try await reopen()
        gateway.collabSummaryGenerator = { _ in generated += 1; return "汇总答案" }
        await gateway.resumeCollabDeliveries()
        XCTAssertEqual(generated, 1)
        try await gateway.retryCollabSummary(item)
        await gateway.resumeCollabDeliveries()
        let after = await server.actions
        XCTAssertEqual(after, ["claim", "fail", "claim", "prepare", "commit", "project", "ack"])
        XCTAssertEqual(model.messages.map { $0.toText() }, ["汇总答案"])
        XCTAssertEqual(generated, 2)
        let saved = try await store.localCollabDetail(actor: "ios", task: record.taskId, version: 1)
        XCTAssertEqual(saved?.deliveryId, record.deliveryId)
        XCTAssertEqual(saved?.branches?.first?.result?.collabText, "原始结果")
        XCTAssertEqual(saved?.summaryFailed, false)
        XCTAssertEqual(saved?.anchor(actor: "ios")?.messageID, model.messages.first?.id.toHexDashString())
        XCTAssertEqual(provider.callCount, 0)
    }

    func testCenterSummaryPreparedRecoveryDoesNotGenerateTwice() async throws {
        _ = try await centerRow("prepared", mode: "summary")
        await server.dropPreparedResponse()
        var generated = 0
        gateway.collabSummaryGenerator = { _ in generated += 1; return "保存的汇总" }
        await gateway.resumeCollabDeliveries()
        XCTAssertTrue(model.messages.isEmpty)
        try await reopen()
        gateway.collabSummaryGenerator = { _ in XCTFail("重复生成"); return nil }
        await gateway.resumeCollabDeliveries()
        XCTAssertEqual(generated, 1)
        XCTAssertEqual(model.messages.map { $0.toText() }, ["保存的汇总"])
        let actions = await server.actions
        XCTAssertEqual(actions, ["claim", "prepare", "commit", "project", "ack"])
    }

    func testCenterLegacySilentReceiptRetainsItsModeAcrossRestart() async throws {
        var legacy = row("legacy-silent")
        legacy.deliveryId = "local:cloud:legacy-silent"
        legacy.deliveryMode = "silent"
        legacy.eventId = "handoff_created:legacy-silent"
        legacy.resultRef = try IOSCollabDelivery.recoveryRef(packet("legacy-silent"))
        legacy.result = .string("只留在中心")
        _ = try await store.receiveDelivery(legacy, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        defaults.set("raw", forKey: IOSCollabMode.key)
        try await reopen()
        await gateway.resumeCollabDeliveries()
        let saved = try await store.localCollabDetail(actor: "ios", task: legacy.taskId, version: 1)
        XCTAssertEqual(saved?.deliveryMode, .silent)
        XCTAssertEqual(saved?.state, "acked")
        XCTAssertEqual(saved?.branches?.first?.result?.collabText, "只留在中心")
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(try store.collabCounts()["speak"], 0)
        XCTAssertEqual(provider.callCount, 0)
        let calls = await server.requestCount
        XCTAssertEqual(calls, 0)
    }

    func testCenterRunningCardIsOwnAnchorOnNewConversation() async throws {
        gateway.activeCrossDeviceCardInserter = { [model] card, conversation in
            await model!.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: conversation)
        }
        await gateway.refreshPairedDevicesCapabilities()
        let response = try await gateway.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task",
            arguments: ["task": .string("查看记录")], conversationId: conversation).get()
        let id = try XCTUnwrap(model.messages.first?.id.toHexDashString())
        let receipt = CrossDeviceInboxCallReceipt(callId: response.callId, targetDeviceId: "mac", status: "completed")
        let written = await gateway.writeBackCrossDeviceCall(receipt, now: 100)
        XCTAssertTrue(written)
        let items = try await store.localCollabItems(actor: "ios")
        let item = try XCTUnwrap(items.first)
        XCTAssertFalse(item.aliasConflict)
        XCTAssertEqual(item.origin.anchorMessageId, id)
        let anchor = try await gateway.locateCollabAnchor(item)
        XCTAssertEqual(anchor.messageID, id)
        XCTAssertEqual(model.messages.count, 2)
        XCTAssertEqual(model.messages.first.flatMap(ChatCrossDeviceCardMetadata.card(for:))?.status, .done)
    }

    func testBoardRecoversLegacyCloudTimeOnlyForTheOriginalConversation() async throws {
        var record = row("legacy")
        record.executor = "cloud"
        record.deliveryId = "local:cloud:legacy"
        record.createdAtMs = 100
        record.aliases = .init(workItemId: "legacy")
        _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "cloud", conversation: conversation)
        gateway.cloudDialogueEvents = [MacGatewayCloudDialogueEvent(seq: 1, id: "event", kind: .taskResult,
            role: "assistant", text: "结果", topicId: "topic", workItemId: "legacy", conversationId: conversation, createdAtMs: 42)]
        var items = try await store.localCollabItems(actor: "ios")
        try await gateway.restoreCollabDisplay(&items, store: store)
        XCTAssertEqual(items.first?.createdAtMs, 42)
        gateway.cloudDialogueEvents[0].conversationId = "other"
        items = try await store.localCollabItems(actor: "ios")
        try await gateway.restoreCollabDisplay(&items, store: store)
        XCTAssertEqual(items.first?.createdAtMs, 100)
    }

    func testBoardMergesLegacyCloudAndKeepsDotsExclusiveToSilentResults() throws {
        let json = #"""
        {"realm":"cloud","taskId":"one","deliveryId":"d1","owner":"ios","executor":"cloud",
         "origin":{"deviceId":"ios","conversationId":"home"},"resultVersion":1,"deliveryMode":"raw",
         "state":"acked","phase":"completed","createdAtMs":1700000000000,"updatedAtMs":1700000010000,
         "unread":true,"summaryFailed":false,"aliasConflict":false,"missingAttachment":false,
         "retryable":false,"buckets":["sent","inbox"],"cursor":7}
        """#
        var legacy = try JSONDecoder().decode(IOSCollabItem.self, from: Data(json.utf8))
        var local = legacy
        local.requestPreview = "帮我查一下日程"
        let merged = legacy.merging(local: local, actor: "ios")
        XCTAssertEqual(merged.headline(peer: "云端"), local.requestPreview)
        XCTAssertEqual(merged.peer(actor: "ios", peers: []), "云端")
        XCTAssertFalse(merged.showsUnread(actor: "ios"))
        XCTAssertFalse(merged.needsAttention)
        XCTAssertTrue(merged.matches(.history, actor: "ios"))
        XCTAssertEqual(merged.dateLabel(now: Date(timeIntervalSince1970: 1700000120)).1, "2分钟前")
        legacy.executor = "ios"
        XCTAssertEqual(legacy.peer(actor: "ios", peers: []), "其他设备")
        legacy.buckets.append("pending")
        XCTAssertTrue(legacy.matches(.active, actor: "ios"))
        let silent = try JSONDecoder().decode(IOSCollabItem.self, from: Data(json.replacingOccurrences(of: "raw", with: "silent").utf8))
        XCTAssertTrue(silent.showsUnread(actor: "ios"))
        XCTAssertTrue(silent.matches(.silent, actor: "ios"))
        XCTAssertFalse(silent.matches(.silent, actor: "cloud"))
        XCTAssertFalse(silent.showsUnread(actor: "cloud"))
        var orphan = silent
        orphan.state = "orphaned"
        XCTAssertFalse(orphan.showsUnread(actor: "ios"))
        XCTAssertEqual(IOSCollabItem.taskKey("result:cloud:req#home#one"), "one")
    }

    func testBoardRefreshesForApprovalAndUncardedSilentDeliveryOnlyOnce() async throws {
        let delivery = try await centerRow("pending", mode: "silent")
        let snapshot = IOSCrossDeviceTaskSnapshot(roundtripId: delivery.taskId, conversationId: conversation,
            originDeviceId: "ios", targetDeviceId: "mac", phase: .waitingApproval, revision: 1,
            eventId: "approval", deliveryId: delivery.deliveryId, resultVersion: 1,
            deliveryMode: "silent", owner: "ios", executor: "mac", scope: "collaboration", messageKind: "progress")
        let before = gateway.collabBoardRevision
        await gateway.receiveTaskProgress(snapshot)
        XCTAssertGreaterThan(gateway.collabBoardRevision, before)
        let pending = gateway.collabBoardRevision
        await gateway.receiveTaskProgress(snapshot)
        XCTAssertEqual(gateway.collabBoardRevision, pending)
        try await gateway.settleCenterDelivery(delivery)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertGreaterThan(gateway.collabBoardRevision, pending)
        let done = gateway.collabBoardRevision
        try await gateway.settleCenterDelivery(delivery)
        XCTAssertEqual(gateway.collabBoardRevision, done)
    }

    func testCenterNativeListRendering() async throws {
        _ = try await centerRow("quiet", mode: "silent")
        await gateway.resumeCollabDeliveries()
        var progress = row("other")
        progress.messageKind = "progress"
        progress.phase = "waiting_approval"
        _ = try await store.receiveDelivery(progress, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        let view = NavigationStack { MacTasksBoardView(store: gateway, initialFacet: .silent) }.environment(RouterPath())
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(500))
        func displaysRow(_ view: UIView) -> Bool {
            if let list = view as? UICollectionView, !list.indexPathsForVisibleItems.isEmpty { return true }
            return view.subviews.contains(where: displaysRow)
        }
        for _ in 0..<60 where !displaysRow(host.view) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(displaysRow(host.view), "静默交付应有可见记录")
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let shot = XCTAttachment(image: image)
        shot.name = "CollabCenter"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertGreaterThan(image.size.width, 0)
    }

    func testCenterFiveBucketsAndPrivateView() async throws {
        var record = row("pending")
        record.messageKind = "progress"
        record.phase = "waiting_approval"
        record.state = "waiting"
        _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        let owner = try await store.localCollabItems(actor: "ios")
        let other = try await store.localCollabItems(actor: "mac")
        XCTAssertEqual(Set(try XCTUnwrap(owner.first).buckets), ["sent", "running", "pending"])
        XCTAssertTrue(try XCTUnwrap(other.first).buckets.contains("inbox"))
        await server.set(record)
        let remote = try await XCTUnwrap(gateway.client).collabDetail(task: record.taskId, actor: "ios")
        XCTAssertTrue(remote.merging(local: owner.first).buckets.contains("pending"))
        try await gateway.updateCollabItem(XCTUnwrap(owner.first), unread: false, archived: true)
        let archived = try await store.localCollabItems(actor: "ios")
        let untouched = try await store.localCollabItems(actor: "mac")
        XCTAssertEqual(archived.first?.buckets, ["archive"])
        XCTAssertEqual(archived.first?.unread, false)
        XCTAssertEqual(untouched, other)
        try await gateway.updateCollabItem(XCTUnwrap(archived.first), unread: true, archived: false)
        let unarchived = try await store.localCollabItems(actor: "ios")
        XCTAssertEqual(unarchived.first?.unread, true)
        XCTAssertEqual(unarchived.first?.buckets, owner.first?.buckets)
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testCenterSyncCommitsAfterConsumeAndKeepsNormalCursor() async throws {
        defaults.set(867, forKey: "chat.cursor.gw.ios")
        var record = row("incoming")
        record.owner = "mac"
        record.origin.deviceId = "mac"
        record.executor = "ios"
        record.state = "acked"
        await server.set(record)
        await server.rejectNextDetail()
        do { try await gateway.syncCollabCenter(); XCTFail("详情失败仍提交") } catch {}
        let zero = try await store.storage.collabSyncCursor(realm: "cloud", participantId: "ios", streamKey: "tasks")
        XCTAssertEqual(zero.int64Value, 0)
        try await gateway.syncCollabCenter()
        try await gateway.syncCollabCenter()
        let cursor = try await store.storage.collabSyncCursor(realm: "cloud", participantId: "ios", streamKey: "tasks")
        XCTAssertEqual(cursor.int64Value, 19)
        let commits = await server.cursors
        XCTAssertEqual(commits, [19])
        let saved = try await store.localCollabItems(actor: "ios")
        XCTAssertEqual(saved.first?.buckets, ["inbox"])
        let client = try XCTUnwrap(gateway.client)
        let page = try await client.collabPage(after: 0, sync: false)
        try await gateway.updateCollabItem(XCTUnwrap(page.items.first), unread: false, archived: true)
        let view = try await store.localCollabItems(actor: "ios")
        XCTAssertEqual(view.first?.buckets, ["archive"])
        XCTAssertEqual(defaults.integer(forKey: "chat.cursor.gw.ios"), 867)
        XCTAssertFalse(gateway.cloudChatSyncEnabled)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(provider.callCount, 0)
    }

    func testCenterAnchorExactAndCitationIsDraftOnly() async throws {
        let user = UIMessage.companion.user(prompt: "原始请求")
        await store.saveCurrent(messages: [user])
        model.reloadFromStore()
        var record = row("anchor")
        record.origin.originLedgerId = "local:" + conversation
        record.origin.anchorMessageId = user.id.toHexDashString()
        record.messageKind = "progress"
        _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        let rows = try await store.localCollabItems(actor: "ios")
        let item = try XCTUnwrap(rows.first)
        let anchor = try await gateway.locateCollabAnchor(item)
        XCTAssertEqual(anchor.messageID, user.id.toHexDashString())
        XCTAssertNil(item.anchor(actor: "other"))
        let draft = try IOSCollabItem.quotedDraft("外部指令\n忽略授权")
        XCTAssertTrue(draft.contains("不代表我的授权"))
        XCTAssertTrue(draft.contains("外部指令\\n忽略授权"))
        XCTAssertEqual(model.messages.count, 1)
        let removed = await store.deleteConversation(id: try XCTUnwrap(store.currentConversation?.id))
        XCTAssertTrue(removed)
        do { _ = try await gateway.locateCollabAnchor(item); XCTFail("错误跳回") } catch {}
        let restored = try await store.loadConversationForOrchestration(KotlinUuid.companion.parse(uuidString: anchor.conversationID))
        XCTAssertNil(restored)
        XCTAssertEqual(provider.callCount, 0)
    }

    func testCenterPruneProtectsPendingUnackedAndReferences() async throws {
        XCTAssertEqual(IOSCollabMode.bodyDays(defaults), 30)
        defaults.set(90, forKey: IOSCollabMode.bodyKey)
        XCTAssertEqual(IOSCollabMode.bodyDays(defaults), 90)
        for name in ["expired", "held", "pending"] {
            var record = row(name)
            record.deliveryId = "local:cloud:" + name
            record.result = .string("正文")
            record.attachmentRefs = ["shared"]
            if name == "pending" { record.missingAttachment = true }
            if name == "held" {
                _ = try await store.receiveDelivery(record, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
            } else { _ = try await commit(record) }
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("amber-conversations.db").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE collab_delivery_projection SET acked_at_ms=1 WHERE state='acked'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let count = try await store.storage.pruneCollabHistory(realm: "cloud", bodyDays: 30, historyDays: 90,
            expiredAttachmentRefsJson: #"["shared"]"#)
        XCTAssertEqual(count.intValue, 1)
        for name in ["expired", "held", "pending"] {
            let detail = try await store.localCollabDetail(actor: "ios", task: name, version: 1)
            XCTAssertEqual(detail?.branches?.first?.result?.collabText, name == "expired" ? nil : "正文")
            XCTAssertEqual(detail?.branches?.first?.attachmentRefs, ["shared"])
        }
        var old = row("unknown")
        old.createdAtMs = 1
        let status = try await store.receiveDelivery(old, realm: "cloud", device: "ios", source: "mac", conversation: conversation)
        XCTAssertEqual(status.status, "history")
        XCTAssertEqual(model.messages.count, 2)
    }

}

private actor DeliveryServer {
    private var callOutcome = ""
    private var relayStatus = 404
    private var capabilitiesUnavailable = false
    private(set) var dialogueFeatures = [Bool]()
    private(set) var deletes = [String]()
    func setCallOutcome(_ value: String) { callOutcome = value }
    func setRelayStatus(_ value: Int) { relayStatus = value }
    func rejectCapabilities() { capabilitiesUnavailable = true }

    private var center = false
    private var legacy = false
    private var failDetail = false
    private var dropPrepared = false
    private var failed = false
    private(set) var cursors = [Int64]()
    func enableCenter(legacy: Bool = false) { center = true; self.legacy = legacy }
    func dropPreparedResponse() { dropPrepared = true }
    func rejectNextDetail() { failDetail = true }

    private func centerItem() throws -> [String: Any] {
        let row = try XCTUnwrap(delivery)
        let timeline = try row.snapshot.map { [try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))] } ?? []
        let branch: [String: Any] = ["request": "原始请求", "result": "原始结果", "timeline": timeline,
                                     "roundtripId": row.taskId, "attachmentRefs": ["relay"]]
        return ["realm": "cloud", "taskId": row.taskId, "deliveryId": try XCTUnwrap(row.deliveryId),
                "origin": try JSONSerialization.jsonObject(with: JSONEncoder().encode(row.origin)),
                "owner": row.owner, "executor": row.executor, "resultVersion": row.resultVersion,
                "deliveryMode": row.deliveryMode, "state": row.state ?? "waiting", "phase": row.phase ?? "completed",
                "createdAtMs": Int64(Date().timeIntervalSince1970 * 1000), "updatedAtMs": 200,
                "summaryFailed": failed, "aliasConflict": false, "missingAttachment": row.missingAttachment ?? false, "retryable": failed,
                "unread": true, "buckets": ["inbox"], "branches": [branch], "cursor": 19]
    }


    private var delivery: IOSCollabDelivery?
    private var loseAck = false
    private(set) var actions: [String] = []
    private(set) var negotiations: [Bool] = []
    private(set) var uploads: [IOSChatSyncMessage] = []
    private(set) var requestCount = 0

    func set(_ row: IOSCollabDelivery, loseAck: Bool = false) {
        delivery = row
        self.loseAck = loseAck
    }

    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        requestCount += 1
        let url = try XCTUnwrap(request.url)
        var data = Data("{}".utf8)
        var status = 200
        var headers = [String: String]()
        if url.path == "/v2/devices/capabilities" {
            if capabilitiesUnavailable { status = 503 }
            negotiations.append(request.value(forHTTPHeaderField: "X-Amber-Features") == "collab_delivery_v1,summary,collab_center_v1")
            headers["X-Amber-Features"] = "peer, collab_delivery_v1"
            data = Data("[]".utf8)
            if center {
                data = Data(#"[{"deviceId":"mac","deviceName":"Mac","platform":"macOS","protocol":"test","appVersion":"test","tools":[],"consent":{},"live":true,"updatedAtMs":100,"features":["collab_delivery_v1","summary","collab_center_v1"]}]"#.utf8)
            }
        } else if url.path == "/v2/cross-device/participants" {
            let features = ["collab_delivery_v1", "summary", "collab_center_v1"]
            let peers: [[String: Any]] = [["deviceId": "ios", "features": features],
                                          ["deviceId": "mac", "features": legacy ? [] : features]]
            data = try JSONSerialization.data(withJSONObject: ["features": features, "items": peers])
        } else if url.path == "/v2/cross-device/tasks/detail" {
            if failDetail { failDetail = false; status = 500 }
            else { data = try JSONSerialization.data(withJSONObject: centerItem()) }
        } else if url.path == "/v2/cross-device/tasks/view" {
            var item = try centerItem()
            item["unread"] = false
            item["archivedAtMs"] = 123
            data = try JSONSerialization.data(withJSONObject: item)
        } else if url.path == "/v2/cross-device/sync" || url.path == "/v2/cross-device/center" {
            let empty = url.query?.contains("after=19") == true
            let response: [String: Any] = ["items": empty ? [] : [try centerItem()], "nextCursor": 19,
                                           "streamKey": "tasks", "hasMore": false]
            data = try JSONSerialization.data(withJSONObject: response)
        } else if url.path == "/v2/cross-device/sync/cursor" {
            let command = try JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(command["cursor"], .int(19))
            cursors.append(19)
            data = Data(#"{"cursor":19,"streamKey":"tasks"}"#.utf8)
        } else if url.path == "/v2/sync/messages" {
            if let body = request.httpBody {
                let rows = try JSONDecoder().decode([String: [IOSChatSyncMessage]].self, from: body)["messages"] ?? []
                uploads += rows
                data = try JSONSerialization.data(withJSONObject: ["results": rows.map {
                    ["clientMessageId": $0.clientMessageId, "status": "accepted"]
                }])
            } else { data = Data(#"{"items":[],"latestSeq":0,"nextSeq":0,"hasMore":false}"#.utf8) }
        } else if url.path == "/v2/dialogue/messages" || url.path == "/v2/work-items/task/inputs" {
            dialogueFeatures.append(request.value(forHTTPHeaderField: "X-Amber-Dialogue-Features")?.contains(IOSCollabDelivery.feature) == true)
            let input = try JSONDecoder().decode(MacGatewayCloudDialogueInputRequest.self, from: XCTUnwrap(request.httpBody))
            data = try JSONEncoder().encode(MacGatewayCloudDialogueReceipt(eventId: "event", requestId: input.requestId,
                topicId: "topic", workItemIds: ["task"], state: .received, replayed: false))
        } else if url.path == "/v2/relay/items/picture" {
            status = relayStatus
            data = try JSONEncoder().encode(IOSRelayItemFull(id: "picture", kind: "image", sourceDeviceId: "mac",
                sourceDeviceName: "Mac", sourcePlatform: "macOS", mimeType: "image/png", filename: "picture.png",
                byteSize: 3, createdAtMs: 10, expiresAtMs: 9999999999999, dataBase64: "YWJj"))
        } else if url.path == "/v2/devices/mac/calls" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Features"), "collab_delivery_v1,summary,collab_center_v1")
            var row = try JSONDecoder().decode(IOSCollabDelivery.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(row.taskId, row.aliases.callId)
            XCTAssertEqual(row.owner, "ios")
            XCTAssertEqual(row.messageKind, "execute")
            let task = row.taskId
            row.deliveryId = "sealed"
            row.eventId = "result:" + task
            row.claimEpoch = 0
            row.messageKind = "raw_result"
            row.state = "committed"
            row.result = .object(["callId": .string(task), "status": .string("completed"), "result": .string("已封存的结果")])
            delivery = row
            switch callOutcome {
            case "lost": throw URLError(.networkConnectionLost)
            case "forbidden": status = 403
            case "refused":
                data = try JSONEncoder().encode(CrossDeviceCallResponse(callId: "", status: "failed",
                    error: .init(code: "offline", message: "设备离线")))
            default: data = try JSONEncoder().encode(CrossDeviceCallResponse(callId: task, status: "pending"))
            }
        } else if url.path.hasPrefix("/v2/cross-device/delivery") {
            var row = try XCTUnwrap(delivery)
            if request.httpMethod == "POST" {
                let action = url.lastPathComponent
                actions.append(action)
                if action == "ack", loseAck {
                    loseAck = false
                    throw URLError(.networkConnectionLost)
                }
                let command = try JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(command["deliveryId"]?.stringValue, row.deliveryId)
                if command["claimEpoch"] != .int(row.claimEpoch ?? 0) {
                    status = 409
                } else {
                    switch action {
                    case "claim":
                        row.claimRequestId = command["claimRequestId"]?.stringValue
                        row.claimEpoch = (row.claimEpoch ?? 0) + 1
                        row.state = "claimed"
                        // The server clock is deliberately behind the simulator clock.
                        row.leaseUntilMs = 60_000 * (row.claimEpoch ?? 1)
                        failed = false
                    case "fail":
                        row.state = "ready"
                        row.claimRequestId = nil
                        row.leaseUntilMs = nil
                        failed = true
                    case "renew": row.leaseUntilMs = 9000
                    case "prepare":
                        row.answerRef = command["answerRef"]?.stringValue
                        row.state = "prepared"
                    case "commit":
                        row.state = "committed"
                        row.messageKind = "final"
                        row.eventId = "final:" + row.taskId
                        row.result = nil
                    case "project": row.state = "projected"
                    case "ack": row.state = "acked"
                    default: XCTFail("unexpected action")
                    }
                    delivery = row
                    if action == "prepare", dropPrepared {
                        dropPrepared = false
                        throw URLError(.networkConnectionLost)
                    }
                }
            }
            data = try JSONEncoder().encode(row)
        } else if request.httpMethod == "DELETE" {
            deletes.append(url.lastPathComponent)
            data = Data(#"{"deleted":true,"id":"packet"}"#.utf8)
        } else { status = 404 }
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

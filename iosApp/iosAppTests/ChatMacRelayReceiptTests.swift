import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ChatMacRelayReceiptTests: XCTestCase {
    func testMacReceiptReplacesRunningCardAndRetainsMessageIDAfterRestart() async throws {
        try await verifyWriteback(receiptFirst: false, failed: false)
        try await verifyWriteback(receiptFirst: false, failed: true)
    }

    func testMacReceiptBeforePostResponseIgnoresLateRunningCardAndReplay() async throws {
        try await verifyWriteback(receiptFirst: true, failed: false)
        try await verifyWriteback(receiptFirst: true, failed: true)
    }

    func testMacAcceptedKeepsOwnerAndOnlyFinalRawTextReplacesCard() async throws {
        try await verifyWriteback(receiptFirst: false, failed: false, acceptedFirst: true)
    }

    private func verifyWriteback(receiptFirst: Bool, failed: Bool, acceptedFirst: Bool = false) async throws {
        let suite = "ChatMacRelayReceiptTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let storage = IOSConversationStore(baseDirectory: directory)
        await storage.bootstrap()
        let id = try XCTUnwrap(storage.currentConversation?.id)
        let owner = id.toHexDashString()
        let question = UIMessage.companion.user(prompt: "检查项目")
        await storage.saveCurrent(messages: [question])
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: true)
        model.conversationStore = storage
        model.reloadFromStore()

        let gateway = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", token: "test",
            transport: { request, _ in
                let data = Data(#"{"callId":"call-36","status":"pending"}"#.utf8)
                return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        gateway.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", deviceId: "ios"),
            client: client
        )
        gateway.pairedDevicesCapabilities = [
            .init(deviceId: "mac", deviceName: "Mac", platform: "macos", protocol: "device-tool/1",
                  appVersion: "1", tools: ["mac_run_task"], consent: [:], live: true, updatedAtMs: 100)
        ]
        gateway.activeCrossDeviceAssistantMessageInserter = { key, text, source, _, _, destination in
            XCTAssertEqual(destination, owner)
            return await model.appendOrUpdateAttributedAssistantMessage(
                dedupeKey: key, text: text, sourceLabel: source, targetConversationIdHex: destination
            )
        }
        let expected = failed ? "检查失败" : "检查完成"
        let receipt = CrossDeviceInboxCallReceipt(
            callId: "call-36", status: failed ? "failed" : "completed",
            errorMessage: failed ? expected : nil, result: failed ? nil : (acceptedFirst ? .string(expected) : .object(["text": .string(expected)]))
        )
        let probe = DeviceReportProbe(model: model, store: gateway)
        let completed = CrossDeviceEventEnvelope(
            eventSeq: 1, eventId: "device_call_completed:call-36", type: "device_call.completed",
            occurredAtMs: 101, conversationId: owner,
            payloadData: Data(#"{"callId":"call-36","status":"completed","result":{"detailText":"检查完成"}}"#.utf8)
        )
        if receiptFirst {
            if failed { gateway.recentCallReceipts = [receipt] }
            else { await gateway.handleCrossDeviceStreamEvent(completed) }
        }
        let response = try await gateway.invokeRemoteDeviceCall(
            deviceId: "mac", tool: "mac_run_task", conversationId: owner
        ).get()
        let placeholder = CrossDeviceCard(
            kind: .result, cardId: "device-call:\(response.callId)", sourceDeviceId: "mac",
            sourceDeviceName: "Mac", title: "检查项目", status: .running, createdAt: 100, payload: .init()
        )
        if !receiptFirst {
            let inserted = await model.appendOrUpdateCrossDeviceCard(placeholder, targetConversationIdHex: owner)
            XCTAssertTrue(inserted)
        }
        XCTAssertEqual(model.messages.count, 2)
        let firstID = try XCTUnwrap(model.messages.last?.id)
        if acceptedFirst {
            let interim = CrossDeviceEventEnvelope(
                eventSeq: 1, eventId: "accepted", type: "device_call.completed", occurredAtMs: 100, conversationId: owner,
                payloadData: Data(#"{"callId":"call-36","status":"completed","phase":"completed","revision":1,"result":{"accepted":true,"summary":"正在检查"}}"#.utf8)
            )
            await gateway.handleCrossDeviceStreamEvent(interim)
            for result: CrossDeviceJSONValue in [.null, .object(["revision": .int(2)]), .object(["phase": .string("running"), "text": .string("进行中")])] {
                let progress = CrossDeviceInboxCallReceipt(callId: "call-36", status: "completed", result: result)
                _ = await gateway.writeBackCrossDeviceCall(progress, now: 100)
            }
            XCTAssertNotNil(CrossDevicePendingCall.load(from: defaults, deviceId: "ios")["call-36"])
            XCTAssertFalse(try XCTUnwrap(gateway.crossDeviceTasks["call-36"]).isSettled)
            XCTAssertEqual(model.messages.last.flatMap { ChatCrossDeviceCardMetadata.card(for: $0) }?.status, .running)
        }
        // Exercise the off-screen storage path as well as the live conversation.
        if failed {
            await storage.newConversation()
            model.reloadFromStore()
            XCTAssertNil(model.runRegistry.run(for: id))
        }
        let pending = CrossDevicePendingCall.load(from: defaults, deviceId: "ios")
        let settled = await gateway.writeBackCrossDeviceCall(receipt, now: 101)
        XCTAssertTrue(settled)
        if !failed && !acceptedFirst { await gateway.handleCrossDeviceStreamEvent(completed) }
        XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").isEmpty)
        let late = await model.appendOrUpdateCrossDeviceCard(placeholder, targetConversationIdHex: owner)
        XCTAssertTrue(late)
        if acceptedFirst {
            // Simulate interruption after saving the delivery but before removing the call owner.
            CrossDevicePendingCall.save(pending, to: defaults, deviceId: "ios")
        }
        for attempt in 1..<10 {
            let replayed = await gateway.writeBackCrossDeviceCall(receipt, now: 101 + Int64(attempt))
            XCTAssertTrue(replayed)
        }
        await probe.assertNoReport()
        XCTAssertEqual(model.deviceReportStartCount, 0)
        XCTAssertEqual(gateway.finalVisibleInsertCount, 1)
        XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").isEmpty)
        if acceptedFirst { XCTAssertEqual(gateway.duplicateSuppressedCount, 9) }
        else { XCTAssertGreaterThanOrEqual(gateway.duplicateSuppressedCount, 9) }
        if failed {
            XCTAssertTrue(model.messages.isEmpty)
        } else {
            XCTAssertEqual(model.messages.map(\.id), [question.id, firstID])
            XCTAssertEqual(model.messages.last?.toText(), expected)
        }
        let reopened = IOSConversationStore(baseDirectory: directory)
        await reopened.selectConversation(id: id)
        XCTAssertEqual(reopened.currentMessages.map(\.id), [question.id, firstID])
        let result = try XCTUnwrap(reopened.currentMessages.last)
        XCTAssertEqual(result.toText(), expected)
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.dedupeKey(for: result), placeholder.cardId)
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.sourceLabel(for: result), "Mac")
        XCTAssertNil(ChatCrossDeviceCardMetadata.card(for: result))
    }
}

// Exercise the AppShell binding through the real enqueue and generateResponse entry,
// stopping at the DEBUG hook before provider selection.
@MainActor
final class DeviceReportProbe {
    private var tasks: [Task<Void, Never>] = []
    private var starts = 0
    init(model: ChatViewModel, store: MacGatewayStore) {
        store.activeCrossDeviceCardInserter = { card, destination in
            await model.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: destination)
        }
        store.continueDeviceReply = { [weak self] reply in
            self?.tasks.append(Task {
                model.generationActiveOverrideForTesting = { _ in self?.starts += 1; return true }
                defer { model.generationActiveOverrideForTesting = nil }
                await model.enqueueDeviceReply(reply)
            })
        }
    }

    func assertNoReport(file: StaticString = #filePath, line: UInt = #line) async {
        for task in tasks { await task.value }
        XCTAssertEqual(starts, 0, "report_start", file: file, line: line)
        XCTAssertTrue(tasks.isEmpty, "No automatic continuation may be queued", file: file, line: line)
    }
}

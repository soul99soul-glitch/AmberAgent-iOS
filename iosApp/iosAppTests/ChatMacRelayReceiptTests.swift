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

    private func verifyWriteback(receiptFirst: Bool, failed: Bool) async throws {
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
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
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
            errorMessage: failed ? expected : nil, result: failed ? nil : .object(["text": .string(expected)])
        )
        var continuations: [CrossDeviceReply] = []
        gateway.continueDeviceReply = { continuations.append($0) }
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
        // Exercise the off-screen storage path as well as the live conversation.
        if failed {
            await storage.newConversation()
            model.reloadFromStore()
            XCTAssertNil(model.runRegistry.run(for: id))
        }
        let settled = await gateway.writeBackCrossDeviceCall(receipt, now: 101)
        XCTAssertTrue(settled)
        if !failed { await gateway.handleCrossDeviceStreamEvent(completed) }
        XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "ios").isEmpty)
        let late = await model.appendOrUpdateCrossDeviceCard(placeholder, targetConversationIdHex: owner)
        XCTAssertTrue(late)
        let replayed = await gateway.writeBackCrossDeviceCall(receipt, now: 102)
        XCTAssertTrue(replayed)
        if failed {
            XCTAssertEqual(continuations.map(\.key), ["device-call:call-36"])
            XCTAssertEqual(continuations.first?.conversationId, owner.lowercased())
            XCTAssertEqual(continuations.first?.succeeded, false)
            XCTAssertEqual(continuations.first?.summary, expected)
            XCTAssertTrue(model.messages.isEmpty)
        } else {
            XCTAssertTrue(continuations.isEmpty, "Mac 正文已写回，不能再次触发本机复述")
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

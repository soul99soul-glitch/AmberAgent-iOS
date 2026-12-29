import Foundation
import Observation
import UIKit
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSCrossDeviceUnifiedContractTests: XCTestCase {

    private func makeHTTPResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    private func makeStubClient(
        handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)
    ) -> MacGatewayClient {
        MacGatewayClient(
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "test-fp",
            token: "test-token",
            transport: { request, _ in
                let (status, data) = try handler(request)
                let response = HTTPURLResponse(
                    url: request.url ?? URL(string: "https://127.0.0.1:47821")!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (data, response)
            }
        )
    }

    // MARK: - 1. §1 Settings Tab Structure

    func testMultiDeviceTabsMatchFrozenContractOrder() {
        XCTAssertEqual(AmberMultiDeviceTab.allCases, [.cloud, .mac, .local, .watch])
        XCTAssertEqual(AmberMultiDeviceTab.allCases.map(\.title), ["云端", "Mac", "本机", "Watch"])
    }

    // MARK: - 2. §3 Unified Agent Tools (Declarations, Parameters, Return Schemas, Relay Aliases & No Base64)

    func testUnifiedToolDeclarationsAndApprovalGates() {
        let byName = Dictionary(uniqueKeysWithValues: IOSRelayToolCatalog.declarations.map { ($0.name, $0) })

        // Converged §2.2 LLM tools: 7 zero-overlap tools, legacy relay_* and handoff_to_device removed.
        let expectedNames: [String] = [
            "device_list",
            "send_to_device",
            "device_call",
            "device_screen_snapshot",
            "device_screen_record",
            "device_send_file",
            "delegate_to"
        ]
        for name in expectedNames {
            XCTAssertNotNil(byName[name], "Missing tool declaration: \(name)")
        }
        for removedName in ["handoff_to_device", "relay_send_to_device", "relay_list_inbox", "relay_receive_item"] {
            XCTAssertNil(byName[removedName], "Legacy tool must not be exposed to LLM: \(removedName)")
        }

        // §2.2 Approval gates (H-01: send_to_device & delegate_to require host egress authorization)
        XCTAssertEqual(byName["device_list"]?.needsApproval, false)
        XCTAssertEqual(byName["send_to_device"]?.needsApproval, true)
        XCTAssertEqual(byName["delegate_to"]?.needsApproval, true)
        XCTAssertEqual(byName["device_screen_snapshot"]?.needsApproval, true)
        XCTAssertEqual(byName["device_send_file"]?.needsApproval, true)
    }

    func testDeviceListAndDeviceCallParametersAndReturnValues() async throws {
        final class RequestRecorder: @unchecked Sendable {
            var lastPath: String?
            var lastBody: [String: Any]?
        }
        let recorder = RequestRecorder()

        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            recorder.lastPath = path
            if let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                recorder.lastBody = obj
            }
            if path == "/v2/devices/capabilities" {
                let json = """
                [
                  {
                    "deviceId": "mac-studio-1",
                    "deviceName": "Mac Studio",
                    "platform": "macos",
                    "protocol": "device-tool/1",
                    "appVersion": "2.8.0",
                    "tools": ["screen.snapshot", "mac_run_task"],
                    "consent": {"deviceStatus": true},
                    "live": true,
                    "updatedAtMs": 1765000001000
                  }
                ]
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/devices/mac-studio-1/calls" {
                let json = """
                {
                  "callId": "call-42",
                  "status": "completed",
                  "result": {"output": "ok"},
                  "error": null
                }
                """
                return (200, Data(json.utf8))
            }
            return (404, Data())
        }

        // 1) device_list returns exact frozen array [{deviceId, name, platform, online, lastActiveAt, capabilities}]
        let listRaw = await IOSRelayToolService.execute(
            name: "device_list",
            arguments: "{}",
            clientProvider: { client }
        )
        let listEntries = try JSONDecoder().decode([CrossDeviceListEntry].self, from: Data(listRaw.utf8))
        XCTAssertEqual(listEntries.count, 1)
        XCTAssertEqual(listEntries[0].deviceId, "mac-studio-1")
        XCTAssertEqual(listEntries[0].name, "Mac Studio")
        XCTAssertEqual(listEntries[0].platform, "macos")
        XCTAssertTrue(listEntries[0].online)
        XCTAssertEqual(listEntries[0].lastActiveAt, 1_765_000_001_000)
        XCTAssertEqual(listEntries[0].capabilities, ["screen.snapshot", "mac_run_task"])
        XCTAssertTrue(listEntries[0].supportsScreenSnapshot)

        // 2) device_call forwards frozen {tool, arguments, waitSeconds, conversationId} & returns {callId, status, result, error}
        let taskArguments = #"{"deviceId":"mac-studio-1","tool":"mac_run_task","arguments":{"task":"整理笔记"}}"#
        let grant = CrossDeviceEgressAuthorization(name: "device_call", arguments: taskArguments,
            conversationId: "conv-123", target: "mac-studio-1")
        let denied = await IOSRelayToolService.execute(name: "device_call", arguments: taskArguments,
            conversationId: "conv-123", clientProvider: { client })
        XCTAssertTrue(denied.contains("egress_authorization_required"))
        XCTAssertEqual(recorder.lastPath, "/v2/devices/capabilities")
        let callRaw = await IOSRelayToolService.execute(name: "device_call", arguments: taskArguments,
            conversationId: "conv-123", clientProvider: { client }, egressAuthorization: grant)
        let replay = await IOSRelayToolService.execute(name: "device_call", arguments: taskArguments,
            conversationId: "conv-123", clientProvider: { client }, egressAuthorization: grant)
        XCTAssertTrue(replay.contains("egress_authorization_required"))
        XCTAssertEqual(recorder.lastPath, "/v2/devices/mac-studio-1/calls")
        XCTAssertEqual(recorder.lastBody?["tool"] as? String, "mac_run_task")
        XCTAssertEqual(recorder.lastBody?["conversationId"] as? String, "conv-123")
        let callDecoded = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: Data(callRaw.utf8))
        XCTAssertEqual(callDecoded.callId, "call-42")
        XCTAssertEqual(callDecoded.status, "completed")
        XCTAssertEqual(callDecoded.result?.objectValue?["output"]?.stringValue, "ok")
        XCTAssertNil(callDecoded.error)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(callRaw.utf8)) as? [String: Any])
        XCTAssertTrue(wire["error"] is NSNull)
    }

    func testDeviceSendFileHandoffAndRelayReceiveNeverInjectsBase64() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ios-xdev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let pdfFile = tmpDir.appendingPathComponent("report.pdf")
        let pdfBytes = Data("%PDF-1.4\nhello world".utf8)
        try pdfBytes.write(to: pdfFile)

        var insertedCards: [CrossDeviceCard] = []
        let secretBase64 = Data(repeating: 0xAB, count: 512).base64EncodedString()

        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path == "/v2/relay/items" && request.httpMethod == "POST" {
                let json = """
                {
                  "id": "relay-pdf-1",
                  "kind": "file",
                  "sourceDeviceId": "ios-self",
                  "sourceDeviceName": "iPhone",
                  "sourcePlatform": "ios",
                  "targetDeviceId": "mac-1",
                  "mimeType": "application/pdf",
                  "filename": "report.pdf",
                  "byteSize": \(pdfBytes.count),
                  "createdAtMs": 1765000010000,
                  "expiresAtMs": 1765000910000
                }
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/relay/items/relay-big-bin" && request.httpMethod == "GET" {
                let json = """
                {
                  "id": "relay-big-bin",
                  "kind": "file",
                  "sourceDeviceId": "mac-1",
                  "sourceDeviceName": "MacBook Pro",
                  "sourcePlatform": "macos",
                  "mimeType": "application/pdf",
                  "filename": "contract.pdf",
                  "byteSize": 512,
                  "textPreview": "合同摘要",
                  "createdAtMs": 1765000020000,
                  "expiresAtMs": 1765000920000,
                  "dataBase64": "\(secretBase64)"
                }
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/handoff" && request.httpMethod == "POST" {
                let json = """
                {
                  "id": "hoff-99",
                  "sourceConversationId": "conv-1",
                  "title": "跨设备测试",
                  "summary": "聊到了方案二",
                  "messages": [{"role":"user","text":"继续帮我改"}],
                  "sourceDeviceId": "ios-self",
                  "sourceDeviceName": "iPhone",
                  "sourcePlatform": "ios",
                  "createdAtMs": 1765000030000,
                  "expiresAtMs": 1765000930000
                }
                """
                return (201, Data(json.utf8))
            }
            return (404, Data())
        }

        // 1) device_send_file returns {relayId} and inserts a .file crossDeviceCard
        let sendArgs = String(data: try JSONSerialization.data(withJSONObject: ["deviceId": "mac-1", "path": pdfFile.path]), encoding: .utf8)!
        let sendResult = await IOSRelayToolService.execute(
            name: "device_send_file",
            arguments: sendArgs,
            clientProvider: { client },
            cardInserter: { card, _ in insertedCards.append(card); return true }
        )
        let sendObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sendResult.utf8)) as? [String: Any])
        XCTAssertEqual(sendObj["relayId"] as? String, "relay-pdf-1")
        XCTAssertEqual(insertedCards.last?.kind, .file)
        XCTAssertEqual(insertedCards.last?.payload.mimeType, "application/pdf")

        // 2) relay_receive_item MUST NOT include dataBase64 in model output, persists file, and inserts a .file card
        let receiveResult = await IOSRelayToolService.execute(
            name: "relay_receive_item",
            arguments: #"{"id":"relay-big-bin"}"#,
            clientProvider: { client },
            cardInserter: { card, _ in insertedCards.append(card); return true }
        )
        XCTAssertFalse(receiveResult.contains("dataBase64"), "relay_receive_item must never inject raw base64 into model context")
        XCTAssertFalse(receiveResult.contains(secretBase64), "raw base64 payload must not appear in tool return")
        let receiveObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(receiveResult.utf8)) as? [String: Any])
        let itemDict = try XCTUnwrap(receiveObj["item"] as? [String: Any])
        XCTAssertEqual(itemDict["filename"] as? String, "contract.pdf")
        XCTAssertEqual(itemDict["summary"] as? String, "合同摘要")
        XCTAssertNil(itemDict["localPath"])
        XCTAssertEqual(insertedCards.last?.kind, .file)
        let localPath = try XCTUnwrap(insertedCards.last?.payload.localPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: localPath))

        // 3) handoff_to_device returns {handoffId} and inserts an outgoing .handoff card when host-authorized
        let handoffResult = await IOSRelayToolService.execute(
            name: "handoff_to_device",
            arguments: #"{"deviceId":"mac-1","pendingTask":"继续跑测试"}"#,
            conversationId: "conv-1",
            clientProvider: { client },
            cardInserter: { card, _ in insertedCards.append(card); return true },
            handoffProvider: { targetId, pending in
                CrossDeviceHandoffBuilder.buildRequest(
                    targetDeviceId: targetId,
                    sourceDeviceName: "iPhone",
                    sourceConversationId: "conv-1",
                    title: "跨设备测试",
                    summary: "聊到了方案二",
                    messages: [CrossDeviceHandoffMessage(role: "user", text: "继续帮我改")],
                    pendingTask: pending
                )
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: "handoff_to_device", arguments: #"{"deviceId":"mac-1","pendingTask":"继续跑测试"}"#, conversationId: "conv-1",
                target: "mac-1"
            )
        )
        let handoffObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(handoffResult.utf8)) as? [String: Any])
        XCTAssertEqual(handoffObj["handoffId"] as? String, "hoff-99")
        // Spec §5.2: outgoing handoff no longer inserts a heavy `handoff:out` timeline card.
        XCTAssertFalse(insertedCards.contains { $0.kind == .handoff })
    }

    func testScreenRelayStaysInToolOutputAcrossEventsPollingAndExplicitReceive() async throws {
        let suite = "test.screen-relay.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let expiry = now + 900_000
        let jpeg = "/9j/2Q=="
        func item(_ id: String, _ filename: String) -> IOSRelayItemMetadata {
            .init(id: id, kind: "image", sourceDeviceId: "xiaomi", sourceDeviceName: "小米",
                  sourcePlatform: "android", mimeType: "image/jpeg", filename: filename, byteSize: 4,
                  createdAtMs: now, expiresAtMs: expiry)
        }
        let legacy = item("legacy-shot", "virtual-screen.jpg")
        let captured = item("opaque-shot", "frame.jpg")
        let shared = item("shared-photo", "screen-vacation.jpg")
        let items = [legacy, captured, shared]
        var attachment = item("roundtrip-attachment", "attachment.jpg")
        attachment.textPreview = CrossDeviceRoundtripAttachment.relayText
        let relayItems = items + [attachment]
        let client = makeStubClient { request in
            switch request.url?.path {
            case "/v2/devices/xiaomi/calls":
                return (200, Data(#"{"callId":"call-shot","status":"completed","result":{"screenshot":{"relayId":"opaque-shot","mimeType":"image/jpeg"}}}"#.utf8))
            case "/v2/cross-device/inbox":
                let payload = try JSONEncoder().encode(relayItems)
                return (200, Data("{\"now\":\(now),\"approvals\":[],\"handoffs\":[],\"callReceipts\":[],\"relayItems\":\(String(decoding: payload, as: UTF8.self))}".utf8))
            default:
                guard let item = items.first(where: { $0.id == request.url?.lastPathComponent }) else {
                    return (404, Data())
                }
                var full = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
                full["dataBase64"] = jpeg
                return (200, try JSONSerialization.data(withJSONObject: full))
            }
        }
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.loadBoardFixture()
        store.client = client
        var cards: [String: CrossDeviceCard] = [:]
        store.activeCrossDeviceCardInserter = { card, _ in cards[card.cardId] = card; return true }
        for (index, item) in [legacy, shared, attachment].enumerated() {
            let event = CrossDeviceEventEnvelope(eventSeq: Int64(index + 1), eventId: item.id, type: "relay.created",
                                                 occurredAtMs: now, conversationId: nil, payloadData: try JSONEncoder().encode(item))
            await store.handleCrossDeviceStreamEvent(event)
        }
        XCTAssertEqual(cards.keys.sorted(), ["file:in:shared-photo"])

        let direct = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.deviceCall,
            arguments: #"{"deviceId":"xiaomi","tool":"android_virtual_screen_run"}"#, store: store
        )
        XCTAssertEqual(CrossDeviceToolNames.processScreenshot(CrossDeviceToolNames.deviceCall, output: direct)?.relayId, captured.id)
        XCTAssertNotNil(CrossDeviceToolNames.imageOutputURL(CrossDeviceToolNames.deviceCall, output: direct))
        XCTAssertFalse(direct.contains(jpeg))
        let polled = await store.pollCrossDeviceInboxOnce()
        XCTAssertTrue(polled)
        XCTAssertEqual(Set(store.relayInboxItems.map(\.id)), Set(items.map(\.id)))
        XCTAssertEqual(cards.keys.sorted(), ["file:in:shared-photo"])

        for item in items {
            let received = await IOSRelayToolService.execute(
                name: CrossDeviceToolNames.relayReceiveItem, arguments: #"{"id":"\#(item.id)"}"#, store: store
            )
            let shot = CrossDeviceToolNames.processScreenshot(CrossDeviceToolNames.relayReceiveItem, output: received)
            XCTAssertEqual(shot?.relayId, item.id == shared.id ? nil : item.id)
            XCTAssertEqual(shot?.isDuplicate, item.id == shared.id ? nil : item.id == captured.id)
            XCTAssertNotNil(CrossDeviceToolNames.imageOutputURL(CrossDeviceToolNames.relayReceiveItem, output: received))
        }
        XCTAssertEqual(cards.keys.sorted(), ["file:in:shared-photo"])
        XCTAssertEqual(cards["file:in:shared-photo"]?.kind, .file)
        XCTAssertNotNil(cards["file:in:shared-photo"]?.payload.localPath)
        var live = try XCTUnwrap(cards["file:in:shared-photo"])
        live.kind = .screen
        live.cardId = "screen:active"
        XCTAssertTrue(live.canRefreshScreen(activeCardID: live.cardId))
        XCTAssertFalse(live.canRefreshScreen(activeCardID: nil))
        XCTAssertEqual(CrossDeviceCard.refreshScreenTitle, "刷新画面")
    }

    // MARK: - 3. §4 Card Persistence & Restart Survival + Local Agent Readability

    func testAllFiveCrossDeviceCardKindsPersistAndSurviveStoreRestart() async throws {
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ios-xdev-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store1 = IOSConversationStore(baseDirectory: storageDir)
        await store1.bootstrap()
        let conversation = try XCTUnwrap(store1.currentConversation)

        let cards: [CrossDeviceCard] = [
            CrossDeviceCard(
                kind: .screen, cardId: "c-screen", sourceDeviceId: "and-1", sourceDeviceName: "小米手机",
                title: "小米手机 屏幕画面", status: .done, createdAt: 1001,
                payload: CrossDeviceCardPayload(imageRef: "/tmp/screen.jpg")
            ),
            CrossDeviceCard(
                kind: .result, cardId: "c-result", sourceDeviceId: "mac", sourceDeviceName: "Mac",
                title: "桌面截图", status: .done, createdAt: 1002,
                payload: CrossDeviceCardPayload(
                    targetLabel: "Mac",
                    summary: "已截取桌面画面",
                    detailText: "桌面打开了 Xcode 和终端，编译状态正常。",
                    attachments: [CrossDeviceCardAttachment(name: "desktop.png", mimeType: "image/png", sizeBytes: 42000, relayId: "r1")]
                )
            ),
            CrossDeviceCard(
                kind: .file, cardId: "c-file", sourceDeviceId: "mac", sourceDeviceName: "Mac",
                title: "合同.pdf", status: .done, createdAt: 1003,
                payload: CrossDeviceCardPayload(name: "合同.pdf", mimeType: "application/pdf", sizeBytes: 123456, relayId: "r2", localPath: "/tmp/contract.pdf")
            ),
            CrossDeviceCard(
                kind: .approval, cardId: "c-approval", sourceDeviceId: "mac", sourceDeviceName: "Mac",
                title: "待你确认 · terminal_exec", status: .pending, createdAt: 1004,
                payload: CrossDeviceCardPayload(requestId: "apr-1", actionSummary: "运行部署脚本", riskLevel: "L3", expiresAt: 9999999999, requiresLocalApproval: true)
            ),
            CrossDeviceCard(
                kind: .handoff, cardId: "c-handoff", sourceDeviceId: "mac", sourceDeviceName: "Mac",
                title: "从 Mac 接力", status: .pending, createdAt: 1005,
                payload: CrossDeviceCardPayload(summary: "讨论了架构调整", handoffId: "h-1", direction: "in", messageCount: 12)
            )
        ]

        let messages = cards.map { ChatCrossDeviceCardMetadata.makeMessage(for: $0) }
        let saved = await store1.save(messages: messages, to: conversation.id)
        XCTAssertTrue(saved)

        // Simulate app restart with a fresh IOSConversationStore pointing at the same directory
        let store2 = IOSConversationStore(baseDirectory: storageDir)
        await store2.bootstrap()
        let reloadedOpt = try await store2.loadConversationForOrchestration(conversation.id)
        let reloaded = try XCTUnwrap(reloadedOpt)
        XCTAssertEqual(reloaded.currentMessages.count, 5)

        let decodedCards = reloaded.currentMessages.compactMap { ChatCrossDeviceCardMetadata.card(for: $0) }
        XCTAssertEqual(decodedCards, cards)

        // Local Agent can read the delegated result content directly from persisted message text
        let resultMsgText = reloaded.currentMessages[1].toText()
        XCTAssertTrue(resultMsgText.contains("桌面打开了 Xcode 和终端"))
        XCTAssertTrue(resultMsgText.contains("desktop.png"))
        XCTAssertEqual(decodedCards[1].attributedAuthorName(baseName: "赵匡胤"), "赵匡胤·Mac")
    }

    // MARK: - 4. §0.5 Delegated Execution Result Write-Back to Local Conversation

    func testDelegatedResultWritesBackOnceToLocalConversation() async throws {
        let suite = "test.xdev.writeback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .mac)
        let convId = UUID().uuidString.lowercased()
        let submissionJSON = Data("""
        {
          "gatewayId": "gw-mac",
          "deviceId": "ios-self",
          "kind": "mainMessage",
          "requestId": "req-mac-1",
          "text": "帮我把桌面截个图",
          "conversationId": "\(convId)",
          "isUnifiedDelegation": true,
          "workItemId": "wi-mac-1",
          "updatedAt": 100
        }
        """.utf8)
        let submission = try JSONDecoder().decode(MacGatewayCloudDialoguePersistedSubmission.self, from: submissionJSON)
        store.cloudDialogueSubmissions = [submission]

        let event = MacGatewayCloudDialogueEvent(
            seq: 10,
            id: "ev-mac-result-1",
            kind: .taskResult,
            role: "assistant",
            text: "已截好 Mac 桌面图，上面显示当前代码窗口。",
            topicId: "topic-1",
            workItemId: "wi-mac-1",
            outcome: .completed,
            causedByRequestId: "req-mac-1",
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )

        var captured: [(CrossDeviceCard, String?)] = []
        var uncertain = event
        uncertain.outcome = nil
        uncertain.outcomeUnknown = true
        XCTAssertFalse(uncertain.isUnifiedDelegationTerminal)
        XCTAssertFalse(store.writeBackUnifiedDelegatedResultIfNeeded(for: uncertain) { _, _ in
            XCTFail("A pending result must not reserve the final message")
            return false
        })
        uncertain.outcomeUnknown = nil
        XCTAssertTrue(uncertain.isUnifiedDelegationTerminal, "Legacy task results omit outcome")
        uncertain.outcome = .unknown
        XCTAssertFalse(uncertain.isUnifiedDelegationTerminal)
        uncertain.kind = .assistantReply
        uncertain.workItemId = nil
        XCTAssertFalse(uncertain.isUnifiedDelegationTerminal)
        let expectation = expectation(description: "write-back inserter called")
        let didTrigger = store.writeBackUnifiedDelegatedResultIfNeeded(for: event) { card, targetConvId in
            captured.append((card, targetConvId))
            expectation.fulfill()
            return true
        }
        XCTAssertTrue(didTrigger)
        await fulfillment(of: [expectation], timeout: 2.0)

        // Deduplicated on second call
        let secondTrigger = store.writeBackUnifiedDelegatedResultIfNeeded(for: event) { _, _ in
            XCTFail("Should not write back the same delegation twice")
            return false
        }
        XCTAssertFalse(secondTrigger)

        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured[0].1, convId)
        XCTAssertEqual(captured[0].0.kind, .result)
        XCTAssertEqual(captured[0].0.payload.targetLabel, "Mac")
        XCTAssertTrue(captured[0].0.payload.detailText?.contains("已截好 Mac 桌面图") == true)
    }

    func testSiblingResultsRetryAndReplayIndependentlyAndUpgradeLegacyMessage() async throws {
        let suite = "test.xdev.siblings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let conversations = IOSConversationStore(baseDirectory: directory)
        await conversations.bootstrap()
        let id = try XCTUnwrap(conversations.currentConversation?.id)
        let conversationId = id.toHexDashString()
        let original = ChatCrossDeviceAttributionMetadata.makeMessage(
            dedupeKey: "result:cloud:batch", text: "B", sourceLabel: "云端"
        )
        await conversations.saveCurrent(messages: [original])
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        model.conversationStore = conversations
        model.reloadFromStore()
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let receipt = MacGatewayCloudDialogueReceipt(
            eventId: "input", requestId: "batch", topicId: "topic", workItemIds: ["a", "b"],
            state: .received, replayed: false, conversationId: conversationId
        )
        store.cloudDialogueSubmissions = [.init(
            gatewayId: "gw", deviceId: "ios", kind: .followupInput, requestId: "newer", workItemId: "b",
            text: "follow up", receipt: nil, lastError: nil, updatedAt: Date(),
            conversationId: conversationId, isUnifiedDelegation: true
        ), .init(
            gatewayId: "gw", deviceId: "ios", kind: .mainMessage, requestId: "batch", workItemId: nil,
            text: "two tasks", receipt: receipt, lastError: nil, updatedAt: Date(),
            conversationId: conversationId, isUnifiedDelegation: true
        )]
        let b = MacGatewayCloudDialogueEvent(
            seq: 2, id: "result-b", kind: .taskResult, role: "assistant", text: "B", topicId: "topic",
            workItemId: "b", outcome: .failed, conversationId: conversationId, causedByRequestId: "batch"
        )
        var pending = b
        pending.id = "pending-b"
        pending.seq = 1
        pending.outcome = nil
        pending.outcomeUnknown = true
        var a = b
        a.id = "result-a"
        a.seq = 3
        a.workItemId = "a"
        a.outcome = .completed
        a.text = "A"

        var attempts: [String: Int] = [:]
        var completed = expectation(description: "Two separate work items")
        completed.expectedFulfillmentCount = 2
        store.activeCrossDeviceAssistantMessageInserter = { key, text, source, _, _, target in
            defer { completed.fulfill() }
            XCTAssertEqual(target, conversationId)
            attempts[key, default: 0] += 1
            if text == "A", attempts[key] == 1 { return false }
            return await model.appendOrUpdateAttributedAssistantMessage(
                dedupeKey: key, text: text, sourceLabel: source, targetConversationIdHex: target
            )
        }
        store.ingestCloudDialogueEventsPage(.init(items: [pending, b, a], nextCursor: 3),
                                           requestedAfter: 0, skipSoulSync: true)
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(store.cloudDialogueProgressByWorkItem["b"]?.outcome, .failed)
        XCTAssertEqual(store.retryDelegatedResults.count, 1)
        let retry = try XCTUnwrap(store.retryDelegatedResults.values.first)
        XCTAssertEqual(retry.id, a.id)
        XCTAssertFalse(store.writeBackUnifiedDelegatedResultIfNeeded(for: b))
        completed = expectation(description: "Retry just A")
        XCTAssertTrue(store.writeBackUnifiedDelegatedResultIfNeeded(for: retry))
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertTrue(store.retryDelegatedResults.isEmpty)
        XCTAssertEqual(attempts, ["result:cloud:batch#\(conversationId)#a": 2, "result:cloud:batch#\(conversationId)#b": 1])
        let beforeReplay = conversations.currentMessages.map(\.id)
        XCTAssertEqual(beforeReplay.first, original.id)
        XCTAssertEqual(conversations.currentMessages.map { $0.toText() }, ["B", "A"])

        store.writtenBackDelegationKeys.removeAll()
        completed = expectation(description: "Replayed in reverse order")
        completed.expectedFulfillmentCount = 2
        for event in [a, b] { XCTAssertTrue(store.writeBackUnifiedDelegatedResultIfNeeded(for: event)) }
        await fulfillment(of: [completed], timeout: 3)
        let reloaded = try await conversations.storage.loadConversation(id: id)
        XCTAssertEqual(reloaded?.currentMessages.map(\.id), beforeReplay)
        XCTAssertEqual(reloaded?.currentMessages.map { $0.toText() }, ["B", "A"])
    }

    func testRejectedStopRestoresFollowupButTimeoutAndTerminalConflictDoNot() async throws {
        let suite = "test.xdev.stop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let client = makeStubClient { request in
            switch request.url?.path {
            case "/v2/work-items/live/stop": return (403, Data(#"{"error":"forbidden"}"#.utf8))
            case "/v2/work-items/ended/stop": return (409, Data(#"{"error":"task_terminal"}"#.utf8))
            default: throw URLError(.timedOut)
            }
        }
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 443,
                              fingerprint: "fp", deviceId: "ios"), client: client
        )
        var event = MacGatewayCloudDialogueEvent(
            seq: 1, id: "progress", kind: .processEvent, role: "assistant", text: "正在整理",
            topicId: "topic", workItemId: "live"
        )
        store.applyCloudDialogueEvent(event, skipSoulSync: true)
        _ = await store.stopCloudWorkItem(workItemId: "live", requestId: "denied")
        XCTAssertTrue(store.cloudDialogueSubmissions.first { $0.requestId == "denied" }?.isConfirmedNotExecuted == true)
        XCTAssertTrue(store.cloudDialogueWorkItemAcceptsInput("live"))
        XCTAssertEqual(store.cloudDialogueProgressByWorkItem["live"]?.displaySingleLine, "正在整理")
        event.seq = 2
        event.text = "正在核对"
        store.applyCloudDialogueEvent(event, skipSoulSync: true)
        XCTAssertEqual(store.cloudDialogueProgressByWorkItem["live"]?.displaySingleLine, event.text)
        event.seq = 3
        event.kind = .taskResult
        event.outcome = .completed
        store.applyCloudDialogueEvent(event, skipSoulSync: true)
        XCTAssertFalse(store.cloudDialogueWorkItemAcceptsInput("live"))
        _ = await store.stopCloudWorkItem(workItemId: "unknown", requestId: "timeout")
        XCTAssertTrue(store.cloudDialogueProgressByWorkItem["unknown"]?.isStopRequested == true)
        XCTAssertFalse(store.cloudDialogueWorkItemAcceptsInput("unknown"))
        _ = await store.stopCloudWorkItem(workItemId: "ended", requestId: "terminal")
        XCTAssertTrue(store.cloudDialogueProgressByWorkItem["ended"]?.isOutcomeUnknown == true)
        XCTAssertFalse(store.cloudDialogueWorkItemAcceptsInput("ended"))
    }

    // MARK: - 5. Original File Preservation (PDF/Word/Image/Binary NOT converted to text/plain)

    func testOriginalFilePreservedInsteadOfPlainText() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ios-orig-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let binaryPDF = tmpDir.appendingPathComponent("scan.pdf")
        let rawBytes = Data([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37, 0x0A, 0x01, 0x02, 0x03])
        try rawBytes.write(to: binaryPDF)

        let result = await DocumentAccessStore.previewFileForWorkspace(
            url: binaryPDF,
            fileType: "com.adobe.pdf",
            maxReadableBytes: 20 * 1024 * 1024,
            maxPreviewBytes: Int.max,
            maxPreviewCharacters: Int.max
        )
        guard case .success(let doc) = result else {
            return XCTFail("Expected scanned PDF to succeed and preserve original file")
        }
        XCTAssertEqual(doc.resolvedMimeType, "application/pdf")
        XCTAssertNotNil(doc.originalFilePath)

        let payload = try XCTUnwrap(IOSDialogueAttachmentUploader.resolveSelectedFilePayload(doc))
        XCTAssertEqual(payload.mimeType, "application/pdf")
        XCTAssertEqual(payload.data, rawBytes)
        XCTAssertEqual(payload.kind, "file")
    }

    // MARK: - 6. HTTP 404 Graceful Degradation (Old Cloud Compatibility)

    func testHTTP404DegradesSilentlyWithoutSurfacingErrors() async {
        let suite = "test.xdev.404.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.loadBoardFixture()
        store.client = makeStubClient { request in
            if request.url?.path == "/v2/devices/screen-peek" {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["deviceId", "maxEdgePx", "uploadToRelay"])
                XCTAssertEqual(body?["deviceId"] as? String, "mac-1")
                XCTAssertEqual(body?["uploadToRelay"] as? Bool, true)
            }
            return (404, Data(#"{"error":"not_found"}"#.utf8))
        }

        // Inbox 404 -> flips crossDeviceInboxSupported = false, no error notice
        let inboxOK = await store.pollCrossDeviceInboxOnce()
        XCTAssertFalse(inboxOK)
        XCTAssertFalse(store.cloudFeatureAvailability.crossDeviceInboxSupported)
        XCTAssertNil(store.notice)

        // Device call 404 -> flips deviceCallsSupported = false
        let callRes = await store.invokeRemoteDeviceCall(deviceId: "mac-1", tool: "mac_run_task")
        if case .failure(MacGatewayError.notFound) = callRes {
            // expected
        } else {
            XCTFail("Expected MacGatewayError.notFound")
        }
        XCTAssertFalse(store.cloudFeatureAvailability.deviceCallsSupported)
        XCTAssertNil(store.notice)

        // Screen peek 404 -> flips screenPeekSupported = false, clears error status
        let screenRes = await store.requestRemoteScreenSnapshot(deviceId: "mac-1")
        if case .failure(MacGatewayError.notFound) = screenRes {
            // expected
        } else {
            XCTFail("Expected MacGatewayError.notFound")
        }
        XCTAssertFalse(store.cloudFeatureAvailability.screenPeekSupported)
        XCTAssertNil(store.remoteScreenPeekStatus)
        XCTAssertNil(store.notice)

        // Handoff 404 -> flips handoffSupported = false, no error notice
        let req = CrossDeviceHandoffBuilder.buildRequest(
            sourceDeviceName: "iPhone",
            sourceConversationId: "c1",
            title: "T",
            summary: "S",
            messages: []
        )
        let handoffRes = await store.createUnifiedConversationHandoff(req)
        XCTAssertNil(handoffRes)
        XCTAssertFalse(store.cloudFeatureAvailability.handoffSupported)
        XCTAssertNil(store.notice)
    }

    // MARK: - 7. Addendum: Explicit capabilities.consent, Inbox Replay Deduplication & Handoff Strict Roles

    func testCapabilitiesConsentBindsScreenSnapshotSwitchAndRevokesWhenTurnedOff() {
        let suite = "test.xdev.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = IOSDeviceToolConsentStore(defaults: defaults)
        let executor = IOSDeviceToolExecutor(consentStore: consent)

        // Default OFF: explicitly reports false and omits screen.snapshot from tools
        let offPayload = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(offPayload.consent["screen.snapshot"], false)
        XCTAssertFalse(offPayload.tools.contains("screen.snapshot"))
        XCTAssertNil(offPayload.consent["mac_run_task"])
        XCTAssertNil(offPayload.consent["mac_open_url"])

        // Toggle ON: explicitly authorizes screen.snapshot
        consent.screenSnapshot = true
        let onPayload = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(onPayload.consent["screen.snapshot"], true)
        XCTAssertTrue(onPayload.tools.contains("screen.snapshot"))

        // Toggle OFF: revokes authorization
        consent.screenSnapshot = false
        let revokedPayload = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(revokedPayload.consent["screen.snapshot"], false)
        XCTAssertFalse(revokedPayload.tools.contains("screen.snapshot"))
    }

    func testOriginToolReceiptsNeverProjectFromStreamOrInbox() async throws {
        let suite = "test.xdev.silent.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.loadBoardFixture()
        let hidden = [
            #"{"callId":"old","tool":"video.watch","status":"completed","phase":"completed","revision":2}"#,
            #"{"callId":"new","tool":"future.read","status":"completed","originToolOnly":true,"phase":"completed","revision":2}"#
        ]
        let ordinary = #"{"callId":"visible","tool":"device_status","status":"completed","result":{"originToolOnly":true}}"#
        let receipts = (hidden + [ordinary]).joined(separator: ",")
        store.client = makeStubClient { _ in (200, Data(#"{"now":1000,"callReceipts":[\#(receipts)]}"#.utf8)) }
        let deviceId = try XCTUnwrap(store.connection?.deviceId)
        let owner = CrossDevicePendingCall(conversationId: UUID().uuidString, deviceId: "mac", deviceName: "Mac", tool: "device_status")
        CrossDevicePendingCall.save(["old":owner, "new":owner], to: defaults, deviceId: deviceId)
        store.activeCrossDeviceCardInserter = { _, _ in XCTFail("不应生成静默工具卡片"); return false }
        for payload in hidden {
            for type in ["device_call.progress", "device_call.completed"] {
                await store.handleCrossDeviceStreamEvent(.init(eventSeq: 0, eventId: UUID().uuidString, type: type,
                    occurredAtMs: 1000, conversationId: nil, payloadData: Data(payload.utf8)))
            }
        }
        XCTAssertTrue(store.recentCallReceipts.isEmpty)
        XCTAssertTrue(store.crossDeviceTasks.isEmpty)
        let polled = await store.pollCrossDeviceInboxOnce()
        XCTAssertTrue(polled)
        XCTAssertEqual(store.recentCallReceipts.map(\.callId), ["visible"])
        XCTAssertEqual(store.recentCrossDeviceActivities.filter { $0.id.hasPrefix("call:") }.map(\.id), ["call:visible"])
    }

    func testInboxBoundaryMillisecondReplayDeduplicatesAllEventTypesAndCards() async throws {
        let suite = "test.xdev.inbox.dedupe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let origin = UUID().uuidString.lowercased()
        let inboxJSON = """
        {
          "now": 1765000100000,
          "approvals": [{
            "id": "apr-dup-1", "originConversationId": "\(origin)", "kind": "tool_approval", "toolCallId": "tc-1",
            "toolName": "mac_run_task", "detail": "运行测试", "highRisk": false,
            "riskLevel": "L2", "requiresLocalApproval": false,
            "sourceDeviceId": "mac-1", "sourcePlatform": "macos",
            "createdAtMs": 1765000100000, "expiresAtMs": 9999999999000
          }],
          "handoffs": [{
            "id": "hoff-dup-1", "title": "跨端话题", "summary": "继续处理",
            "messages": [{"role": "user", "text": "继续"}],
            "sourceDeviceId": "mac-1", "sourceDeviceName": "Mac Studio",
            "sourcePlatform": "macos", "createdAtMs": 1765000100000, "expiresAtMs": 9999999999000
          }],
          "relayItems": [{
            "id": "relay-dup-1", "kind": "file", "sourceDeviceId": "mac-1",
            "sourceDeviceName": "Mac Studio", "sourcePlatform": "macos",
            "mimeType": "application/pdf", "filename": "doc.pdf",
            "byteSize": 1024, "createdAtMs": 1765000100000, "expiresAtMs": 9999999999000
          }],
          "callReceipts": [{
            "callId": "call-dup-1", "status": "completed", "createdAtMs": 1765000100000
          }]
        }
        """

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.loadBoardFixture()
        store.client = makeStubClient { _ in (200, Data(inboxJSON.utf8)) }

        let deviceId = try XCTUnwrap(store.connection?.deviceId)
        CrossDevicePendingCall.save(["call-dup-1": .init(conversationId: origin,
            deviceId: "mac-1", deviceName: "Mac Studio", tool: "device_status")], to: defaults, deviceId: deviceId)
        var insertedCards: [CrossDeviceCard] = []
        var receiptOwners: [String] = []
        var failFirstWrite = true
        store.activeCrossDeviceCardInserter = { card, owner in
            if card.kind == .result, failFirstWrite { return false }
            insertedCards.append(card)
            if card.kind == .approval { XCTAssertEqual(owner, origin) }
            if card.kind == .result, let owner { receiptOwners.append(owner) }
            return true
        }

        let firstOK = await store.pollCrossDeviceInboxOnce()
        XCTAssertFalse(firstOK)
        XCTAssertEqual(store.lastCrossDeviceInboxCursorMs, 0)
        failFirstWrite = false
        let retryOK = await store.pollCrossDeviceInboxOnce()
        let replayOK = await store.pollCrossDeviceInboxOnce()
        XCTAssertTrue(retryOK)
        XCTAssertTrue(replayOK)
        XCTAssertEqual(store.lastCrossDeviceInboxCursorMs, 1765000100000)
        XCTAssertEqual(receiptOwners, [origin])

        XCTAssertEqual(store.pendingCrossDeviceApprovals.count, 1)
        XCTAssertEqual(store.incomingHandoffs.count, 1)
        XCTAssertEqual(store.relayInboxItems.count, 1)
        XCTAssertEqual(store.recentCallReceipts.count, 1)
        // Spec §5.2: incoming pending handoffs are auto-continued/surfaced via top bar instead of projecting a timeline card.
        XCTAssertEqual(insertedCards.count, 3, "Approval, file, and call result cards are each written once across retries and boundary replay")
        XCTAssertEqual(Set(insertedCards.map(\.kind)), [.approval, .file, .result])
        XCTAssertFalse(insertedCards.contains { $0.kind == .handoff })
    }

    func testHandoffBuilderDropsNonUserAssistantRolesAndEnforcesLimits() {
        let rawMessages: [CrossDeviceHandoffMessage] = [
            CrossDeviceHandoffMessage(role: "system", text: "内部提示词不应出现在接力消息里"),
            CrossDeviceHandoffMessage(role: "tool", text: "工具原始输出"),
            CrossDeviceHandoffMessage(role: "user", text: "帮我继续改"),
            CrossDeviceHandoffMessage(role: "assistant", text: "好的，收到")
        ]
        let req = CrossDeviceHandoffBuilder.buildRequest(
            sourceDeviceName: "iPhone",
            sourceConversationId: "conv-1",
            title: "测试",
            summary: String(repeating: "A", count: 950),
            messages: rawMessages
        )
        XCTAssertEqual(req.summary.count, 800)
        XCTAssertEqual(req.messages.count, 2)
        XCTAssertEqual(req.messages.map(\.role), ["user", "assistant"])
    }

    // MARK: - H-01 Host Egress Authorization Gate

    func testBackgroundEgressWaitsForItsOwnConversationAndWithdrawsOnCancellation() async {
        let approvals = IOSBackgroundEgressApprovals()
        let request = McpToolApprovalRequest(id: "proposal", serverName: "local", toolName: "delegate_to",
            argumentsPreview: "任务", reason: "发给 Mac")
        let decision = Task { await approvals.wait(for: request, conversationId: "source") }
        while approvals.request(for: "source") == nil { await Task.yield() }
        XCTAssertNil(approvals.request(for: "other"))
        XCTAssertFalse(approvals.resolve(request.id, conversationId: "other", allow: true))
        XCTAssertTrue(approvals.resolve(request.id, conversationId: "source", allow: true))
        let approved = await decision.value
        XCTAssertTrue(approved)
        XCTAssertFalse(approvals.resolve(request.id, conversationId: "source", allow: true))
        let cancelled = Task { await approvals.wait(for: request, conversationId: "source") }
        while approvals.request(for: "source") == nil { await Task.yield() }
        cancelled.cancel()
        let approvedAfterCancellation = await cancelled.value
        XCTAssertFalse(approvedAfterCancellation)
        XCTAssertNil(approvals.request(for: "source"))
    }

    func testBackgroundDeviceTaskWaitsInLedgerUntilTheOriginalConversationDecides() async throws {
        let owner = KotlinUuid.companion.random()
        let run = UUID().uuidString
        let coordinator = IOSChatBackgroundGenerationCoordinator.shared
        let stored = try await coordinator.runStore.startChatRun(runId: run, startedAt: 1, inputDigest: "test",
            conversationId: owner.toHexDashString())
        XCTAssertTrue(stored)
        let runtime = ChatToolRuntime(settingsStore: SettingsStore(), sharedSettings: IOSSharedSettingsStore(),
            localToolExecutor: nil, searchTransport: IOSURLSessionSearchHTTPTransport(), mcpManager: IOSMcpManager(serverProvider: { [] }))
        let provider = IOSCouncilRoomRunner.makeProviderSetting(baseUrl: "https://example.invalid", apiKey: "")
        let model = Model(modelId: "test", displayName: "test", id: KotlinUuid.companion.random(), type: .chat,
            customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [],
            tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil)
        let params = TextGenerationParams(model: model, temperature: nil, topP: nil, maxTokens: nil,
            tools: [IOSRelayToolCatalog.deviceCallDeclaration], reasoningLevel: .off, customHeaders: [], customBody: [])
        let call = runtime.toolCall(name: "device_call", input: #"{"deviceId":"mac-1","tool":"mac_run_task","arguments":{"task":"整理笔记"}}"#)
        let started = await coordinator.toolLedger.recordToolCallStarted(runId: run, toolCallId: call.toolCallId,
            toolName: call.toolName, argsDigest: chatInputDigest(for: call.input), effectClass: .sideEffect)
        XCTAssertTrue(started)
        let executor = try XCTUnwrap(runtime.backgroundToolExecutors(providerSetting: provider, params: params, runId: run,
            conversationId: owner)[call.toolName])
        struct Invocation: @unchecked Sendable {
            let executor: any IOSToolExecutor
            let call: UIMessagePart.Tool
            nonisolated func run() async -> IOSAgentToolOutcome { await executor.execute(tool: call, isUserInitiated: false) }
        }
        let invocation = Invocation(executor: executor, call: call)
        let operation = Task { await invocation.run() }
        defer { operation.cancel() }
        let deadline = Date().addingTimeInterval(3)
        while coordinator.egressApprovals.request(for: owner.toHexDashString()) == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let card = try XCTUnwrap(coordinator.egressApprovals.request(for: owner.toHexDashString()))
        let waiting = try await coordinator.runStore.snapshot(runId: run)
        XCTAssertEqual(waiting?.status, .awaitingPermission)
        XCTAssertEqual(waiting?.inputSnapshotRef, "tool_call:\(call.toolCallId)")
        XCTAssertTrue(coordinator.egressApprovals.resolve(card.id, conversationId: owner.toHexDashString(), allow: false))
        guard case .denied = await operation.value else { return XCTFail("The denied task must not be dispatched") }
        let resumed = try await coordinator.runStore.snapshot(runId: run)
        XCTAssertEqual(resumed?.status, .running)
        _ = await coordinator.toolLedger.recordToolCallTerminal(runId: run, toolCallId: call.toolCallId, outcome: "denied", resultPayload: nil)
        _ = try await coordinator.runStore.transition(runId: run, expected: .running, to: .completed)
    }

    func testChangedDestinationAndEditedTaskNeedFreshApproval() throws {
        let handoff = try XCTUnwrap(CrossDeviceEgressAuthorization(name: "handoff_to_device", arguments: "{}",
            conversationId: "source", target: "first"))
        XCTAssertFalse(handoff.consume(name: "handoff_to_device", arguments: "{}", conversationId: "source", target: "second"))
        let send = try XCTUnwrap(CrossDeviceEgressAuthorization(name: "delegate_to", arguments: "first task",
            conversationId: "source", target: "host"))
        XCTAssertFalse(send.consume(name: "delegate_to", arguments: "different task", conversationId: "source", target: "host"))
    }

    func testH01UnauthorizedHandoffAndDelegateProduceZeroBodyAndAttachmentUploads() async throws {
        final class UploadCounter: @unchecked Sendable {
            var bodyUploads = 0
            var attachmentUploads = 0
        }
        let counter = UploadCounter()
        var historyReads = 0
        var delegateCalls = 0
        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path.contains("/relay") { counter.attachmentUploads += 1 }
            if path.contains("/handoff") || path.contains("/dialogue") { counter.bodyUploads += 1 }
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let suite = "test.h01.ios.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mac-1", deviceName: "Mac Studio", platform: "macos",
                protocol: "device-tool/1", appVersion: "2.9.0", tools: ["mac_run_task"],
                consent: [:], live: true, updatedAtMs: 100
            )
        ]

        // Normal local turn suggestion without host authorization -> 0 history reads, 0 attachment uploads, 0 body uploads
        let handoffOut = await IOSRelayToolService.execute(
            name: "handoff_to_device",
            arguments: #"{"deviceId":"mac-1","pendingTask":"继续处理"}"#,
            conversationId: "conv-local-1",
            store: store,
            clientProvider: { client },
            handoffProvider: { _, _ in
                historyReads += 1
                counter.attachmentUploads += 1
                return nil
            }
        )
        let handoffObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(handoffOut.utf8)) as? [String: Any])
        XCTAssertEqual(handoffObj["ok"] as? Bool, false)
        XCTAssertEqual(handoffObj["status"] as? String, "pending_confirmation")
        XCTAssertEqual(handoffObj["error"] as? String, "egress_authorization_required")

        let delegateOut = await IOSRelayToolService.execute(
            name: "delegate_to",
            arguments: #"{"target":"cloud","task":"帮我整理本机聊天里的敏感信息"}"#,
            conversationId: "conv-local-1",
            store: store,
            clientProvider: { client },
            delegateExecutor: { _, _, _ in
                delegateCalls += 1
                counter.bodyUploads += 1
                return .success(.init(status: .done, summary: "done", detailText: "done", attachments: [], workItemId: nil))
            }
        )
        let delegateObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(delegateOut.utf8)) as? [String: Any])
        XCTAssertEqual(delegateObj["ok"] as? Bool, false)
        XCTAssertEqual(delegateObj["status"] as? String, "pending_confirmation")
        XCTAssertEqual(delegateObj["error"] as? String, "egress_authorization_required")

        // Mismatched conversation or target authorization is also rejected
        let wrongTargetOut = await IOSRelayToolService.execute(
            name: "delegate_to",
            arguments: #"{"target":"cloud","task":"整理"}"#,
            conversationId: "conv-local-1",
            store: store,
            clientProvider: { client },
            delegateExecutor: { _, _, _ in
                delegateCalls += 1
                return .success(.init(status: .done, summary: "done", detailText: "done", attachments: [], workItemId: nil))
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: "delegate_to", arguments: #"{"target":"cloud","task":"整理"}"#, conversationId: "conv-local-1",
                target: "mac"
            )
        )
        XCTAssertTrue(wrongTargetOut.contains("egress_authorization_required"))

        XCTAssertEqual(historyReads, 0)
        XCTAssertEqual(delegateCalls, 0)
        XCTAssertEqual(counter.bodyUploads, 0)
        XCTAssertEqual(counter.attachmentUploads, 0)
    }

    func testH01ReturnResultStrictlyBindsToOriginDeviceAndConversation() async throws {
        final class Recorder: @unchecked Sendable {
            var targetDeviceId: String?
            var targetConversationId: String?
        }
        let recorder = Recorder()
        let client = makeStubClient { request in
            if let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                recorder.targetDeviceId = obj["targetDeviceId"] as? String
                recorder.targetConversationId = obj["targetConversationId"] as? String
            }
            return (200, Data(#"{"id":"hoff-ret-1","sourceDeviceId":"ios-self","sourceDeviceName":"iPhone","sourcePlatform":"ios","title":"T","summary":"S","messageCount":1,"createdAtMs":10,"expiresAtMs":9999999999000}"#.utf8))
        }
        let convId = "conv-return-\(UUID().uuidString.lowercased())"
        IOSHandoffOriginStore.save(
            .init(handoffId: "h-orig", sourceDeviceId: "mac-origin", sourceDeviceName: "Mac Studio", sourceConversationId: "orig-conv-42"),
            for: convId
        )

        // Model attempts to forge a different deviceId & targetConversationId, but execution binds strictly to stored origin.
        let out = await IOSRelayToolService.execute(
            name: "handoff_to_device",
            arguments: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#,
            conversationId: convId,
            clientProvider: { client },
            handoffProvider: { targetId, pending in
                CrossDeviceHandoffBuilder.buildRequest(
                    targetDeviceId: targetId,
                    sourceDeviceName: "iPhone",
                    sourceConversationId: convId,
                    title: "Result",
                    summary: "Done",
                    messages: [CrossDeviceHandoffMessage(role: "assistant", text: "结果")],
                    pendingTask: pending
                )
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: "handoff_to_device", arguments: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#, conversationId: convId,
                target: "mac-origin",
                targetConversationId: "orig-conv-42"
            )
        )
        XCTAssertTrue(out.contains("hoff-ret-1"))
        XCTAssertEqual(recorder.targetDeviceId, "mac-origin")
        XCTAssertEqual(recorder.targetConversationId, "orig-conv-42")
    }

    func testRemoveDeviceProtectsSelfAndClearsOnlyConfirmedPeer() async throws {
        let suite = "test.remove.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let connection = MacGatewayConnection(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"],
            port: 443, fingerprint: "fixture", deviceId: "me")
        let snapshot = IOSPairedDeviceCapabilitiesSnapshot(deviceId: "old", deviceName: "旧手机", platform: "ios",
            protocol: "device-tool/1", appVersion: "1", tools: [], consent: [:], live: false, updatedAtMs: 1)
        let trusted = PeerDirectTrustedPeer(deviceId: "old", name: "旧手机", platform: "ios", spkiSha256: "pin",
            tools: [], consent: [:], updatedAtMs: 1)
        final class Recorder: @unchecked Sendable { var methods: [String] = [] }
        let recorder = Recorder()
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 443, fingerprint: "fixture", token: "test-token",
            transport: { [weak store] request, _ in
                let url = try XCTUnwrap(request.url)
                recorder.methods.append(request.httpMethod ?? "")
                if request.httpMethod == "GET" {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!)
                }
                XCTAssertEqual(url.path, "/v2/devices/old")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
                XCTAssertNil(request.httpBody)
                if recorder.methods.count == 1 {
                    let pending = await store?.removingDeviceIds
                    XCTAssertEqual(pending, ["old"])
                    try await store?.removeDevice(deviceId: "old")
                }
                return (Data(#"{"ok":true,"removed":true,"deviceId":"old"}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        store.configureForTesting(connection: connection, client: client)
        let domain = try XCTUnwrap(store.currentPeerDirectTrustDomain)
        store.peerDirectTrustStore.setPeersForTesting([trusted], domain: domain)
        store.peerDirectTrustedPeers = [trusted]
        var other = snapshot
        other.deviceId = "other"
        store.pairedDevicesCapabilities = [snapshot, other]
        XCTAssertFalse(store.canRemoveDevice("me"))
        XCTAssertTrue(store.canRemoveDevice("old"))
        do { try await store.removeDevice(deviceId: "me"); XCTFail("Must not delete self") } catch {}
        XCTAssertTrue(recorder.methods.isEmpty)
        try await store.removeDevice(deviceId: "old")
        XCTAssertEqual(recorder.methods, ["DELETE", "GET"])
        XCTAssertTrue(store.removingDeviceIds.isEmpty)
        XCTAssertEqual(store.pairedDeviceListEntries.map(\.deviceId), ["other"])
        XCTAssertNil(store.peerDirectTrustStore.peer(forDeviceId: "old", in: domain))
    }

    func testDeviceRemovalDistinguishesGoneOldServerAndInvalidReceipts() async throws {
        let suite = "test.remove.responses.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let snapshot = IOSPairedDeviceCapabilitiesSnapshot(deviceId: "old", deviceName: "旧设备", platform: "ios",
            protocol: "device-tool/1", appVersion: "1", tools: [], consent: [:], live: false, updatedAtMs: 1)
        for (code, body) in [(400, #"{"error":"cannot_remove_self"}"#),
                             (404, #"{"error":"not_found"}"#), (405, ""),
                             (200, #"{"ok":true,"deviceId":"other","removed":true}"#),
                             (404, #"{"error":"device_not_found"}"#)] {
            store.configureForTesting(connection: .init(gatewayId: "gw", name: "cloud", addrs: ["127.0.0.1"],
                port: 443, fingerprint: "fp", deviceId: "me"), client: makeStubClient { request in
                if request.httpMethod == "GET" { return (500, Data()) }
                return (code, Data(body.utf8))
            })
            store.pairedDevicesCapabilities = [snapshot]
            let gone = body.contains("device_not_found")
            do {
                try await store.removeDevice(deviceId: "old")
                XCTAssertTrue(gone)
            } catch {
                XCTAssertFalse(gone)
                if code == 400 { XCTAssertEqual(error.localizedDescription, "不能移除当前设备，请使用「断开」") }
                if code == 404 || code == 405 { XCTAssertTrue(error.localizedDescription.contains("升级云端")) }
            }
            XCTAssertEqual(store.pairedDeviceListEntries.isEmpty, gone)
            XCTAssertTrue(store.removingDeviceIds.isEmpty)
        }
        store.client = makeStubClient { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v2/devices/capabilities")
            return (200, Data("[]".utf8))
        }
        store.pairedDevicesCapabilities = [snapshot]
        let refreshed = expectation(description: "authoritative device list updated")
        _ = withObservationTracking { store.pairedDevicesCapabilities } onChange: { refreshed.fulfill() }
        await store.handleCrossDeviceStreamEvent(.init(eventSeq: 1, eventId: "gone", type: "device.removed",
            occurredAtMs: 1, conversationId: nil, payloadData: Data(#"{"deviceId":"old"}"#.utf8)))
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertTrue(store.pairedDeviceListEntries.isEmpty)
    }

    func testRemovalDoesNotBlockStreamOrResurrectLateListAndAllowsRepairing() async throws {
        let suite = "test.remove.order.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults)
        let old = IOSPairedDeviceCapabilitiesSnapshot(deviceId: "phone", deviceName: "旧手机", platform: "ios",
            protocol: "device-tool/1", appVersion: "1", tools: [], consent: [:], live: false, updatedAtMs: 1)
        var pairedAgain = old
        pairedAgain.deviceName = "重新配对的手机"
        pairedAgain.updatedAtMs = 2
        let staleData = try JSONEncoder().encode([old])
        let freshData = try JSONEncoder().encode([pairedAgain])
        let started = expectation(description: "old GET in flight")
        let returned = expectation(description: "removal frame completes before GET")
        let oldGate = AsyncStream<Void>.makeStream()
        let refreshGate = AsyncStream<Void>.makeStream()
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 443, fingerprint: "fixture", token: "test-token",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(request.httpMethod, "GET")
                let data: Data
                switch await requests.next() {
                case 1:
                    started.fulfill()
                    for await _ in oldGate.stream {}
                    data = staleData
                case 2:
                    for await _ in refreshGate.stream {}
                    data = Data("[]".utf8)
                default:
                    data = freshData
                }
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        store.configureForTesting(connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"],
            port: 443, fingerprint: "fixture", deviceId: "me"), client: client)
        store.pairedDevicesCapabilities = [old]
        let late = Task { await store.refreshPairedDevicesCapabilities() }
        await fulfillment(of: [started], timeout: 2)
        let updated = expectation(description: "post-removal GET applied")
        _ = withObservationTracking { store.pairedDevicesCapabilities } onChange: { updated.fulfill() }
        Task {
            await store.handleCrossDeviceStreamEvent(.init(eventSeq: 1, eventId: "gone", type: "device.removed",
                occurredAtMs: 1, conversationId: nil, payloadData: Data(#"{"deviceId":"phone"}"#.utf8)))
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(store.lastCrossDeviceEventSeq, 1)
        refreshGate.continuation.finish()
        await fulfillment(of: [updated], timeout: 2)
        XCTAssertTrue(store.pairedDeviceListEntries.isEmpty)
        oldGate.continuation.finish()
        await late.value
        XCTAssertTrue(store.pairedDeviceListEntries.isEmpty)
        await store.refreshPairedDevicesCapabilities()
        XCTAssertEqual(store.pairedDevicesCapabilities, [pairedAgain])
    }

    // MARK: - Device Manual Rename (`PATCH /v2/devices/{deviceId}`)

    func testRenameDeviceSendsPatchUpdatesLocalStateAndTriggersRefresh() async throws {
        final class Recorder: @unchecked Sendable {
            var requests: [(method: String, path: String, auth: String?, body: [String: Any]?)] = []
            var failCapabilitiesRefresh = false
            var latestDeviceName = "PMA110"
        }
        let recorder = Recorder()

        let suite = "test.xdev.rename.ios.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "android-oppo-1",
                deviceName: "PMA110",
                platform: "android",
                protocol: "device-tool/1",
                appVersion: "2.9.0",
                tools: ["screen.snapshot"],
                consent: [:],
                live: true,
                updatedAtMs: 1_765_000_000_000
            )
        ]
        store.client = makeStubClient { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let bodyObj = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            recorder.requests.append((method, path, auth, bodyObj))

            if method == "PATCH", path == "/v2/devices/android-oppo-1" {
                let requestedName = (bodyObj?["name"] as? String) ?? ""
                recorder.latestDeviceName = requestedName
                let resp = #"{"ok":true,"deviceId":"android-oppo-1","name":"\#(requestedName)"}"#
                return (200, Data(resp.utf8))
            }
            if method == "GET", path == "/v2/devices/capabilities" {
                if recorder.failCapabilitiesRefresh {
                    return (500, Data(#"{"error":"transient"}"#.utf8))
                }
                let list = """
                [
                  {
                    "deviceId": "android-oppo-1",
                    "deviceName": "\(recorder.latestDeviceName)",
                    "platform": "android",
                    "protocol": "device-tool/1",
                    "appVersion": "2.9.0",
                    "tools": ["screen.snapshot"],
                    "consent": {},
                    "live": true,
                    "updatedAtMs": 1765000002000
                  }
                ]
                """
                return (200, Data(list.utf8))
            }
            return (404, Data())
        }

        let result = await store.renameDevice(deviceId: "android-oppo-1", name: "  OPPO Find X9 Ultra \n")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.name, "OPPO Find X9 Ultra")
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(store.pairedDevicesCapabilities.first?.deviceName, "OPPO Find X9 Ultra")
        XCTAssertEqual(store.pairedDeviceListEntries.first?.name, "OPPO Find X9 Ultra")

        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(recorder.requests[0].method, "PATCH")
        XCTAssertEqual(recorder.requests[0].path, "/v2/devices/android-oppo-1")
        XCTAssertEqual(recorder.requests[0].auth, "Bearer test-token")
        XCTAssertEqual(recorder.requests[0].body?["name"] as? String, "OPPO Find X9 Ultra")
        XCTAssertEqual(recorder.requests[1].method, "GET")
        XCTAssertEqual(recorder.requests[1].path, "/v2/devices/capabilities")

        // Even if the follow-up capabilities refresh fails transiently, the optimistic local rename remains intact.
        recorder.failCapabilitiesRefresh = true
        let second = await store.renameDevice(deviceId: "android-oppo-1", name: "Find X9 Ultra 主力机")
        XCTAssertTrue(second.ok)
        XCTAssertEqual(store.pairedDevicesCapabilities.first?.deviceName, "Find X9 Ultra 主力机")
    }

    func testRenameDeviceValidationAndFriendlyChineseErrors() async {
        final class Counter: @unchecked Sendable {
            var requestCount = 0
            var nextStatus = 500
            var nextBody = #"{"error":"internal_raw_code","detail":"stack"}"#
        }
        let counter = Counter()

        let suite = "test.xdev.rename.err.ios.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)

        // 1) Unpaired client
        let unpaired = await store.renameDevice(deviceId: "dev-1", name: "Xiaomi 18")
        XCTAssertFalse(unpaired.ok)
        XCTAssertEqual(unpaired.errorMessage, "请先连接 Amber 云端后再重命名设备")

        store.client = makeStubClient { _ in
            counter.requestCount += 1
            return (counter.nextStatus, Data(counter.nextBody.utf8))
        }

        // 2) Blank / over-64 rejected locally without network round-trip
        let blank = await store.renameDevice(deviceId: "dev-1", name: "   \n ")
        XCTAssertFalse(blank.ok)
        XCTAssertEqual(blank.errorMessage, "设备名称需为 1 到 64 个字符")
        let tooLong = await store.renameDevice(deviceId: "dev-1", name: String(repeating: "A", count: 65))
        XCTAssertFalse(tooLong.ok)
        XCTAssertEqual(tooLong.errorMessage, "设备名称需为 1 到 64 个字符")
        XCTAssertEqual(counter.requestCount, 0)

        // 3) 500 raw JSON error -> concise Chinese message without HTTP status or JSON
        let serverErr = await store.renameDevice(deviceId: "dev-1", name: "Xiaomi 18")
        XCTAssertFalse(serverErr.ok)
        let serverMsg = serverErr.errorMessage ?? ""
        XCTAssertFalse(serverMsg.isEmpty)
        XCTAssertFalse(serverMsg.contains("500"))
        XCTAssertFalse(serverMsg.contains("HTTP"))
        XCTAssertFalse(serverMsg.contains("{"))
        XCTAssertFalse(serverMsg.contains("internal_raw_code"))

        // 4) 404 -> concise Chinese message without HTTP status or JSON
        counter.nextStatus = 404
        counter.nextBody = #"{"error":"not_found"}"#
        let notFoundErr = await store.renameDevice(deviceId: "dev-1", name: "Xiaomi 18")
        XCTAssertFalse(notFoundErr.ok)
        let notFoundMsg = notFoundErr.errorMessage ?? ""
        XCTAssertFalse(notFoundMsg.isEmpty)
        XCTAssertFalse(notFoundMsg.contains("404"))
        XCTAssertFalse(notFoundMsg.contains("not_found"))
    }

    // MARK: - APNs Standby Wakeup Contract (§1 Three-State, §2 device_call_wakeup, §3 handoff 22s Fast Reply)

    func testThreeStateDevicePresenceDecodingSortingAndDisplay() throws {
        let json = """
        [
          {
            "deviceId": "offline-new",
            "deviceName": "旧 iPad",
            "platform": "ios",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": [],
            "consent": {},
            "live": false,
            "updatedAtMs": 5000
          },
          {
            "deviceId": "standby-old",
            "deviceName": "iPhone 17",
            "platform": "ios",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["device_status"],
            "consent": {"deviceStatus": true},
            "live": false,
            "pushReachable": true,
            "updatedAtMs": 2000
          },
          {
            "deviceId": "online-old",
            "deviceName": "MacBook Pro",
            "platform": "macos",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["screen.snapshot"],
            "consent": {},
            "live": true,
            "pushReachable": false,
            "updatedAtMs": 1000
          },
          {
            "deviceId": "standby-new",
            "deviceName": "iPhone 18 Pro",
            "platform": "ios",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["device_status"],
            "consent": {"deviceStatus": true},
            "live": false,
            "pushReachable": true,
            "updatedAtMs": 4000
          },
          {
            "deviceId": "online-new",
            "deviceName": "Mac Studio",
            "platform": "macos",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["screen.snapshot"],
            "consent": {},
            "live": true,
            "pushReachable": true,
            "updatedAtMs": 3000
          },
          {
            "deviceId": "offline-old",
            "deviceName": "备用 Android",
            "platform": "android",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": [],
            "consent": {},
            "live": false,
            "pushReachable": false,
            "updatedAtMs": 1500
          }
        ]
        """
        let snapshots = try JSONDecoder().decode([IOSPairedDeviceCapabilitiesSnapshot].self, from: Data(json.utf8))
        XCTAssertEqual(snapshots.first(where: { $0.deviceId == "offline-new" })?.pushReachable, false)
        XCTAssertEqual(snapshots.first(where: { $0.deviceId == "standby-new" })?.pushReachable, true)

        let suite = "test.xdev.standby.ios.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.pairedDevicesCapabilities = snapshots

        let entries = store.pairedDeviceListEntries
        XCTAssertEqual(
            entries.map(\.deviceId),
            ["online-new", "online-old", "standby-new", "standby-old", "offline-new", "offline-old"]
        )
        XCTAssertEqual(entries[0].presenceState, .online)
        XCTAssertEqual(entries[0].statusDisplayText, "在线")
        XCTAssertEqual(entries[2].presenceState, .standby)
        XCTAssertEqual(entries[2].statusDisplayText, "待机 · 推送可达")
        XCTAssertEqual(entries[4].presenceState, .offline)
        XCTAssertEqual(entries[4].statusDisplayText, "离线")
    }

    func testDeviceCallWakeupPollExecutesInBackgroundWithoutStartingPersistentLoop() async throws {
        final class StubTransport: IOSDeviceToolTransport, @unchecked Sendable {
            private let lock = NSLock()
            var pollWaits: [Int] = []
            var submittedResults: [(callId: String, payload: IOSDeviceCallResultPayload)] = []
            var responses: [[IOSDeviceCallItem]]

            init(responses: [[IOSDeviceCallItem]]) {
                self.responses = responses
            }

            func putDeviceCapabilities(_ payload: IOSDeviceCapabilitiesPayload) async throws {}

            func pollDeviceCalls(waitSeconds: Int) async throws -> [IOSDeviceCallItem] {
                lock.withLock {
                    pollWaits.append(waitSeconds)
                    return responses.isEmpty ? [] : responses.removeFirst()
                }
            }

            func submitDeviceCallResult(callId: String, payload: IOSDeviceCallResultPayload) async throws -> Int {
                lock.withLock {
                    submittedResults.append((callId, payload))
                }
                return 200
            }

            func createRelayItem(_ request: IOSRelayItemCreateRequest) async throws -> IOSRelayItemMetadata {
                IOSRelayItemMetadata(
                    id: "relay-1", kind: request.kind, sourceDeviceId: "ios-self",
                    sourceDeviceName: "iPhone", sourcePlatform: "ios",
                    targetDeviceId: request.targetDeviceId, mimeType: request.mimeType,
                    filename: request.filename, byteSize: 0, textPreview: nil,
                    createdAtMs: 0, expiresAtMs: 0
                )
            }
        }

        let suite = "test.xdev.wakeup.poll.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = IOSDeviceToolConsentStore(defaults: defaults)
        consent.deviceStatus = true
        let executor = IOSDeviceToolExecutor(
            consentStore: consent,
            statusProvider: { ["batteryLevel": 0.88, "charging": false] }
        )
        let callItem = IOSDeviceCallItem(
            callId: "call-bg-1",
            tool: "device_status",
            args: [:],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1_000) + 15_000
        )
        // First poll empty, second short poll delivers the queued device_status call.
        let transport = StubTransport(responses: [[], [callItem]])
        let loop = IOSDeviceToolLoop(executor: executor, isAppActive: false)
        loop.attach(transport: transport)
        XCTAssertFalse(loop.isRunning, "Background attach must not start a persistent poll loop")

        let handled = await loop.performWakeupPollAndExecute(waitSeconds: 6, maxPolls: 2, budgetSeconds: 20.0)
        XCTAssertTrue(handled)
        XCTAssertEqual(transport.pollWaits, [6, 6])
        XCTAssertEqual(transport.submittedResults.count, 1)
        XCTAssertEqual(transport.submittedResults.first?.callId, "call-bg-1")
        XCTAssertEqual(transport.submittedResults.first?.payload.status, "ok")
        XCTAssertEqual(loop.handledCallsCount, 1)
        XCTAssertFalse(loop.isRunning, "Wakeup poll must not leave a persistent loop running in background")
    }

    func testRemoteNotificationDeviceCallWakeupForegroundBackgroundAndExpiration() async {
        let delegate = AmberAppDelegate()

        // 1) Foreground: immediate poll (wait=0, maxPolls=1), no background task.
        var fgBeginCount = 0
        var fgPollArgs: (Int, Int)?
        let fgResult = await delegate.handleRemoteNotification(
            userInfo: ["type": "device_call_wakeup", "tool": "device_status"],
            isForeground: true,
            restorePairing: {},
            performDeviceCallWakeup: { wait, maxPolls, _ in
                fgPollArgs = (wait, maxPolls)
                return true
            },
            beginBackgroundTask: { _, _ in
                fgBeginCount += 1
                return UIBackgroundTaskIdentifier(rawValue: 101)
            },
            endBackgroundTask: { _ in }
        )
        XCTAssertEqual(fgResult, .newData)
        XCTAssertEqual(fgBeginCount, 0)
        XCTAssertEqual(fgPollArgs?.0, 0)
        XCTAssertEqual(fgPollArgs?.1, 1)

        // 2) Background: acquires amber.device_call.wakeup task (wait=6, maxPolls=2) and ends it once.
        var bgTaskName: String?
        var bgEndedIds: [UIBackgroundTaskIdentifier] = []
        var bgPollArgs: (Int, Int, TimeInterval)?
        let bgResult = await delegate.handleRemoteNotification(
            userInfo: ["type": "device_call_wakeup", "tool": "device_status"],
            isForeground: false,
            restorePairing: {},
            performDeviceCallWakeup: { wait, maxPolls, budget in
                bgPollArgs = (wait, maxPolls, budget)
                return true
            },
            beginBackgroundTask: { name, _ in
                bgTaskName = name
                return UIBackgroundTaskIdentifier(rawValue: 202)
            },
            endBackgroundTask: { id in
                bgEndedIds.append(id)
            },
            deviceCallBudget: .seconds(20)
        )
        XCTAssertEqual(bgResult, .newData)
        XCTAssertEqual(bgTaskName, "amber.device_call.wakeup")
        XCTAssertEqual(bgPollArgs?.0, 6)
        XCTAssertEqual(bgPollArgs?.1, 2)
        XCTAssertEqual(bgPollArgs?.2 ?? 0, 20.0, accuracy: 0.1)
        XCTAssertEqual(bgEndedIds, [UIBackgroundTaskIdentifier(rawValue: 202)])

        // 3) Background expiration handler cancels work immediately and ends background task exactly once.
        var expiredEndedIds: [UIBackgroundTaskIdentifier] = []
        var observedCancel = false
        let expiredResult = await delegate.handleRemoteNotification(
            userInfo: ["type": "device_call_wakeup", "tool": "device_status"],
            isForeground: false,
            restorePairing: {},
            performDeviceCallWakeup: { _, _, _ in
                do {
                    try await Task.sleep(for: .seconds(5))
                    return true
                } catch {
                    observedCancel = true
                    return false
                }
            },
            beginBackgroundTask: { _, expirationHandler in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(40))
                    expirationHandler()
                }
                return UIBackgroundTaskIdentifier(rawValue: 303)
            },
            endBackgroundTask: { id in
                expiredEndedIds.append(id)
            },
            deviceCallBudget: .seconds(20)
        )
        XCTAssertEqual(expiredResult, .noData)
        XCTAssertTrue(observedCancel)
        XCTAssertEqual(expiredEndedIds, [UIBackgroundTaskIdentifier(rawValue: 303)])
    }

    func testRemoteNotificationHandoffOrderingAndBackgroundFastReplyLifecycle() async throws {
        // 1) Verify Persist-Before-Ack strictly precedes amber.handoff.bg_reply in background,
        //    while foreground runs normal allowAutoReply=true without background task.
        let delegate = AmberAppDelegate()
        var events: [String] = []
        var bgEndedIds: [UIBackgroundTaskIdentifier] = []
        let bgRes = await delegate.handleRemoteNotification(
            userInfo: ["type": "handoff", "roundtripId": "rt_order_1"],
            isForeground: false,
            restorePairing: { events.append("restore") },
            refreshIncomingHandoffs: { allowAutoReply in
                events.append("refresh:\(allowAutoReply)")
                return true
            },
            hasPendingRoundtripReplies: {
                events.append("check_pending")
                return true
            },
            attemptBackgroundFastRoundtripReplies: {
                events.append("fast_reply")
                return true
            },
            beginBackgroundTask: { name, _ in
                events.append("begin:\(name)")
                return UIBackgroundTaskIdentifier(rawValue: 404)
            },
            endBackgroundTask: { id in
                bgEndedIds.append(id)
                events.append("end")
            },
            handoffReplyBudget: .seconds(22)
        )
        XCTAssertEqual(bgRes, .newData)
        XCTAssertEqual(events, ["restore", "refresh:false", "check_pending", "begin:amber.handoff.bg_reply", "fast_reply", "end"])
        XCTAssertEqual(bgEndedIds, [UIBackgroundTaskIdentifier(rawValue: 404)])

        var fgAllowAutoReply: Bool?
        var fgFastReplyCalled = false
        _ = await delegate.handleRemoteNotification(
            userInfo: ["type": "handoff"],
            isForeground: true,
            restorePairing: {},
            refreshIncomingHandoffs: { allow in
                fgAllowAutoReply = allow
                return true
            },
            attemptBackgroundFastRoundtripReplies: {
                fgFastReplyCalled = true
                return true
            }
        )
        XCTAssertEqual(fgAllowAutoReply, true)
        XCTAssertFalse(fgFastReplyCalled)

        // 2) End-to-end ChatViewModel background fast reply:
        //    (a) success commits local assistant message (no duplicates), advances pending_return -> returned, sends tools=[]
        //    (b) needs-tools sentinel leaves pending_reply untouched (never failed, no return_result, no draft message)
        //    (c) cancellation/timeout cleanly rolls back with pending_reply intact (never failed, no return_result, no draft)
        final class FakeFastReplyProvider: IOSAgentTextProvider, @unchecked Sendable {
            private let lock = NSLock()
            var capturedToolCounts: [Int] = []
            var capturedBuiltInToolCounts: [Int] = []
            var handler: @Sendable ([UIMessage], TextGenerationParams) async throws -> String

            init(handler: @escaping @Sendable ([UIMessage], TextGenerationParams) async throws -> String) {
                self.handler = handler
            }

            func generateText(
                providerSetting: ProviderSetting,
                messages: [UIMessage],
                params: TextGenerationParams
            ) async throws -> MessageChunk {
                let currentHandler = lock.withLock { () -> @Sendable ([UIMessage], TextGenerationParams) async throws -> String in
                    capturedToolCounts.append(params.tools.count)
                    capturedBuiltInToolCounts.append(params.model.tools.count)
                    return handler
                }

                let replyText = try await currentHandler(messages, params)
                let now = Kotlinx_datetimeLocalDateTime(
                    year: 2026, month: 12, day: 6, hour: 12, minute: 0, second: 0, nanosecond: 0
                )
                let msg = UIMessage(
                    id: KotlinUuid.companion.random(),
                    role: MessageRole.assistant,
                    parts: [UIMessagePart.Text(text: replyText, metadata: nil)],
                    annotations: [],
                    createdAt: now,
                    finishedAt: now,
                    modelId: params.model.id,
                    usage: nil,
                    translation: nil
                )
                return MessageChunk(
                    id: "chunk-\(UUID().uuidString)",
                    model: params.model.modelId,
                    choices: [UIMessageChoice(index: 0, delta: nil, message: msg, finishReason: "stop")],
                    usage: nil
                )
            }
        }

        let suite = "test.xdev.bgfast.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roundtripStore = IOSPendingRoundtripReplyStore(defaults: defaults)

        var credentials: [String: String] = [:]
        let sharedSettings = IOSSharedSettingsStore(
            userDefaults: UserDefaults(suiteName: "settings.\(suite)")!,
            loadCredential: { credentials[$0] },
            storeCredential: { key, val in credentials[key] = val; return true },
            deleteCredential: { key in credentials.removeValue(forKey: key); return true }
        )
        let model = Model(
            modelId: "fast-test-model",
            displayName: "Fast Test",
            id: KotlinUuid.companion.random(),
            type: ModelType.chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: Set<BuiltInTools>([BuiltInTools.Search.shared]),
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let providerSetting = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "TestOpenAI",
            models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "sk-test-key",
            baseUrl: "https://example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: false,
            authMode: OpenAIAuthMode.apiKey,
            brand: OpenAIBrand.generic
        )
        sharedSettings.addProvider(providerSetting)
        sharedSettings.selectChatModelAsDefault(model.id.toHexDashString())

        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("bgfast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let fakeProvider = FakeFastReplyProvider { _, _ in "今晚可以吃番茄鸡蛋面，简单又暖胃。" }
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            sharedSettings: sharedSettings,
            autoGenerateResponses: true,
            auxiliaryTextProvider: fakeProvider
        )
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()
        let gateway = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        gateway.configureForTesting(connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"],
            port: 47821, fingerprint: "test", deviceId: "ios-self"), client: makeStubClient { _ in (404, Data()) })
        gateway.pairedDevicesCapabilities = [.init(deviceId: "mac-1", deviceName: "Mac Studio", platform: "macos",
            protocol: "test", appVersion: "1", tools: [], consent: [:], live: true, updatedAtMs: 1)]
        viewModel.roundtripGateway = gateway

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        func makeHandoff(roundtripId: String, text: String) -> IOSHandoffItem {
            IOSHandoffItem(
                id: "hnd-\(roundtripId)",
                kind: "continue",
                roundtripId: roundtripId,
                autoReturn: true,
                sourceConversationId: "mac-conv-1",
                host: "local",
                title: "跨端消息",
                summary: text,
                messages: [CrossDeviceHandoffMessage(role: "user", text: text)],
                pendingTask: text,
                sourceDeviceId: "mac-1",
                sourceDeviceName: "Mac Studio",
                sourcePlatform: "macos",
                targetDeviceId: "ios-self",
                createdAtMs: nowMs,
                expiresAtMs: nowMs + 900_000
            )
        }

        // (a) Success path
        let ingestedOK = await viewModel.ingestCrossDeviceRoundtripMessage(
            makeHandoff(roundtripId: "rt_bg_ok", text: "晚上吃什么好？"),
            triggerReplyImmediately: false,
            roundtripStore: roundtripStore
        )
        XCTAssertTrue(ingestedOK)
        XCTAssertEqual(roundtripStore.record(for: "rt_bg_ok")?.state, .pendingReply)
        XCTAssertEqual(viewModel.messages.count, 1)

        var returnedRecords: [IOSPendingRoundtripReply] = []
        let okReplied = await viewModel.attemptBackgroundFastRoundtripReplies(
            roundtripStore: roundtripStore,
            providerOverride: fakeProvider,
            returnResultSender: { rec, store in
                returnedRecords.append(rec)
                store.transition(roundtripId: rec.roundtripId, expectedStates: [.pendingReturn]) { $0.state = .returned }
                return true
            }
        )
        XCTAssertTrue(okReplied)
        XCTAssertEqual(fakeProvider.capturedToolCounts, [0], "Background fast reply must pass tools = []")
        XCTAssertEqual(fakeProvider.capturedBuiltInToolCounts, [0], "Background fast reply must disable built-in search tools")
        XCTAssertEqual(viewModel.messages.count, 2)
        XCTAssertEqual(viewModel.messages.last?.role, MessageRole.assistant)
        XCTAssertEqual(viewModel.messages.last?.toText(), "今晚可以吃番茄鸡蛋面，简单又暖胃。")
        XCTAssertEqual(returnedRecords.count, 1)
        XCTAssertEqual(returnedRecords.first?.replyText, "今晚可以吃番茄鸡蛋面，简单又暖胃。")
        XCTAssertEqual(roundtripStore.record(for: "rt_bg_ok")?.state, .returned)

        // Calling again must not duplicate bubbles or re-send.
        let repeatReplied = await viewModel.attemptBackgroundFastRoundtripReplies(
            roundtripStore: roundtripStore,
            providerOverride: fakeProvider,
            returnResultSender: { rec, _ in returnedRecords.append(rec); return true }
        )
        XCTAssertFalse(repeatReplied)
        XCTAssertEqual(viewModel.messages.count, 2)
        XCTAssertEqual(returnedRecords.count, 1)

        // (b) Needs-tools sentinel path -> stays pending_reply, no message appended, no return_result sent.
        let ingestedNeedsTools = await viewModel.ingestCrossDeviceRoundtripMessage(
            makeHandoff(roundtripId: "rt_bg_tools", text: "帮我查一下明天 iPhone 日历"),
            triggerReplyImmediately: false,
            roundtripStore: roundtripStore
        )
        XCTAssertTrue(ingestedNeedsTools)
        let messageCountBeforeTools = viewModel.messages.count
        fakeProvider.handler = { _, _ in ChatViewModel.backgroundFastReplyNeedsToolsSentinel }

        let toolsReplied = await viewModel.attemptBackgroundFastRoundtripReplies(
            roundtripStore: roundtripStore,
            providerOverride: fakeProvider,
            returnResultSender: { rec, _ in returnedRecords.append(rec); return true }
        )
        XCTAssertFalse(toolsReplied)
        XCTAssertEqual(viewModel.messages.count, messageCountBeforeTools, "Needs-tools bailout must not write any draft message")
        XCTAssertEqual(roundtripStore.record(for: "rt_bg_tools")?.state, .pendingReply, "Needs-tools must keep record in pending_reply")
        XCTAssertNil(roundtripStore.record(for: "rt_bg_tools")?.replyText)
        XCTAssertEqual(returnedRecords.count, 1, "Must not send any return_result when deferring to foreground")

        // (c) Timeout / cancellation path -> cleanly cancels, no draft message, stays pending_reply (never failed).
        fakeProvider.handler = { _, _ in
            try await Task.sleep(for: .seconds(10))
            return "不会返回的超时内容"
        }
        let timedOutResult = await delegate.handleRemoteNotification(
            userInfo: ["type": "handoff", "roundtripId": "rt_bg_tools"],
            isForeground: false,
            restorePairing: {},
            refreshIncomingHandoffs: { _ in false },
            hasPendingRoundtripReplies: { !roundtripStore.pendingReplies().isEmpty },
            attemptBackgroundFastRoundtripReplies: {
                await viewModel.attemptBackgroundFastRoundtripReplies(
                    roundtripStore: roundtripStore,
                    providerOverride: fakeProvider,
                    returnResultSender: { rec, _ in returnedRecords.append(rec); return true }
                )
            },
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 505) },
            endBackgroundTask: { _ in },
            handoffReplyBudget: .milliseconds(350)
        )
        XCTAssertEqual(timedOutResult, UIBackgroundFetchResult.noData)
        XCTAssertEqual(viewModel.messages.count, messageCountBeforeTools, "Timeout/cancellation must leave zero uncommitted drafts")
        XCTAssertEqual(roundtripStore.record(for: "rt_bg_tools")?.state, .pendingReply, "Timeout/cancellation must keep record as pending_reply, never failed")
        XCTAssertEqual(returnedRecords.count, 1, "Timeout/cancellation must never send partial or failure return_result")
    }

    // MARK: - APNs Environment Resolution from embedded.mobileprovision

    private func makeFakeMobileProvisionData(apsEnvironment: String?) -> Data {
        let entitlementEntry = apsEnvironment.map {
            "<key>aps-environment</key><string>\($0)</string>"
        } ?? ""
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Name</key>
            <string>iOS Team Provisioning Profile</string>
            <key>Entitlements</key>
            <dict>
                \(entitlementEntry)
            </dict>
        </dict>
        </plist>
        """
        // Wrap with non-UTF-8 CMS/PKCS#7 binary header & trailer bytes to mirror real embedded.mobileprovision files.
        var payload = Data([0x30, 0x82, 0xFF, 0xFE, 0x06, 0x09])
        payload.append(Data(xml.utf8))
        payload.append(Data([0xA0, 0x82, 0xFF, 0x00, 0x01]))
        return payload
    }

    func testAPNsEnvironmentDevelopmentProfileMapsToSandboxEvenWithProductionFallback() {
        let profile = makeFakeMobileProvisionData(apsEnvironment: "development")
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: profile, fallback: "production"),
            "sandbox"
        )
    }

    func testAPNsEnvironmentProductionProfileMapsToProductionEvenWithSandboxFallback() {
        let profile = makeFakeMobileProvisionData(apsEnvironment: "production")
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: profile, fallback: "sandbox"),
            "production"
        )
    }

    func testAPNsEnvironmentMissingOrMalformedProfileFallsBackToDefault() {
        // 1) No embedded.mobileprovision (e.g., App Store / TestFlight / Simulator)
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: nil, fallback: "production"),
            "production"
        )
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: nil, fallback: "sandbox"),
            "sandbox"
        )
        // 2) Profile without aps-environment entitlement
        let missingEntitlement = makeFakeMobileProvisionData(apsEnvironment: nil)
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: missingEntitlement, fallback: "production"),
            "production"
        )
        // 3) Malformed binary garbage
        let malformed = Data([0x30, 0x82, 0xFF, 0xFE, 0x00])
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: malformed, fallback: "sandbox"),
            "sandbox"
        )
        // 4) Default fallback matches compile-time build configuration
        XCTAssertEqual(
            MacGatewayStore.resolveAPNsEnvironment(mobileProvisionData: nil),
            MacGatewayStore.defaultAPNsEnvironment
        )
    }
}

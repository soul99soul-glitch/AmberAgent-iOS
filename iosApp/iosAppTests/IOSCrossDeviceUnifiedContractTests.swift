import Foundation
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

    func testInboxBoundaryMillisecondReplayDeduplicatesAllEventTypesAndCards() async throws {
        let suite = "test.xdev.inbox.dedupe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let inboxJSON = """
        {
          "now": 1765000100000,
          "approvals": [{
            "id": "apr-dup-1", "kind": "tool_approval", "toolCallId": "tc-1",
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
        let origin = UUID().uuidString.lowercased()
        CrossDevicePendingCall.save(["call-dup-1": .init(conversationId: origin,
            deviceId: "mac-1", deviceName: "Mac Studio", tool: "device_status")], to: defaults, deviceId: deviceId)
        var insertedCards: [CrossDeviceCard] = []
        var receiptOwners: [String] = []
        var failFirstWrite = true
        store.activeCrossDeviceCardInserter = { card, owner in
            if card.kind == .result, failFirstWrite { return false }
            insertedCards.append(card)
            if let owner { receiptOwners.append(owner) }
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
}

import AVFoundation
import CryptoKit
import SwiftUI
@preconcurrency import Shared
import Foundation
import os
@preconcurrency import GatewayCore
import XCTest
@testable import AmberMac

@MainActor
final class DesktopCrossDevicePhase2Tests: XCTestCase {

    func testDeviceRemovedInvalidatesPendingRosterAndVerifiesSelf() async throws {
        let suite = "amber.device.removed.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            ApprovalStubURLProtocol.setHandler(nil)
        }
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        let paired = DesktopCloudConnection(gatewayId: "test", name: "Test", addrs: [], port: 1,
                                           fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens, autoStartDeviceToolLoop: false)
        let peers: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot] = ["peer", "other"].map {
            .init(deviceId: $0, deviceName: $0, platform: "ios", protocol: "1", appVersion: "1",
                  tools: [], consent: [:], live: true, updatedAtMs: 1)
        }
        store.pairedDevicesCapabilities = peers
        store.deviceListState = .loaded
        let data = try JSONEncoder().encode(peers)
        let started = expectation(description: "旧设备列表正在请求")
        let release = DispatchSemaphore(value: 0)
        ApprovalStubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v2/devices/capabilities")
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return (200, data)
        }
        store.client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "test",
                                          protocolClasses: [ApprovalStubURLProtocol.self])
        let query = Task { await store.refreshPairedDevicesCapabilities() }
        await fulfillment(of: [started], timeout: 2)
        await store.handleSSEFrame(.init(id:"1", event:"device.removed",
            data: #"{"type":"device.removed","payload":{"deviceId":"peer"}}"#))
        XCTAssertEqual(store.pairedDeviceListEntries.map(\.deviceId), ["other"])
        release.signal()
        await query.value
        XCTAssertEqual(store.pairedDeviceListEntries.map(\.deviceId), ["other"])
        XCTAssertEqual(store.connection, paired)
        let verified = expectation(description: "本机收到移除提示后复核鉴权")
        ApprovalStubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/status")
            verified.fulfill()
            return (401, Data())
        }
        await store.handleSSEFrame(.init(id:"2", event:"device.removed", data: #"{"deviceId":"mac"}"#))
        XCTAssertEqual(store.connection, paired)
        await fulfillment(of: [verified], timeout: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while store.connection != nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(store.connection)
        XCTAssertTrue(store.pairedDevicesCapabilities.isEmpty)
    }

    func testDeviceListDiscardsResponseAfterUnpair() async throws {
        let suite = "amber.xdev2.late-devices.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let paired = DesktopCloudConnection(gatewayId: "test", name: "Test", addrs: [], port: 1,
                                            fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens)
        let snapshot = DesktopCloudClient.PairedDeviceCapabilitiesSnapshot(deviceId: "stale", deviceName: "Old",
            platform: "ios", protocol: "1", appVersion: "1", tools: [], consent: [:], live: true, updatedAtMs: 1)
        let response = try JSONEncoder().encode([snapshot])
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        ApprovalStubURLProtocol.setHandler { request in
            if request.url?.path == "/v1/unpair" { return (200, Data()) }
            started.withLock { $0 = true }
            guard release.wait(timeout: .now() + 5) == .success else { return (500, Data()) }
            return (200, response)
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }
        store.client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "test",
                                          protocolClasses: [ApprovalStubURLProtocol.self])
        let query = Task { await store.executeRelayAgentTool(name: CrossDeviceToolNames.deviceList, argumentsJSON: "{}") }
        let deadline = Date().addingTimeInterval(3)
        while !started.withLock({ $0 }), Date() < deadline { await Task.yield() }
        XCTAssertLessThan(Date(), deadline)
        let unpair = Task { await store.unpair() }
        while store.activeCloudClient != nil, Date() < deadline { await Task.yield() }
        XCTAssertNil(store.activeCloudClient)
        release.signal()
        let result = await query.value
        await unpair.value
        XCTAssertTrue(store.pairedDevicesCapabilities.isEmpty)
        XCTAssertTrue(result.contains("connection_changed"))
        XCTAssertFalse(result.contains("stale"))
    }

    func testDelegatedAttachmentRetryUpdatesSameReplyAfterColdReopen() async throws {
        let suite = "amber.xdev2.delegation.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            ApprovalStubURLProtocol.setHandler(nil)
        }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopKMPConversationStorage(directory: directory)
        let original = try await storage.save(DesktopConversation(title: "Original", messages: [.init(role: .user, text: "报告")]))
        let requestId = UUID().uuidString.lowercased()
        let resultID = "result:cloud:\(requestId)"
        let key = "crossDevice.desktopDelegations.local"
        let pending: [String: Any] = ["requestId": requestId, "target": "cloud", "title": "报告",
            "workItemIds": ["work"], "conversationId": original.id.uuidString.lowercased(), "cursor": 0]
        defaults.set(try JSONSerialization.data(withJSONObject: [requestId: pending]), forKey: key)
        func bind(_ workspace: DesktopWorkspace) -> DesktopCloudSelfStore {
            let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                              defaults: defaults, tokens: MemoryCloudTokens())
            store.client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "test",
                                              protocolClasses: [ApprovalStubURLProtocol.self])
            store.activeRemoteAssistantMessageInserter = { [weak workspace] id, label, text, images, owner in
                await workspace?.persistRemoteAssistantReply(resultID: id, sourceLabel: label, text: text,
                    images: images, conversationIdHex: owner) ?? false
            }
            workspace.cloudSelf = store
            return store
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: DesktopKMPProvider(),
                                         initialConversations: [original])
        let first = bind(workspace)
        let page = DesktopCloudDialoguePage(items: [.init(id: "e", kind: "task_result", text: "结果正文", seq: 1,
            attachments: [.init(relayId: "report", mimeType: "text/plain", filename: "report.txt", byteSize: 4)],
            workItemId: "work", outcome: "completed")], nextCursor: 1)
        let event = try JSONEncoder().encode(page)
        ApprovalStubURLProtocol.setHandler { request in
            request.url?.path == "/v2/dialogue/events" ? (200, event) : (503, Data())
        }
        await first.pollDelegatedResults()
        let partial = try XCTUnwrap(workspace.selectedConversation?.messages.last)
        XCTAssertEqual(partial.remoteResultID, resultID)
        XCTAssertTrue(partial.text.contains("结果正文") && partial.text.contains("将重试"))
        XCTAssertTrue(first.isRetryingDelegation(resultID: resultID))
        var grown = try XCTUnwrap(workspace.selectedConversation)
        grown.messages += (0..<100).map { .init(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "row \($0)") }
        _ = try await storage.save(grown)
        let reopened = DesktopWorkspace(settings: settings, storage: storage, provider: DesktopKMPProvider())
        await reopened.waitUntilLoaded()
        XCTAssertFalse(reopened.selectedConversation?.messages.contains { $0.id == partial.id } == true)
        let retry = bind(reopened)
        let item = RelayItemFull(metadata: .init(id: "report", kind: "file", sourceDeviceId: "cloud",
            sourceDeviceName: "Cloud", sourcePlatform: "linux", mimeType: "text/plain", filename: "report.txt",
            byteSize: 4, createdAtMs: 1, expiresAtMs: 9_999_999_999_000), text: "done", dataBase64: nil)
        let file = try JSONEncoder().encode(item)
        // Only the relay remains available, the original terminal event is no longer retrievable.
        ApprovalStubURLProtocol.setHandler { request in
            request.url?.path == "/v2/relay/items/report" ? (200, file) : (404, Data())
        }
        await retry.pollDelegatedResults()
        let full = try await storage.load(original.id)
        let replies = try XCTUnwrap(full?.messages.filter { $0.remoteResultID == resultID })
        XCTAssertEqual(replies.map(\.id), [partial.id])
        let body = try XCTUnwrap(replies.first?.text)
        XCTAssertTrue(body.contains("结果正文"))
        XCTAssertFalse(body.contains("将重试"))
        let urlString = try XCTUnwrap(body.components(separatedBy: "(<").last?.components(separatedBy: ">)").first)
        let local = try XCTUnwrap(URL(string: urlString))
        guard local.isFileURL, local.lastPathComponent == "report.txt" else { return XCTFail("Expected a local file link") }
        defer { try? FileManager.default.removeItem(at: local.deletingLastPathComponent()) }
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "done")
        let remaining = try JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [String: Any]
        XCTAssertEqual(remaining?.count, 0)
    }

    func testOfflineUnpairClearsActiveAuthorizationAndRetriesFailedKeychainRemovalAfterRelaunch() async throws {
        let suite = "amber.xdev2.unpair.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        tokens.rejectDelete = true
        // No addresses forces the real client down its unreachable path without opening a connection.
        let connection = DesktopCloudConnection(gatewayId: "cloud", name: "Test", addrs: [], port: 1,
                                                fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        func makeStore() -> DesktopCloudSelfStore {
            DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                  defaults: defaults, tokens: tokens)
        }
        let store = makeStore()
        XCTAssertNotNil(store.activeCloudToken)
        await store.unpair()
        XCTAssertNil(store.connection)
        XCTAssertNil(store.activeCloudClient)
        XCTAssertNil(store.activeCloudToken)
        XCTAssertNil(store.dialogueSession)
        XCTAssertNil(defaults.data(forKey: "desktop.cloudSelf.connection.v1"))
        XCTAssertNotNil(tokens.load(key: "cloudSelf.deviceToken"))
        XCTAssertTrue(store.credentialCleanupError?.contains("钥匙串") == true)
        XCTAssertTrue(store.notice?.text.contains("云端") == true)

        let reopened = makeStore()
        XCTAssertNil(reopened.connection)
        XCTAssertNil(reopened.activeCloudToken)
        reopened.retryCredentialCleanup()
        XCTAssertNotNil(reopened.credentialCleanupError)
        tokens.rejectDelete = false
        reopened.retryCredentialCleanup()
        XCTAssertNil(tokens.load(key: "cloudSelf.deviceToken"))
        XCTAssertNil(reopened.credentialCleanupError)
        XCTAssertNil(makeStore().credentialCleanupError)
    }

    func testScreenRelayEventsAndHistoricalProjectionKeepOnlyTheScreenshot() async throws {
        let suite = "amber.screen-relay.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: MemoryCloudTokens())
        var cards: [CrossDeviceCard] = []
        store.activeCrossDeviceCardInserter = { card, _ in cards.append(card); return true }
        func event(_ id: String, filename: String) -> DesktopCloudSSEFrame {
            let json = """
            {"type":"relay.created","payload":{"id":"\(id)","kind":"image","sourceDeviceId":"xiaomi",
            "sourceDeviceName":"小米","sourcePlatform":"android","mimeType":"image/jpeg","filename":"\(filename)",
            "byteSize":4,"createdAtMs":1,"expiresAtMs":9999999999000}}
            """
            return .init(id: id, event: "relay.created", data: json)
        }
        await store.handleSSEFrame(event("shot", filename: "virtual-screen-amber-tool.jpg"))
        await store.handleSSEFrame(event("photo", filename: "screen-vacation.jpg"))
        XCTAssertEqual(cards.map(\.cardId), ["file:in:photo"])

        let tool = DesktopToolCall(
            id: "capture", name: CrossDeviceToolNames.relayReceiveItem,
            output: #"{"ok":true,"item":{"id":"shot","filename":"virtual-screen.jpg","mimeType":"image/jpeg"}}"#,
            images: [DesktopMessageImage(url: "data:image/jpeg;base64,/9j/2Q==")]
        )
        var file = try XCTUnwrap(cards.first)
        file.cardId = "file:in:shot"
        file.payload.relayId = "shot"
        var screen = file
        screen.kind = .screen
        screen.cardId = "screen:relay:shot"
        XCTAssertFalse(screen.canRefreshScreen(activeCardID: nil))
        let rows = DesktopTranscriptTurnGrouping.projectRows(messages: [
            .init(role: .assistant, text: "", tools: [tool]),
            .crossDeviceCardMessage(card: file),
            .crossDeviceCardMessage(card: screen),
            .crossDeviceCardMessage(card: try XCTUnwrap(cards.first)),
        ], hidesToolCalls: false)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].element.tools.map(\.id), [tool.id])
        XCTAssertEqual(rows[1].element.crossDeviceCard?.cardId, "file:in:photo")
    }

    // MARK: - 1. §1 Handoff Phase 2 (kind, targetConversationId, source pointer, return_result)

    func testHandoffPhase2RequestEncodingSourcePointerAndReturnResultWriteBack() async throws {
        let suite = "amber.xdev2.handoff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let base = CrossDeviceHandoffBuilder.buildRequest(
            targetDeviceId: "ios-1",
            sourceDeviceName: "MacBook Pro",
            sourceConversationId: "mac-conv-1",
            title: "整理合同要点",
            summary: "已输出 5 条关键风险点",
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: "合同风险清单如下")],
            pendingTask: nil
        )
        var req = DesktopPhase2HandoffCreateRequest(
            from: base,
            kind: .returnResult,
            targetConversationId: "ios-orig-conv-9"
        )
        req.phase = "cancelled"
        let encoded = try JSONEncoder().encode(req)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["phase"] as? String, "cancelled")
        XCTAssertEqual(obj["kind"] as? String, "return_result")
        XCTAssertEqual(obj["targetDeviceId"] as? String, "ios-1")
        XCTAssertEqual(obj["targetConversationId"] as? String, "ios-orig-conv-9")

        // Workspace handoff accept -> saves source pointer; return_result -> writes result card to original conversation.
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let origConv = DesktopConversation(title: "原对话", messages: [DesktopMessage(role: .user, text: "先在手机聊两句")])
        let storage = DesktopMemoryConversationStorage([origConv])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: NoopProvider(), initialConversations: [origConv])
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(gatewayId: "cloud-test", name: "Test", addrs: ["127.0.0.1"], port: 1,
            fingerprint: "test", deviceId: "mac-test")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let cloudStore = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens
        )
        workspace.cloudSelf = cloudStore

        let incoming = DesktopUnifiedHandoffItem(
            id: "hoff-cont-1",
            kind: "continue",
            sourceConversationId: origConv.id.uuidString.lowercased(),
            title: "合同分析",
            summary: "请 Mac 接手分析",
            messages: [CrossDeviceHandoffMessage(role: "user", text: "帮我看合同")],
            pendingTask: "整理要点",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18 Pro",
            sourcePlatform: "ios",
            createdAtMs: 5_000,
            expiresAtMs: 9_999_999_999_000
        )
        let startedConvID = await workspace.continueFromHandoffInCurrentConversation(incoming, autoGreet: false)
        let activeConvID = try XCTUnwrap(startedConvID)
        XCTAssertEqual(activeConvID, origConv.id, "Explicit handoff must continue inside the current conversation")
        let pointer = try XCTUnwrap(workspace.handoffSourcePointer(for: activeConvID))
        XCTAssertEqual(pointer.sourceDeviceId, "ios-1")
        XCTAssertEqual(pointer.sourceDeviceName, "iPhone 18 Pro")
        XCTAssertEqual(pointer.sourceConversationId, origConv.id.uuidString.lowercased())

        let imported = try XCTUnwrap(workspace.conversations.first { $0.id == activeConvID }).messages
        XCTAssertEqual(imported.last?.crossDeviceCard?.cardId, "handoff:continued:hoff-cont-1")
        XCTAssertTrue(pointer.resultMessages(in: imported).isEmpty)
        let afterImport = imported + [DesktopMessage(role: .user, text: "继续处理", state: .complete),
                                     DesktopMessage(role: .assistant, text: "已整理", state: .complete)]
        XCTAssertEqual(pointer.resultMessages(in: afterImport).map(\.text), ["已整理"])

        // Incoming return_result writes an attributed normal assistant message directly into origConv
        let returned = DesktopUnifiedHandoffItem(
            id: "hoff-ret-1",
            kind: "return_result",
            sourceConversationId: activeConvID.uuidString.lowercased(),
            targetConversationId: origConv.id.uuidString.lowercased(),
            title: "合同分析结果",
            summary: "发现 3 处违约条款需修改",
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: "详细条款修改建议已整理完毕")],
            sourceDeviceId: "mac-2",
            sourceDeviceName: "Mac Studio",
            sourcePlatform: "macos",
            targetDeviceId: "mac-test",
            createdAtMs: 6_000,
            expiresAtMs: 9_999_999_999_000
        )
        let applied = await workspace.applyReturnResultHandoff(returned)
        XCTAssertTrue(applied)
        var orphan = returned
        orphan.targetConversationId = UUID().uuidString
        let appliedOrphan = await workspace.applyReturnResultHandoff(orphan)
        XCTAssertFalse(appliedOrphan)
        XCTAssertEqual(workspace.selectedID, activeConvID)
        let updatedOrig = try XCTUnwrap(workspace.conversations.first(where: { $0.id == origConv.id }))
        let returnedMsg = try XCTUnwrap(updatedOrig.messages.last)
        XCTAssertNil(returnedMsg.crossDeviceCard, "Human-readable return_result writes a normal assistant message")
        XCTAssertEqual(returnedMsg.role, .assistant)
        XCTAssertEqual(returnedMsg.remoteSourceLabel, "Mac Studio")
        XCTAssertEqual(returnedMsg.remoteResultID, "handoff:return:hoff-ret-1")
        XCTAssertTrue(returnedMsg.text.contains("详细条款修改建议已整理完毕"))
    }

    // MARK: - 2. §2 B SSE Parser, Backoff, Event Dispatch & Zero-Body Local Notifications

    func testSSEParserAndExponentialBackoffSchedule() {
        var parser = DesktopSSEParser()
        XCTAssertNil(parser.feedLine(": ping 1733238020123"))
        XCTAssertNil(parser.feedLine(""))
        XCTAssertNil(parser.feedLine("id: 1042"))
        XCTAssertNil(parser.feedLine("event: approval.created"))
        XCTAssertNil(parser.feedLine(#"data: {"eventSeq":1042,"type":"approval.created"}"#))
        let frame = parser.feedLine("")
        XCTAssertEqual(frame?.id, "1042")
        XCTAssertEqual(frame?.event, "approval.created")
        XCTAssertEqual(frame?.data, #"{"eventSeq":1042,"type":"approval.created"}"#)

        // Backoff: 1, 2, 4, 8, 15 (±20%)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 0, jitterUnit: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 1, jitterUnit: 0), 2.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 2, jitterUnit: 0), 4.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 3, jitterUnit: 0), 8.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 4, jitterUnit: 0), 15.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 10, jitterUnit: 1.0), 18.0, accuracy: 0.001)
        XCTAssertEqual(DesktopSSEParser.backoffSeconds(attempt: 10, jitterUnit: -1.0), 12.0, accuracy: 0.001)
    }

    func testHandoffSSEHintFetchesUnifiedReturnResultWithAttachments() async throws {
        let suite = "mac.handoff.sse.hint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopCloudSelfStore(
            settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            autoStartDeviceToolLoop: false
        )
        let owner = UUID().uuidString
        let item = DesktopUnifiedHandoffItem(
            id: "return-1", kind: "return_result", targetConversationId: owner,
            summary: "已经完成", messages: [.init(role: "assistant", text: "这是完成结果", attachments: [
                .init(relayId: "relay-1", mimeType: "application/pdf", name: "报告.pdf")
            ])], sourceDeviceId: "phone", sourceDeviceName: "iPhone", sourcePlatform: "ios",
            createdAtMs: 1_000, expiresAtMs: 9_999_999_999_000
        )
        let response = try JSONSerialization.data(withJSONObject: [
            "items": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))]
        ])
        ApprovalStubURLProtocol.setHandler { request in
            if request.url?.path == "/v2/handoff/latest" { return (200, response) }
            return (404, Data())
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", token: "test-token",
            protocolClasses: [ApprovalStubURLProtocol.self]
        )
        var results: [DesktopUnifiedHandoffItem] = []
        store.activeReturnResultHandoffHandler = {
            results.append($0)
            return false
        }
        store.activeIncomingHandoffAutoAcceptor = { _ in
            XCTFail("Return result must not enter the current conversation")
            return false
        }
        let hint = #"{"type":"handoff.created","payload":{"id":"return-1","sourceDeviceId":"phone","targetPlatform":"macos"}}"#
        await store.handleSSEFrame(.init(id: "1", event: "handoff.created", data: hint))
        XCTAssertEqual(results.map(\.targetConversationId), [owner])
        XCTAssertEqual(results.first?.resolvedMessages.first?.attachments?.first?.relayId, "relay-1")
    }

    func testSSEFrameDispatchAndZeroBodyNotifications() async throws {
        let suite = "amber.xdev2.sse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        settings.notificationsEnabled = true
        let fakeDelivery = RecordingNotificationDelivery()
        let notifications = DesktopNotifications(settings: settings, delivery: fakeDelivery)

        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        store.notifications = notifications

        var insertedCards: [CrossDeviceCard] = []
        var insertedOrchCards: [DesktopOrchestrationCard] = []
        store.activeCrossDeviceCardInserter = { card, _ in
            insertedCards.append(card)
            return true
        }
        store.activeOrchestrationCardInserter = { card, _ in
            insertedOrchCards.append(card)
            return true
        }

        // 1) approval.created with sensitive detail -> card & pending list updated; local notification has zero body leak
        let approvalData = #"{"eventSeq":1,"type":"approval.created","payload":{"id":"apr-sec","kind":"tool_approval","toolCallId":"tc-1","toolName":"terminal_exec","detail":"rm -rf sk-secret-12345","highRisk":true,"riskLevel":"L3","requiresLocalApproval":true,"sourceDeviceId":"mac-1","sourcePlatform":"macos","createdAtMs":1000}}"#
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "1", event: "approval.created", data: approvalData))
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.id), ["apr-sec"])
        XCTAssertEqual(insertedCards.first?.kind, .approval)

        // Direct check of zero-body notification templates (plus any background notification fired by SSE above)
        let beforeDirectCount = fakeDelivery.sent.count
        _ = await notifications.notifyCrossDeviceApproval(approvalId: "apr-sec", highRisk: true)
        _ = await notifications.notifyCrossDeviceHandoff(handoffId: "h-1", sourceDeviceName: "iPhone", isReturnResult: false)
        _ = await notifications.notifyCrossDeviceRelay(relayId: "r-1", sourceDeviceName: "iPhone")
        XCTAssertEqual(fakeDelivery.sent.count, beforeDirectCount + 3)
        for note in fakeDelivery.sent {
            XCTAssertFalse(note.body.contains("sk-secret"))
            XCTAssertFalse(note.title.contains("sk-secret"))
        }

        // 2) orchestration.step_updated -> inserts orchestration card
        let orchData = #"{"eventSeq":2,"type":"orchestration.step_updated","payload":{"kind":"orchestration","cardId":"orch_9","sourceDeviceId":"ios-1","sourceDeviceName":"iPhone","title":"拍合同并整理","status":"running","createdAt":2000,"payload":{"taskId":"orch_9","currentStepIndex":1,"steps":[{"stepId":"s1","title":"手机拍照","targetDeviceId":"ios-1","targetDeviceName":"iPhone","tool":"device_media_latest","status":"done","outputSummary":"已获取照片"}]}}}"#
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "2", event: "orchestration.step_updated", data: orchData))
        XCTAssertEqual(insertedOrchCards.count, 1)
        XCTAssertEqual(insertedOrchCards.first?.cardId, "orch_9")

        // 3) approval.resolved removes from pending list
        let resolvedData = #"{"eventSeq":3,"type":"approval.resolved","payload":{"id":"apr-sec","status":"approved","actorDeviceId":"ios-1"}}"#
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "3", event: "approval.resolved", data: resolvedData))
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
    }

    // MARK: - 3. §3 C Mac->Cloud Bridge (Approvals + D6 Remote L3, Tasks Snapshot, External Sessions, mac_schedule_control)

    func testMacCloudBridgeReportsApprovalsHonorsD6RemoteL3AndDegradesOn404() async throws {
        let suite = "amber.xdev2.bridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tasks = DesktopAgentTasks(defaults: defaults)
        await tasks.waitUntilLoaded()
        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: nil),
            defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed) },
            activity: NoopScheduleActivity(),
            timerEnabled: false
        )
        let transport = MockMacReportingTransport()
        var availability = DesktopCloudPhase2FeatureAvailability()

        let previous = AmberControl.BoardItem(id: "session:codex:legacy", kind: .agentSession, column: .needsYou,
                                              title: "旧会话", detail: "等待回复", updatedAt: Date(), waitingForReply: true)
        let decoded = try JSONDecoder().decode(AmberControl.BoardItem.self, from: JSONEncoder().encode(previous))
        XCTAssertEqual(decoded, previous)
        let run = AmberControl.BoardItem(id: "session:amber:task", kind: .run, column: .needsYou,
                                         title: "待审批", detail: "任务", updatedAt: Date())
        let bridge = DesktopCloudMacBridge(
            tasks: tasks,
            scheduler: scheduler,
            boardProvider: { [decoded, run] },
            transportProvider: { transport },
            availabilityProvider: { availability },
            availabilityUpdater: { mutate in mutate(&availability) },
            deviceIdProvider: { "mac-self" }
        )

        // 1) Report L3 terminal_exec approval to cloud
        let convId = UUID()
        let runId = try await tasks.begin(conversationID: convId, title: "整理脚本", cancel: {})
        let approval = DesktopToolApproval(id: "tc-l3", name: "terminal_exec", arguments: #"{"command":"ls -la"}"#, reason: "执行命令")
        try await tasks.requestApproval(runID: runId, approval: approval)
        let decisionTask = Task { await tasks.awaitDecision(runID: runId, toolID: "tc-l3") }

        let canonicalId = DesktopCloudMacBridge.canonicalApprovalId(runID: runId, toolCallId: "tc-l3")
        let report = DesktopMacApprovalReportRequest(
            id: canonicalId,
            kind: "tool_approval",
            conversationId: convId.uuidString.lowercased(),
            workItemId: runId.uuidString.lowercased(),
            toolCallId: "tc-l3",
            toolName: "terminal_exec",
            detail: "ls -la",
            riskLevel: "L3",
            highRisk: true,
            requiresLocalApproval: true
        )
        let expired = DesktopCloudClient.responseError(status: 404, data: Data(#"{"error":"task_not_found"}"#.utf8))
        XCTAssertEqual(expired, .taskNotFound)
        await transport.expireTaskOnce()
        let missed = await bridge.uploadApproval(report)
        XCTAssertFalse(missed)
        XCTAssertTrue(availability.macApprovalsSupported)
        await bridge.uploadApproval(report)
        let reported = await transport.reportedApprovals
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported.first?.id, canonicalId)

        let unrelated = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: "other-approval", status: "approved", toolCallId: "tc-l3")
        )
        XCTAssertFalse(unrelated)

        // 2) D6: Phone approves Mac L3 remotely via cloud SSE `approval.resolved` -> Mac honors approval!
        let applied = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId, status: "approved", actorDeviceId: "ios-1", toolCallId: "tc-l3")
        )
        XCTAssertTrue(applied)
        if applied {
            let allowed = await decisionTask.value
            XCTAssertTrue(allowed, "Per D6 final decision, cloud-verified remote L3 approval must unblock Mac task")
        } else {
            decisionTask.cancel()
        }
        // Duplicate replay produces zero extra executions
        let replayApplied = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId, status: "approved", actorDeviceId: "ios-1", toolCallId: "tc-l3")
        )
        XCTAssertFalse(replayApplied)

        tasks.onUnattendedApproval = { bridge.handleUnattendedApprovalChange(conversationID: $0, approval: $1) }
        tasks.onUnattendedApprovalDecision = { bridge.handleUnattendedApprovalDecision(runID: $0, toolCallId: $1, allow: $2, answer: $3) }
        let localConversation = UUID()
        tasks.unattendedConversations[localConversation] = "核对操作"
        let localRun = try await tasks.begin(conversationID: localConversation, title: "核对操作", cancel: {})
        try await tasks.requestApproval(runID: localRun, approval: approval)
        let denied = await tasks.decide(runID: localRun, allow: false)?.value
        XCTAssertEqual(denied, true)
        let localApprovalId = DesktopCloudMacBridge.canonicalApprovalId(runID: localRun, toolCallId: approval.id)
        try await Task.sleep(for: .milliseconds(100))
        let localResolution = await transport.resolvedApprovals.first
        XCTAssertEqual(localResolution?.id, localApprovalId)
        XCTAssertEqual(localResolution?.request.decision, "deny")
        XCTAssertNil(localResolution?.request.biometricVerified)
        tasks.onUnattendedApproval = nil
        tasks.onUnattendedApprovalDecision = nil

        // 3) `mac_schedule_control` creates & toggles a schedule and pushes tasks snapshot with executionHost = "mac"
        let createOutcome = await bridge.executeScheduleControl(args: [
            "action": .string("create"),
            "draft": .object([
                "name": .string("晨间汇总"),
                "prompt": .string("汇总今日日程"),
                "rule": .string("daily"),
                "hour": .int(9),
                "minute": .int(0),
            ]),
        ])
        XCTAssertTrue(createOutcome.ok)
        let createdId = try XCTUnwrap(createOutcome.result["scheduleId"] as? String)
        let created = try XCTUnwrap(scheduler.tasks.first)
        let layout = try XCTUnwrap(ScheduledCardTemplate.validate(["nodes": .array([
            .object(["id":.string("root"), "type":.string("Text"), "bind":.string("/data/focus")])
        ])]))
        await scheduler.save(task: created, style: .replace(layout), styleOnly: true)
        await scheduler.save(task: created, style: .disabled(true), styleOnly: true)
        let pushed = await bridge.pushTasksSnapshotNow()
        XCTAssertTrue(pushed)
        let lastSnap = await transport.lastTasksSnapshot
        let snap = try XCTUnwrap(lastSnap)
        XCTAssertEqual(snap.schedules.first?.id, createdId)
        XCTAssertEqual(snap.schedules.first?.executionHost, "mac")
        XCTAssertEqual(snap.schedules.first?.hasUiTemplate, true)
        XCTAssertEqual(snap.schedules.first?.uiTemplateRevision, 2)
        XCTAssertEqual(snap.schedules.first?.uiTemplateDisabled, true)
        let wire = String(decoding: try JSONEncoder().encode(snap.schedules), as: UTF8.self)
        XCTAssertFalse(wire.contains("nodes") || wire.contains("汇总今日日程"))

        // 4) Legacy rows still decode, but neither snapshot channel may publish them.
        XCTAssertEqual(snap.runs.map(\.id), [run.id])
        let pushedAgain = await bridge.pushTasksSnapshotNow()
        XCTAssertTrue(pushedAgain)
        let requests = await transport.externalSessionRequests
        XCTAssertEqual(requests.map(\.sessions), [[]], "only clear this device's old external sessions once")

        // 5) 404 silent degradation flips availability flags without throwing
        await transport.setReturn404(true)
        await bridge.uploadApproval(report)
        XCTAssertFalse(availability.macApprovalsSupported)
        let snap404 = await bridge.pushTasksSnapshotNow()
        XCTAssertFalse(snap404)
        XCTAssertFalse(availability.tasksSnapshotSupported)
    }

    // MARK: - 4. §3.3 47823 LAN Data Plane Round-Trip, Security & 1.5s Fallback

    func testLanAccelServerTLSUploadDownloadAuthAndFastTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-lan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int64 = 1_000_000
            func now() -> Int64 { lock.withLock { value } }
            func advance(_ delta: Int64) { lock.withLock { value += delta } }
        }
        let clock = TestClock()
        let ticketStore = DesktopLanTicketStore(nowMs: { clock.now() })
        let server = DesktopLanAccelServer(
            port: 0,
            ticketStore: ticketStore,
            transfersDirectory: dir.appendingPathComponent("transfers", isDirectory: true),
            tlsIdentityURL: dir.appendingPathComponent("lan.p12"),
            bindAddresses: ["127.0.0.1"]
        )
        try server.start()
        defer { server.stop() }

        let port = try XCTUnwrap(server.currentPort)
        let fp = try XCTUnwrap(server.currentFingerprint)
        XCTAssertEqual(server.currentDescriptor()?.addresses, ["127.0.0.1"])
        let secret = "super-random-secret-value-123456"
        let hash = DesktopLanTicketStore.sha256Hex(secret)

        // Register upload ticket
        ticketStore.register(DesktopLanTicketIssuedEvent(
            ticketId: "lan_up_1",
            secretHash: hash,
            requesterDeviceId: "ios-1",
            scope: "file_upload",
            expiresAtMs: clock.now() + 60_000,
            filename: "sample.bin",
            mimeType: "application/octet-stream",
            sizeBytes: 4096
        ))

        let srcFile = dir.appendingPathComponent("source.bin")
        let payloadBytes = Data((0..<4096).map { UInt8($0 & 0xFF) })
        try payloadBytes.write(to: srcFile)

        let uploadTicket = DesktopLanTicketResponse(
            ticketId: "lan_up_1",
            secret: secret,
            expiresAtMs: clock.now() + 60_000,
            lanAccel: DesktopLanAccelDescriptor(enabled: true, addresses: ["127.0.0.1"], port: Int(port), spkiFingerprint: fp)
        )
        let uploaded = await DesktopLanAccelClient.uploadFile(fileURL: srcFile, ticket: uploadTicket, mimeType: "application/octet-stream")
        XCTAssertTrue(uploaded)

        // Verify ticket validation edge cases: bad secret -> 401, wrong scope -> 403, expired -> 410
        XCTAssertEqual(
            ticketStore.validate(headerValue: "lan_up_1.wrong-secret", expectedTicketId: "lan_up_1", requiredScope: "file_upload"),
            .unauthorized
        )
        XCTAssertEqual(
            ticketStore.validate(headerValue: "lan_up_1.\(secret)", expectedTicketId: "lan_up_1", requiredScope: "screen_peek"),
            .forbiddenScope
        )
        clock.advance(60_000)
        XCTAssertEqual(
            ticketStore.validate(headerValue: "lan_up_1.\(secret)", expectedTicketId: "lan_up_1", requiredScope: "file_upload"),
            .expired
        )

        // Register download ticket pointing to saved file and download back
        let savedPath = dir.appendingPathComponent("transfers/lan_up_1/sample.bin").path
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: savedPath)), payloadBytes)
        ticketStore.register(DesktopLanTicketIssuedEvent(
            ticketId: "lan_dl_1",
            secretHash: hash,
            requesterDeviceId: "ios-1",
            scope: "file_download",
            expiresAtMs: clock.now() + 60_000,
            filename: "sample.bin",
            mimeType: "application/octet-stream",
            sizeBytes: Int64(payloadBytes.count)
        ), storedFilePath: savedPath)

        let dlDest = dir.appendingPathComponent("downloaded.bin")
        let dlTicket = DesktopLanTicketResponse(
            ticketId: "lan_dl_1",
            secret: secret,
            expiresAtMs: clock.now() + 60_000,
            lanAccel: DesktopLanAccelDescriptor(enabled: true, addresses: ["127.0.0.1"], port: Int(port), spkiFingerprint: fp)
        )
        let downloaded = await DesktopLanAccelClient.downloadFile(ticket: dlTicket, destinationURL: dlDest)
        XCTAssertTrue(downloaded)
        XCTAssertEqual(try Data(contentsOf: dlDest), payloadBytes)

        // Unreachable LAN address fails fast within <= 1.5s budget
        let unreachableTicket = DesktopLanTicketResponse(
            ticketId: "lan_dead",
            secret: secret,
            expiresAtMs: clock.now() + 60_000,
            lanAccel: DesktopLanAccelDescriptor(enabled: true, addresses: ["127.0.0.1"], port: 1, spkiFingerprint: fp)
        )
        let t0 = Date()
        let frame = await DesktopLanAccelClient.fetchScreenFrame(ticket: unreachableTicket, timeoutSeconds: 1.5)
        XCTAssertNil(frame)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 2.5)
    }

    func testRemoteBlockCancellationProgressAndDeduplication() async throws {
        let suite = "block.cancel.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.macRunTask = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        executor.runBlock = { _, _, _ in throw CancellationError() }
        let loop = DesktopCloudDeviceToolLoop(executor: executor)
        let mailbox = MockDeviceToolLoopTransport()
        let reports = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(transportProvider: { reports }, deviceIdProvider: { "mac" })
        loop.reportingBridge = bridge
        loop.attach(transport: mailbox)
        loop.setSSEConnected(true)
        defer { loop.detach() }
        let call = DesktopDeviceCallItem(callId: "block-test", tool: "block_run",
            args: ["name": .string("recipe__check"), "inputs": .object([:])],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1000) + 30_000, requesterDeviceId: "phone")
        loop.enqueueFromSSE(call)
        loop.enqueueFromSSE(call)
        try await Task.sleep(for: .milliseconds(150))
        let snapshots = await reports.snapshots
        XCTAssertEqual(snapshots.map(\.1.phase), ["running", "cancelled"])
        XCTAssertEqual(snapshots.last?.0, .call(call.callId))
        XCTAssertNotNil(snapshots.last?.1.finishedAtMs)
        let ids = await mailbox.submittedCallIds
        XCTAssertEqual(ids, [call.callId])
    }

    func testSSEVideoCancellationFreesSlotWithoutPostingReceipt() async throws {
        let suite = "amber.xdev2.cancel-video.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: MemoryCloudTokens())
        let loop = try XCTUnwrap(store.deviceToolLoop)
        let transport = MockDeviceToolLoopTransport()
        store.deviceToolConsent.macRunTask = true
        loop.attach(transport: transport)
        loop.setSSEConnected(true)
        defer { loop.detach() }
        func queued(_ id: String) -> DesktopCloudSSEFrame {
            .init(event: "device_call.queued", data: #"{"payload":{"callId":"\#(id)","tool":"video.watch","args":{"url":"https://youtu.be/example","prefetched_subtitles":"ready"}}}"#)
        }
        let cancel = DesktopCloudSSEFrame(event: "message", data: #"{"type":"device_call.cancelled","payload":{"callId":"old"}}"#)
        // Consecutive frames can arrive before the executor gets its first turn.
        await store.handleSSEFrame(queued("old"))
        await store.handleSSEFrame(cancel)
        await store.handleSSEFrame(queued("next"))
        await store.handleSSEFrame(cancel)
        await store.handleSSEFrame(queued("old"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await transport.submissions.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let submissions = await transport.submissions
        XCTAssertEqual(submissions.map(\.callId), ["next"])
        XCTAssertEqual(submissions.first?.payload.status, "ok")
        XCTAssertEqual(loop.handledCallsCount, 1)
        XCTAssertTrue(store.recentCallReceipts.isEmpty)
        XCTAssertTrue(store.activeOrchestrationsByConversation.isEmpty)
    }

    func testSSEConnectedPausesLongPollAndDispatchesQueuedDeviceCall() async throws {
        let suite = "amber.xdev2.loop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.deviceStatus = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let loop = DesktopCloudDeviceToolLoop(executor: executor, pollWaitSeconds: 1, backoffSeconds: 0.05)
        let transport = MockDeviceToolLoopTransport()

        loop.attach(transport: transport)
        loop.setSSEConnected(true)
        XCTAssertTrue(loop.sseConnected)
        XCTAssertEqual(loop.state, .live)

        let call = DesktopDeviceCallItem(
            callId: "sse-call-1",
            tool: "device_status",
            args: [:],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1_000) + 30_000
        )
        loop.enqueueFromSSE(call)
        // Duplicate callId must be ignored
        loop.enqueueFromSSE(call)

        try? await Task.sleep(for: .milliseconds(150))
        let submitted = await transport.submittedCallIds
        XCTAssertEqual(submitted, ["sse-call-1"])
        loop.detach()
    }

    // MARK: - 8. `mac_run_task` Two-Phase Result Callback (Accepted -> OK/Error + Inline/Relay Artifacts)

    func testMacRunTaskSubmitsAcceptanceThenFinalResultWithInlineAndRelayArtifacts() async throws {
        let suite = "amber.xdev2.macruntask.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.macRunTask = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        var receivedInputRelayIds: [[String]] = []
        executor.runMacTask = { callId, _, inputRelayIds in
            receivedInputRelayIds.append(inputRelayIds)
            return "wk-\(callId)"
        }

        var uploadedRelayCalls: [(targetDeviceId: String?, kind: String, mimeType: String, filename: String, size: Int)] = []
        executor.uploadRelayMedia = { targetDeviceId, kind, mimeType, filename, data, taskId in
            XCTAssertEqual(taskId, "call-mac-42")
            uploadedRelayCalls.append((targetDeviceId, kind, mimeType, filename, data.count))
            return "rly_big_artifact_1"
        }

        let loop = DesktopCloudDeviceToolLoop(executor: executor, pollWaitSeconds: 1, backoffSeconds: 0.05)
        let transport = MockDeviceToolLoopTransport()
        loop.attach(transport: transport)
        loop.setSSEConnected(true)

        // 1) Enqueue `mac_run_task` -> Stage 1 acceptance receipt is posted immediately
        let call = DesktopDeviceCallItem(
            callId: "call-mac-42",
            tool: "mac_run_task",
            args: [
                "task": .string("整理合同并生成 PDF 摘要"),
                "targetDeviceId": .string("ios-1"),
                "inputRelayIds": .array([.string("rly_input_pdf")]),
            ],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1_000) + 60_000
        )
        loop.enqueueFromSSE(call)
        try? await Task.sleep(for: .milliseconds(150))

        let afterAccept = await transport.submissions
        XCTAssertEqual(afterAccept.count, 1)
        XCTAssertEqual(afterAccept[0].callId, "call-mac-42")
        XCTAssertEqual(afterAccept[0].payload.status, "accepted")
        XCTAssertEqual(afterAccept[0].payload.result.objectValue?["accepted"]?.boolValue, true)
        XCTAssertEqual(afterAccept[0].payload.result.objectValue?["workItemId"]?.stringValue, "wk-call-mac-42")
        XCTAssertEqual(receivedInputRelayIds, [["rly_input_pdf"]])

        // 2) Settle task with one small artifact (<= 64 KiB -> inline) and one large artifact (> 64 KiB -> uploaded to /v2/relay/items)
        let smallBytes = Data("合同要点：1. 付款周期 30 天\n2. 违约金上限 10%".utf8)
        let largeBytes = Data(repeating: 0x25, count: 80 * 1024)
        let posted = await loop.completeMacRunTask(
            workItemId: "wk-call-mac-42",
            succeeded: true,
            summary: "已整理完 2 条核心合同条款并输出报告。",
            detailText: "已整理完 2 条核心合同条款并输出报告，附件含摘要文本和完整 PDF。",
            artifacts: [
                DesktopMacTaskOutputArtifact(name: "summary.txt", mimeType: "text/plain", data: smallBytes),
                DesktopMacTaskOutputArtifact(name: "full-report.pdf", mimeType: "application/pdf", data: largeBytes),
            ]
        )
        XCTAssertTrue(posted)

        let allSubmissions = await transport.submissions
        XCTAssertEqual(allSubmissions.count, 2)
        let finalSubmission = allSubmissions[1]
        XCTAssertEqual(finalSubmission.callId, "call-mac-42")
        XCTAssertEqual(finalSubmission.payload.status, "ok")
        let encodedBytes = try finalSubmission.payload.encodeJSONData().count
        XCTAssertLessThanOrEqual(encodedBytes, DesktopDeviceToolExecutor.maxPayloadBytes)

        let resultObj = try XCTUnwrap(finalSubmission.payload.result.objectValue)
        XCTAssertEqual(resultObj["summary"]?.stringValue, "已整理完 2 条核心合同条款并输出报告。")
        XCTAssertEqual(resultObj["relayId"]?.stringValue, "rly_big_artifact_1")

        // Verify relay upload happened ONLY for the > 64 KiB artifact
        XCTAssertEqual(uploadedRelayCalls.count, 1)
        XCTAssertEqual(uploadedRelayCalls[0].targetDeviceId, "ios-1")
        XCTAssertEqual(uploadedRelayCalls[0].filename, "full-report.pdf")
        XCTAssertEqual(uploadedRelayCalls[0].mimeType, "application/pdf")
        XCTAssertEqual(uploadedRelayCalls[0].size, 80 * 1024)

        guard case .array(let attachments) = resultObj["attachments"] else {
            return XCTFail("Expected attachments array in final result")
        }
        XCTAssertEqual(attachments.count, 2)

        // Small artifact is inlined with dataBase64
        let firstAtt = try XCTUnwrap(attachments[0].objectValue)
        XCTAssertEqual(firstAtt["name"]?.stringValue, "summary.txt")
        XCTAssertEqual(firstAtt["mimeType"]?.stringValue, "text/plain")
        XCTAssertEqual(firstAtt["sizeBytes"]?.intValue, smallBytes.count)
        let decodedInline = try XCTUnwrap(firstAtt["dataBase64"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertEqual(decodedInline, smallBytes)
        XCTAssertNil(firstAtt["relayId"])

        // Large artifact references relayId (no inline dataBase64)
        let secondAtt = try XCTUnwrap(attachments[1].objectValue)
        XCTAssertEqual(secondAtt["name"]?.stringValue, "full-report.pdf")
        XCTAssertEqual(secondAtt["mimeType"]?.stringValue, "application/pdf")
        XCTAssertEqual(secondAtt["relayId"]?.stringValue, "rly_big_artifact_1")
        XCTAssertEqual(secondAtt["sizeBytes"]?.intValue, largeBytes.count)
        XCTAssertNil(secondAtt["dataBase64"])

        // 3) Failure carries only the summary and work item ID, without uploading partial artifacts.
        let failCall = DesktopDeviceCallItem(
            callId: "call-mac-fail",
            tool: "mac_run_task",
            args: ["task": .string("编译工程")],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1_000) + 60_000
        )
        loop.enqueueFromSSE(failCall)
        try? await Task.sleep(for: .milliseconds(150))
        let postedFail = await loop.completeMacRunTask(
            workItemId: "wk-call-mac-fail",
            succeeded: false,
            summary: "编译失败：缺少依赖",
            detailText: "不应随失败回执发送的内部详情",
            artifacts: [DesktopMacTaskOutputArtifact(name: "partial.pdf", mimeType: "application/pdf", data: largeBytes)]
        )
        XCTAssertTrue(postedFail)
        let afterFail = await transport.submissions
        XCTAssertEqual(afterFail.last?.callId, "call-mac-fail")
        XCTAssertEqual(afterFail.count, 4)
        XCTAssertEqual(afterFail.last?.payload.status, "error")
        XCTAssertEqual(afterFail.last?.payload.result.objectValue, [
            "summary": .string("编译失败：缺少依赖"), "workItemId": .string("wk-call-mac-fail"),
        ])
        XCTAssertEqual(uploadedRelayCalls.count, 1)

        loop.detach()
    }

    // MARK: - 5. §4 Orchestration Card Persistence & In-Place Multi-Step Updates

    func testOrchestrationCardPersistsAndUpdatesInPlaceAcrossSequentialDeviceCalls() async throws {
        let suite = "amber.xdev2.orch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let conv = DesktopConversation(title: "编排测试", messages: [DesktopMessage(role: .user, text: "先拍照再让 Mac 整理")])
        let storage = DesktopMemoryConversationStorage([conv])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: NoopProvider(), initialConversations: [conv])
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        store.activeOrchestrationCardInserter = { [weak workspace] card, convHex in
            await workspace?.persistOrchestrationCard(card, conversationIdHex: convHex) ?? false
        }

        let convHex = conv.id.uuidString.lowercased()
        // Step 1
        let h1 = await store.beginLocalOrchestrationStep(
            conversationId: convHex,
            orchestrationId: "orch_demo",
            orchestrationTitle: "拍合同并整理要点",
            stepTitle: "手机拍照",
            targetDeviceId: "ios-1",
            targetDeviceName: "iPhone",
            tool: "device_media_latest"
        )
        await store.finishLocalOrchestrationStep(
            handle: h1,
            response: CrossDeviceCallResponse(callId: "c1", status: "completed", result: .object(["summary": .string("已获取合同照"), "relayId": .string("rly_1")])),
            errorMessage: nil
        )
        // Step 2 -> updates SAME card in-place!
        let h2 = await store.beginLocalOrchestrationStep(
            conversationId: convHex,
            orchestrationId: "orch_demo",
            orchestrationTitle: "拍合同并整理要点",
            stepTitle: "Mac 整理重点清单",
            targetDeviceId: "mac-1",
            targetDeviceName: "MacBook Pro",
            tool: "mac_run_task"
        )
        await store.finishLocalOrchestrationStep(
            handle: h2,
            response: CrossDeviceCallResponse(callId: "c2", status: "pending"),
            errorMessage: nil
        )
        XCTAssertEqual(store.activeOrchestrationsByConversation[convHex]?.payload.steps.last?.status, .running)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        _ = await store.insertDeviceCallReceipt(
            .init(callId: "c2", result: .object(["summary": .string("已输出 5 条重点")])),
            owner: .init(conversationId: convHex, deviceId: "mac-1", deviceName: "MacBook Pro", tool: "mac_run_task"),
            now: nowMs
        )

        let updatedConv = try XCTUnwrap(workspace.conversations.first(where: { $0.id == conv.id }))
        let orchMessages = updatedConv.messages.filter(\.isOrchestrationCard)
        XCTAssertEqual(orchMessages.count, 1, "Sequential device_call steps must update a single orchestration card in-place")
        let card = try XCTUnwrap(orchMessages.first?.orchestrationCard)
        XCTAssertEqual(card.kind, "orchestration")
        XCTAssertEqual(card.status, .done)
        XCTAssertEqual(card.payload.steps.count, 2)
        XCTAssertEqual(card.payload.steps[0].status, .done)
        XCTAssertEqual(card.payload.steps[0].relayId, "rly_1")
        XCTAssertEqual(card.payload.steps[1].status, .done)
        XCTAssertEqual(card.payload.finalResult?.summary, "已输出 5 条重点")

        // Survives JSON round-trip
        let roundTrip = try DesktopJSON.decode(DesktopConversation.self, from: DesktopJSON.encode(updatedConv))
        XCTAssertEqual(roundTrip.messages.compactMap(\.orchestrationCard).first, card)
    }

    // MARK: - 6. D-lite ToolSpecs Announcement & `device_call` Dynamic Description

    func testDLiteToolSpecsAdvertisedAndInjectedIntoDeviceCallDescription() throws {
        let suite = "amber.xdev2.dlite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.screenSnapshot = true
        consent.screenRecord = true
        consent.macRunTask = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let payload = executor.buildCapabilitiesPayload(appVersion: "2.9.0")

        let specs = try XCTUnwrap(payload.toolSpecs)
        XCTAssertTrue(specs.contains(where: { $0.name == "screen.record" }))
        XCTAssertTrue(specs.contains(where: { $0.name == "mac_schedule_control" }))
        let specsBytes = try JSONEncoder().encode(specs).count
        XCTAssertLessThanOrEqual(specsBytes, DesktopDeviceToolExecutor.maxToolSpecsBytes)

        let onlineAndroid = DesktopCloudClient.PairedDeviceCapabilitiesSnapshot(
            deviceId: "and-1",
            deviceName: "Xiaomi 15",
            platform: "android",
            protocol: "device-tool/1",
            appVersion: "2.9.0",
            tools: ["screen.record"],
            consent: ["screen.record": true],
            live: true,
            updatedAtMs: 1000,
            toolSpecs: [
                DesktopDeviceToolSpec(
                    name: "screen.record",
                    description: "录制 Android 虚拟屏短视频",
                    parameters: .object(["type": .string("object"), "properties": .object(["seconds": .object(["type": .string("integer")])])])
                )
            ]
        )
        let offlineIOS = DesktopCloudClient.PairedDeviceCapabilitiesSnapshot(
            deviceId: "ios-off",
            deviceName: "Offline iPhone",
            platform: "ios",
            protocol: "device-tool/1",
            appVersion: "2.9.0",
            tools: ["device_status"],
            consent: ["deviceStatus": true],
            live: false,
            updatedAtMs: 1000,
            toolSpecs: [DesktopDeviceToolSpec(name: "device_status", description: "不应出现在离线列表", parameters: .object([:]))]
        )

        let decl = DesktopToolRegistry.deviceCallDeclaration(onlineDevices: [onlineAndroid, offlineIOS])
        XCTAssertTrue(decl.description.contains("Xiaomi 15"))
        XCTAssertTrue(decl.description.contains("screen.record"))
        XCTAssertTrue(decl.description.contains("录制 Android 虚拟屏短视频"))
        XCTAssertFalse(decl.description.contains("Offline iPhone"))
    }

    // MARK: - 7. F-lite Screen Record Consent, Clamping, <= 8 MiB Gate & Video Card Persistence

    func testFLiteScreenRecordConsentToolApprovalAndVideoCardPersistence() async throws {
        let suite = "amber.xdev2.flite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1) Consent default OFF, toggles screen.record
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        XCTAssertEqual(executor.buildCapabilitiesPayload(appVersion: "2.9.0").consent["screen.record"], false)
        XCTAssertFalse(executor.announcedTools().contains("screen.record"))
        consent.screenRecord = true
        XCTAssertEqual(executor.buildCapabilitiesPayload(appVersion: "2.9.0").consent["screen.record"], true)
        XCTAssertTrue(executor.announcedTools().contains("screen.record"))

        // 2) Single-use approval gate on device_screen_record & device_call(screen.record)
        XCTAssertTrue(DesktopCrossDevicePhase2ToolNames.requiresSingleApproval("device_screen_record", arguments: "{}"))
        XCTAssertTrue(DesktopCrossDevicePhase2ToolNames.requiresSingleApproval("device_call", arguments: #"{"tool":"screen.record"}"#))
        let decl = try XCTUnwrap(DesktopToolRegistry.declarations.first(where: { $0.name == "device_screen_record" }))
        XCTAssertTrue(decl.needsApproval)

        // 3) Clamping & <= 8 MiB & permission gating via mock backend
        XCTAssertEqual(DesktopScreenRecorder.clampedSeconds(nil), 10)
        XCTAssertEqual(DesktopScreenRecorder.clampedSeconds(0), 1)
        XCTAssertEqual(DesktopScreenRecorder.clampedSeconds(99), 30)

        let deniedRecorder = DesktopScreenRecorder(backend: FakeScreenRecordingBackend(granted: false, requestResult: false, sizeBytes: 1024))
        do {
            _ = try await deniedRecorder.record(seconds: 5, promptPermissionOnSpot: true)
            XCTFail("Expected permissionDenied")
        } catch let err as DesktopScreenRecordError {
            XCTAssertEqual(err, .permissionDenied)
        }

        let oversizedRecorder = DesktopScreenRecorder(backend: FakeScreenRecordingBackend(granted: true, requestResult: true, sizeBytes: DesktopScreenRecorder.maxBytes + 1))
        do {
            _ = try await oversizedRecorder.record(seconds: 10, promptPermissionOnSpot: true)
            XCTFail("Expected exceedsSizeLimit")
        } catch let err as DesktopScreenRecordError {
            XCTAssertEqual(err, .exceedsSizeLimit)
        }

        // 4) Video card JSON matches frozen F-lite addendum schema and round-trips through DesktopMessage
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        store.localScreenRecorder = DesktopScreenRecorder(backend: FakeScreenRecordingBackend(granted: true, requestResult: true, sizeBytes: 1_234_567))

        var capturedCard: CrossDeviceCard?
        var capturedVideo: DesktopScreenCardVideoPayload?
        store.activeScreenVideoCardInserter = { card, video, _ in
            capturedCard = card
            capturedVideo = video
            return true
        }
        let toolOut = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.deviceScreenRecord,
            argumentsJSON: #"{"seconds":6}"#,
            conversationId: UUID().uuidString.lowercased()
        )
        let outObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(toolOut.utf8)) as? [String: Any])
        XCTAssertEqual(outObj["ok"] as? Bool, true)
        XCTAssertEqual(outObj["localPath"] as? String, "/tmp/fake-screen.mp4")
        XCTAssertEqual(outObj["sizeBytes"] as? Int, 1_234_567)

        let card = try XCTUnwrap(capturedCard)
        let video = try XCTUnwrap(capturedVideo)
        let msg = DesktopMessage.crossDeviceScreenVideoMessage(card: card, video: video)
        XCTAssertEqual(msg.crossDeviceCard?.kind, .screen)
        XCTAssertEqual(msg.crossDeviceScreenVideoPayload?.videoRef, "/tmp/fake-screen.mp4")
        XCTAssertEqual(msg.crossDeviceScreenVideoPayload?.posterRef, "/tmp/fake-poster.jpg")
        XCTAssertEqual(msg.crossDeviceScreenVideoPayload?.durationMs, 6_000)

        // Remote results are requester-scoped video relays and never contain a Mac-local path.
        let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        let videoBytes = Data(repeating: 0x17, count: 512)
        try videoBytes.write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }
        executor.screenRecorder = DesktopScreenRecorder(backend: FakeScreenRecordingBackend(
            granted: true, requestResult: false, sizeBytes: Int64(videoBytes.count), videoPath: videoURL.path, posterPath: nil
        ))
        var uploadKind: String?
        executor.uploadRelayMedia = { targetDeviceId, kind, mimeType, _, data, taskId in
            XCTAssertNil(taskId)
            XCTAssertEqual(targetDeviceId, "ios-requester")
            XCTAssertEqual(mimeType, "video/mp4")
            XCTAssertEqual(data, videoBytes)
            uploadKind = kind
            return "rly_screen_video"
        }
        let result = await executor.execute(DesktopDeviceCallItem(
            callId: "screen-record-30", tool: "screen.record",
            args: ["seconds": .int(30), "targetDeviceId": .string("ios-requester")],
            deadlineAt: Int64(Date().timeIntervalSince1970 * 1_000) + 60_000
        ))
        XCTAssertEqual(result.status, "ok")
        XCTAssertEqual(uploadKind, "video")
        XCTAssertEqual(result.result.objectValue?["relayId"]?.stringValue, "rly_screen_video")
        XCTAssertEqual(result.result.objectValue?["durationMs"]?.intValue, 30_000)
        XCTAssertNil(result.result.objectValue?["localPath"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: videoURL.path))

        let owner = CrossDevicePendingCall(conversationId: "conv-mac-origin", deviceId: "mac-target", deviceName: "另一台 Mac", tool: "screen.record")
        let inserted = await store.insertDeviceCallReceipt(.init(callId: "late-video", result: .object([
            "relayId": .string("rly_remote_video"), "posterRef": .string("rly_remote_poster"), "durationMs": .int(30_000),
        ])), owner: owner, now: 1_000)
        XCTAssertTrue(inserted)
        XCTAssertEqual(capturedCard?.cardId, "screen:record:late-video")
        XCTAssertEqual(capturedVideo?.videoRef, "rly_remote_video")
    }

    func testCallResponseDecodesSharedSnapshotAndLegacyResponse() throws {
        let wire = """
        {"callId":"c1","status":"pending","phase":"waiting_approval","revision":7,"approvalId":"a1",
         "statusLine":"正在等你确认","serverTimeMs":1000,"conversationId":"home",
         "steps":[{"stepId":"s1","title":"检查文件","status":"waiting_approval"}]}
        """
        let response = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: Data(wire.utf8))
        let snapshot = try XCTUnwrap(response.progress)
        XCTAssertEqual(snapshot.taskId, "c1")
        XCTAssertEqual(snapshot.conversationId, "home")
        XCTAssertEqual(snapshot.phase, .waitingApproval)
        XCTAssertEqual(snapshot.statusLine, "正在等你确认")
        XCTAssertEqual(snapshot.serverTimeMs, 1000)
        XCTAssertEqual(snapshot.steps?.first?.status, "waiting_approval")
        let legacy = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: Data(#"{"callId":"old","status":"pending"}"#.utf8))
        XCTAssertNil(legacy.progress)
    }

    func testCompletedTaskFinishesRunningStepOnly() async throws {
        let transport = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(transportProvider: { transport }, deviceIdProvider: { "mac" })
        let route = DesktopTaskRoute.call("steps")
        bridge.start(route, origin: "home")
        let run = DesktopAgentTask(id: UUID(), conversationID: UUID(), title: "整理", status: .running,
            createdAt: Date(), updatedAt: Date(), route: route, recipeSteps: [
                .init(stepId: "1", title: "检查", status: "failed"),
                .init(stepId: "2", title: "整理", status: "running"),
                .init(stepId: "3", title: "归档", status: "pending")
            ])
        bridge.reportExecution(run)
        bridge.finish(route, phase: "completed")
        for _ in 0..<100 {
            if await transport.snapshots.last?.1.phase == "completed" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let final = await transport.snapshots.last?.1
        XCTAssertEqual(final?.phase, "completed")
        XCTAssertEqual(final?.steps.map(\.status), ["failed", "done", "skipped"])
    }

    func testPolledCloudClosureDeniesAndStopsPollingWithoutAcceptingStatusEcho() async throws {
        let suite = "approval.closed.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tasks = DesktopAgentTasks(defaults: defaults)
        let transport = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(tasks: tasks, transportProvider: { transport }, deviceIdProvider: { "mac" })
        tasks.reportingBridge = bridge
        for status in ["expired", "cancelled"] {
            let route = DesktopTaskRoute.call(status)
            bridge.start(route, origin: "home")
            let run = try await tasks.begin(conversationID: UUID(), title: "检查", route: route, cancel: {})
            let id = DesktopCloudMacBridge.canonicalApprovalId(runID: run, toolCallId: "tc")
            try await tasks.requestApproval(runID: run, approval: .init(id: "tc", name: "terminal_exec", arguments: "{}", reason: "确认"))
            var decision = DesktopSSEApprovalResolvedPayload(runId: run.uuidString, ownerDeviceId: "mac",
                id: id, status: "approved", toolCallId: "tc", statusOnly: true, origin: "status_only")
            await transport.setDecision(decision)
            await bridge.reconcile()
            XCTAssertNil(tasks.decision(runID: run, toolID: "tc"))
            decision.status = status
            let appliedBySSE = await bridge.applyCloudApprovalResolution(decision)
            XCTAssertFalse(appliedBySSE)
            await transport.setDecision(decision)
            await bridge.reconcile()
            let saved = try await tasks.journal.value(run)
            XCTAssertNil(saved.approval)
            XCTAssertEqual(tasks.decision(runID: run, toolID: "tc"), false)
            let count = await transport.fetchCount
            await bridge.reconcile()
            let after = await transport.fetchCount
            XCTAssertEqual(after, count)
            await tasks.finish(run, status: .cancelled)
        }
    }

    // MARK: - H-03 Mac Self-Echo & Legacy Missing-Source L3 Guard

    func testMacApprovalRetryPollingAndLocalEchoAreBoundToExactRun() async throws {
        let suite = "approval.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let tasks = DesktopAgentTasks(directory: root, defaults: defaults)
        let transport = MockMacReportingTransport()
        let bridge = DesktopCloudMacBridge(tasks: tasks, transportProvider: { transport }, deviceIdProvider: { "mac-self" })
        tasks.reportingBridge = bridge
        let store = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: MemoryCloudTokens())
        store.macCloudBridge = bridge
        let owner = UUID()
        let first = DesktopTaskRoute.call("call-test")
        let second = DesktopTaskRoute.roundtrip("rt-test")
        bridge.start(first, origin: "source-1", workItemId: "work:mac-x")
        bridge.start(second, origin: "source-2")
        let a = try await tasks.begin(conversationID: owner, title: "检查目录", route: first, cancel: {})
        let b = try await tasks.begin(conversationID: owner, title: "回复 iPhone", route: second, cancel: {})
        let approval = DesktopToolApproval(id: "same", name: "terminal_exec", arguments: "{}", reason: "核对")
        let id = DesktopCloudMacBridge.canonicalApprovalId(runID: a, toolCallId: approval.id)
        let other = DesktopCloudMacBridge.canonicalApprovalId(runID: b, toolCallId: approval.id)
        await transport.failOnce()
        try await tasks.requestApproval(runID: a, approval: approval)
        try await tasks.requestApproval(runID: b, approval: approval)
        try await Task.sleep(for: .milliseconds(50))
        let item = DesktopPendingApprovalItem(id: other, kind: "tool_approval", toolCallId: approval.id,
            toolName: approval.name, detail: "核对", highRisk: true, riskLevel: "L3", requiresLocalApproval: true,
            sourceDeviceId: "mac-self", createdAtMs: 123)
        let frame = DesktopCloudSSEFrame(id: "1", event: "approval.created",
            data: String(decoding: try JSONEncoder().encode(item), as: UTF8.self))
        await store.handleSSEFrame(frame)
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        let waiter = Task { await tasks.awaitDecision(runID: b, toolID: approval.id) }
        defer { waiter.cancel() }
        let applied = await store.resolveCrossDeviceApproval(item: item, decision: "approve")
        XCTAssertTrue(applied)
        let saved = try await tasks.journal.value(b)
        XCTAssertEqual(saved.status, .running)
        let awakened = await waiter.value
        XCTAssertTrue(awakened)
        XCTAssertNil(tasks.decision(runID: a, toolID: approval.id))
        let resolved = DesktopSSEApprovalResolvedPayload(id: id, status: "approved", actorDeviceId: "phone", toolCallId: approval.id)
        await transport.setDecision(resolved)
        await bridge.reconcile()
        await bridge.reconcile()
        XCTAssertEqual(tasks.decision(runID: a, toolID: approval.id), true)
        let duplicate = await bridge.applyCloudApprovalResolution(resolved)
        XCTAssertFalse(duplicate)
        bridge.finish(first, phase: "completed")
        bridge.finish(second, phase: "cancelled")
        try await Task.sleep(for: .milliseconds(60))
        let reports = await transport.reportedApprovals
        let request = try XCTUnwrap(reports.first { $0.id == id })
        XCTAssertEqual(request.workItemId, "work:mac-x")
        XCTAssertEqual(request.runId, a.uuidString.lowercased())
        XCTAssertEqual(request.callId, "call-test")
        XCTAssertEqual(request.originConversationId, "source-1")
        XCTAssertEqual(reports.first { $0.id == other }?.roundtripId, "rt-test")
        let synced = await transport.resolvedApprovals
        XCTAssertEqual(synced.map(\.id), [other])
        let frames = await transport.snapshots.filter { $0.0 == first }.map(\.1)
        XCTAssertEqual(frames.map(\.phase), ["running", "waiting_approval", "running", "completed"])
        XCTAssertEqual(frames.map(\.revision), [1, 2, 3, 4])
        XCTAssertNotNil(frames.last?.finishedAtMs)
        let resumed = try XCTUnwrap(frames.first { $0.revision == 3 })
        let raw = try JSONEncoder().encode(resumed)
        XCTAssertTrue(String(decoding: raw, as: UTF8.self).contains(#""approvalId":null"#))
        XCTAssertEqual(first.path, "/v2/devices/calls/call%2Dtest/progress")
        XCTAssertEqual(second.path, "/v2/handoffs/rt%2Dtest/progress")
    }

    func testFailedApprovalWriteKeepsCursorAndLocalPrompt() async throws {
        let suite = "approval-write.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("journal")
        let tasks = DesktopAgentTasks(directory: directory, defaults: defaults)
        let store = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: MemoryCloudTokens())
        store.macCloudBridge = DesktopCloudMacBridge(tasks: tasks, deviceIdProvider: { "mac" })
        let run = try await tasks.begin(conversationID: UUID(), title: "处理文件", cancel: {})
        try await tasks.requestApproval(runID: run, approval: .init(id: "t", name: "terminal_exec", arguments: "{}", reason: ""))
        let id = DesktopCloudMacBridge.canonicalApprovalId(runID: run, toolCallId: "t")
        let frame = DesktopCloudSSEFrame(id: "8", event: "approval.resolved",
            data: #"{"id":"\#(id)","status":"approved","actorDeviceId":"phone","toolCallId":"t"}"#)
        let held = root.appendingPathComponent("held")
        try FileManager.default.moveItem(at: directory, to: held)
        try Data().write(to: directory)
        let consumed = await store.handleSSEFrame(frame)
        XCTAssertFalse(consumed)
        XCTAssertEqual(tasks.records.first?.approval?.id, "t")
        XCTAssertNotNil(tasks.errorMessage)
        XCTAssertNil(tasks.decision(runID: run, toolID: "t"))
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: held, to: directory)
        let retry = await store.handleSSEFrame(frame)
        XCTAssertTrue(retry)
        XCTAssertEqual(tasks.decision(runID: run, toolID: "t"), true)
    }

    func testH03MacSelfEchoStatusOnlyAndLegacyL3EventsNeverResumeWaitingL3() async throws {
        let suite = "test.h03.mac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("h03-tasks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tasks = DesktopAgentTasks(directory: tempDir)
        await tasks.waitUntilLoaded()
        let scheduler = DesktopScheduler(
            store: DesktopScheduleStore(directory: nil),
            defaults: defaults,
            runner: { _, slot in DesktopScheduleRunRecord(scheduledFor: slot, startedAt: Date(), finishedAt: Date(), status: .completed) },
            activity: NoopScheduleActivity(),
            timerEnabled: false
        )
        let transport = MockMacReportingTransport()
        var availability = DesktopCloudPhase2FeatureAvailability()
        let bridge = DesktopCloudMacBridge(
            tasks: tasks,
            scheduler: scheduler,
            boardProvider: { [] },
            transportProvider: { transport },
            availabilityProvider: { availability },
            availabilityUpdater: { mutate in mutate(&availability) },
            deviceIdProvider: { "mac-self" }
        )
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        store.macCloudBridge = bridge
        var updatedCards: [(String, CrossDeviceCard.Status)] = []
        store.activeCrossDeviceCardStatusUpdater = { cardId, status in
            updatedCards.append((cardId, status))
        }

        // Start a waiting L3 terminal_exec approval
        let convId = UUID()
        let runId = try await tasks.begin(conversationID: convId, title: "高危命令", cancel: {})
        let approval = DesktopToolApproval(id: "tc-h03", name: "terminal_exec", arguments: #"{"command":"rm -rf /tmp/x"}"#, reason: "删除目录")
        try await tasks.requestApproval(runID: runId, approval: approval)
        let canonicalId = DesktopCloudMacBridge.canonicalApprovalId(runID: runId, toolCallId: "tc-h03")

        // Seed pending inbox approval so we verify card collapse & status refresh still happen
        store.pendingCrossDeviceApprovals = [
            DesktopPendingApprovalItem(
                id: canonicalId,
                kind: "tool_approval",
                toolCallId: "tc-h03",
                toolName: "terminal_exec",
                detail: "rm -rf /tmp/x",
                highRisk: true,
                riskLevel: "L3",
                requiresLocalApproval: true,
                createdAtMs: 1_000
            )
        ]

        // 1) Self-echo (actorDeviceId == mac-self) collapses inbox card but NEVER resumes waiting L3
        let selfEchoJSON = """
        {"eventSeq":10,"type":"approval.resolved","payload":{"id":"\(canonicalId)","status":"approved","actorDeviceId":"mac-self","toolCallId":"tc-h03"}}
        """
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "10", event: "approval.resolved", data: selfEchoJSON))
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(updatedCards.last?.0, "approval:\(canonicalId)")
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)

        // 2) Server-marked statusOnly / owner_local_sync echo NEVER resumes waiting L3
        let statusOnlyApplied = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(
                id: canonicalId, status: "approved", actorDeviceId: "ios-1", toolCallId: "tc-h03", statusOnly: true, origin: "owner_local_sync"
            )
        )
        XCTAssertFalse(statusOnlyApplied)
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)

        // 3) Legacy high-risk L3 event missing actorDeviceId source proof NEVER resumes waiting L3
        let legacyMissingActorApplied = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId, status: "approved", actorDeviceId: nil, toolCallId: "tc-h03")
        )
        XCTAssertFalse(legacyMissingActorApplied)
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)

        // 4) Direct resolveRemoteDecision without verifiedIndependentRemoteActor rejects L3
        let directUnverified = await tasks.resolveRemoteDecision(runID: runId, toolID: "tc-h03", allow: true, fromCloud: true)
        XCTAssertEqual(directUnverified, .stale)
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)

        // 5) Independent remote denial from another device still denies cleanly
        let decisionTask = Task { await tasks.awaitDecision(runID: runId, toolID: "tc-h03") }
        let remoteDenied = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId, status: "denied", actorDeviceId: "ios-1", toolCallId: "tc-h03")
        )
        XCTAssertTrue(remoteDenied)
        let allowedResult = await decisionTask.value
        XCTAssertFalse(allowedResult)

        // 6) Independent remote approval from another device resumes L3 ONCE; duplicate is a no-op
        let runId2 = try await tasks.begin(conversationID: convId, title: "高危命令2", cancel: {})
        let approval2 = DesktopToolApproval(id: "tc-h03-2", name: "terminal_exec", arguments: #"{"command":"ls"}"#, reason: "查看")
        try await tasks.requestApproval(runID: runId2, approval: approval2)
        let canonicalId2 = DesktopCloudMacBridge.canonicalApprovalId(runID: runId2, toolCallId: "tc-h03-2")
        let decisionTask2 = Task { await tasks.awaitDecision(runID: runId2, toolID: "tc-h03-2") }
        let remoteApproved = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId2, status: "approved", actorDeviceId: "ios-1", toolCallId: "tc-h03-2")
        )
        XCTAssertTrue(remoteApproved)
        let allowedResult2 = await decisionTask2.value
        XCTAssertTrue(allowedResult2)
        let duplicateApproved = await bridge.applyCloudApprovalResolution(
            DesktopSSEApprovalResolvedPayload(id: canonicalId2, status: "approved", actorDeviceId: "ios-1", toolCallId: "tc-h03-2")
        )
        XCTAssertFalse(duplicateApproved)
    }

    // MARK: - 14. Hotfix A3 Compatibility (`approval.status_synced` & Remote L3 403 Suspended)

    func testApprovalStatusSyncedCollapsesInboxCardWithoutWakingLocalTask() async throws {
        let suite = "amber.phase2.status-synced.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("amber-phase2-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tasks = DesktopAgentTasks(directory: tmp)
        await tasks.waitUntilLoaded()
        let transport = MockMacReportingTransport()
        var availability = DesktopCloudPhase2FeatureAvailability()
        let bridge = DesktopCloudMacBridge(
            tasks: tasks,
            transportProvider: { transport },
            availabilityProvider: { availability },
            availabilityUpdater: { mutate in mutate(&availability) },
            deviceIdProvider: { "mac-self" }
        )
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        store.macCloudBridge = bridge
        var updatedCards: [(String, CrossDeviceCard.Status)] = []
        store.activeCrossDeviceCardStatusUpdater = { cardId, status in
            updatedCards.append((cardId, status))
        }

        let convId = UUID()
        let runId = try await tasks.begin(conversationID: convId, title: "本地高危审批", cancel: {})
        let approval = DesktopToolApproval(id: "tc-sync", name: "terminal_exec", arguments: #"{"command":"rm -rf /tmp/y"}"#, reason: "清理临时目录")
        try await tasks.requestApproval(runID: runId, approval: approval)
        let canonicalId = DesktopCloudMacBridge.canonicalApprovalId(runID: runId, toolCallId: "tc-sync")

        var localExecutionCount = 0
        let localWaiter = Task { @MainActor in
            _ = await tasks.awaitDecision(runID: runId, toolID: "tc-sync")
            if !Task.isCancelled {
                localExecutionCount += 1
            }
        }
        defer { localWaiter.cancel() }
        await Task.yield()

        let pendingItem = DesktopPendingApprovalItem(
            id: canonicalId,
            kind: "tool_approval",
            toolCallId: "tc-sync",
            toolName: "terminal_exec",
            detail: "rm -rf /tmp/y",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            createdAtMs: 2_000
        )
        store.pendingCrossDeviceApprovals = [pendingItem]

        // 1) Server `approval.status_synced` with statusOnly/localSync/owner_local_sync collapses inbox card without waking local task
        let statusSyncedJSON = """
        {"eventSeq":20,"type":"approval.status_synced","payload":{"id":"\(canonicalId)","status":"approved","actorDeviceId":"mac-self","ownerDeviceId":"mac-self","statusOnly":true,"localSync":true,"origin":"owner_local_sync","toolCallId":"tc-sync"}}
        """
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "20", event: "approval.status_synced", data: statusSyncedJSON))
        await Task.yield()

        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(updatedCards.last?.0, "approval:\(canonicalId)")
        XCTAssertEqual(updatedCards.last?.1, .done)
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)
        XCTAssertEqual(localExecutionCount, 0)

        // 2) `approval.status_synced` even with independent actorDeviceId and omitted statusOnly flag still never wakes local task
        store.pendingCrossDeviceApprovals = [pendingItem]
        let statusSyncedIndependentJSON = """
        {"eventSeq":21,"type":"approval.status_synced","payload":{"id":"\(canonicalId)","status":"denied","actorDeviceId":"ios-1","toolCallId":"tc-sync"}}
        """
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "21", event: "approval.status_synced", data: statusSyncedIndependentJSON))
        await Task.yield()

        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(updatedCards.last?.0, "approval:\(canonicalId)")
        XCTAssertEqual(updatedCards.last?.1, .failed)
        XCTAssertEqual(tasks.records.first(where: { $0.id == runId })?.status, .waiting)
        XCTAssertEqual(localExecutionCount, 0)
    }

    func testRemoteL3Approval403KeepsCardPendingShowsSuspendedNoticeAndAllowsDeny() async throws {
        // Verify pure HTTP 403 mapping for all server codes & requiresLocalApproval=true
        let expectedSuspended = DesktopCloudError.remoteHighRiskApprovalSuspended
        XCTAssertEqual(
            DesktopCloudClient.responseError(
                status: 403,
                data: Data(#"{"error":"操作（L3）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝","code":"remote_l3_approval_suspended","requiresLocalApproval":true,"riskLevel":"L3"}"#.utf8)
            ),
            expectedSuspended
        )
        XCTAssertEqual(
            DesktopCloudClient.responseError(
                status: 403,
                data: Data(#"{"error":"local only","code":"requires_local_approval","requiresLocalApproval":true}"#.utf8)
            ),
            expectedSuspended
        )
        XCTAssertEqual(
            DesktopCloudClient.responseError(
                status: 403,
                data: Data(#"{"error":"untrusted","code":"untrusted_approval_surface","requiresLocalApproval":false}"#.utf8)
            ),
            expectedSuspended
        )
        XCTAssertEqual(
            DesktopCloudClient.responseError(
                status: 403,
                data: Data(#"{"error":"local only","requiresLocalApproval":true}"#.utf8)
            ),
            expectedSuspended
        )

        let suite = "amber.phase2.l3-403.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let paired = DesktopCloudConnection(
            gatewayId: "gw-l3",
            name: "Cloud",
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "test-fp",
            deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "tok-l3")

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens
        )

        let counter = ApprovalHTTPStubCounter()
        ApprovalStubURLProtocol.setHandler { request in
            let bodyData: Data = {
                if let direct = request.httpBody { return direct }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read > 0 { collected.append(buffer, count: read) } else { break }
                }
                return collected
            }()
            let body = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let decision = body["decision"] as? String
            if decision == "deny" {
                counter.recordDeny()
                return (200, Data(#"{"resolved":true,"id":"apr-l3-403","status":"denied"}"#.utf8))
            }
            counter.recordApprove()
            return (
                403,
                Data(#"{"error":"操作（L3）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝","code":"remote_l3_approval_suspended","requiresLocalApproval":true,"riskLevel":"L3"}"#.utf8)
            )
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }

        store.client = DesktopCloudClient(
            addrs: paired.addrs,
            port: paired.port,
            fingerprint: paired.fingerprint,
            token: "tok-l3",
            protocolClasses: [ApprovalStubURLProtocol.self]
        )
        store.approvalForegroundCheck = { true }
        store.approvalBiometricVerifier = { _ in true }

        let l3Item = DesktopPendingApprovalItem(
            id: "apr-l3-403",
            kind: "tool_approval",
            toolCallId: "tc-l3-403",
            toolName: "terminal_exec",
            detail: "sudo reboot",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: false,
            sourceDeviceId: "cloud",
            sourcePlatform: "linux",
            createdAtMs: 3_000,
            expiresAtMs: 9_999_999_999_000
        )
        store.pendingCrossDeviceApprovals = [l3Item]

        // 1) Approve -> HTTP 403 remote_l3_approval_suspended: card stays pending, exact notice, no retry, no "请重试"
        let approveOK = await store.resolveCrossDeviceApproval(item: l3Item, decision: "approve")
        XCTAssertFalse(approveOK)
        XCTAssertEqual(store.pendingCrossDeviceApprovals, [l3Item])
        XCTAssertEqual(store.notice?.isError, true)
        XCTAssertEqual(store.notice?.text, "远程高危批准已暂停，请在目标设备本机确认，或直接拒绝")
        XCTAssertFalse(store.notice?.text.contains("请重试") ?? true)
        XCTAssertEqual(counter.snapshot().approves, 1)

        // 2) Deny path remains usable and resolves cleanly
        let denyOK = await store.resolveCrossDeviceApproval(item: l3Item, decision: "deny")
        XCTAssertTrue(denyOK)
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(store.notice, .init(text: "已拒绝操作", isError: false))
        XCTAssertEqual(counter.snapshot().denies, 1)
    }

    func testAndroidApprovalWithForeignConversationIdFallsBackToCurrentConversation() async throws {
        let suite = "amber.phase2.android-approval.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: MemoryCloudTokens()
        )
        let androidId = "b8131813-8d6e-4cb5-b9ae-0922df2dacd0"
        let foreignConvId = UUID().uuidString.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        store.pairedDevicesCapabilities = [
            DesktopCloudClient.PairedDeviceCapabilitiesSnapshot(
                deviceId: androidId,
                deviceName: "OPPO Find X8 Ultra",
                platform: "android",
                protocol: "device-tool/1",
                appVersion: "1.0.0",
                tools: [],
                consent: [:],
                live: true,
                updatedAtMs: nowMs
            )
        ]

        let original = DesktopConversation(title: "原会话", messages: [])
        let other = DesktopConversation(title: "另一会话", messages: [])
        let conversations = [original, other]
        let storage = DesktopMemoryConversationStorage(conversations)
        let workspace = DesktopWorkspace(settings: settings, storage: storage,
                                         provider: DesktopKMPProvider(), initialConversations: conversations)
        workspace.selectedID = original.id
        var attemptedTargets: [String?] = []
        store.activeCrossDeviceCardInserter = { card, targetConv in
            attemptedTargets.append(targetConv)
            return await workspace.persistCrossDeviceCard(card, conversationIdHex: targetConv)
        }
        store.activeCrossDeviceCardStatusUpdater = { cardId, status in
            await workspace.persistCrossDeviceCardStatus(cardId: cardId, status: status)
        }

        let envelope = """
        {
          "eventSeq": 50,
          "eventId": "evt_android_apr_1",
          "type": "approval.created",
          "occurredAtMs": \(nowMs),
          "conversationId": "\(foreignConvId)",
          "payload": {
            "id": "android_apr_mac_1",
            "kind": "tool_approval",
            "conversationId": "\(foreignConvId)",
            "toolCallId": "tc-android-1",
            "toolName": "android_virtual_screen_run",
            "detail": "高风险支付确认",
            "highRisk": true,
            "riskLevel": "L3",
            "requiresLocalApproval": false,
            "sourceDeviceId": "\(androidId)",
            "sourcePlatform": "android",
            "createdAtMs": \(nowMs)
          }
        }
        """
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "50", event: "approval.created", data: envelope))

        XCTAssertEqual(attemptedTargets, [foreignConvId])
        let insertedCards = workspace.conversations.first { $0.id == original.id }?.messages.compactMap(\.crossDeviceCard) ?? []
        XCTAssertEqual(insertedCards.count, 1)
        XCTAssertEqual(insertedCards.first?.sourceDeviceName, "OPPO Find X8 Ultra")
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.id), ["android_apr_mac_1"])
        workspace.selectedID = other.id
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "50", event: "approval.created", data: envelope))
        let resolved = #"{"type":"approval.status_synced","payload":{"id":"android_apr_mac_1","status":"approved"}}"#
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "51", event: "approval.status_synced", data: resolved))
        XCTAssertEqual(workspace.conversations.first { $0.id == original.id }?.messages.compactMap { $0.crossDeviceCard?.status }, [.done])
        XCTAssertTrue(workspace.conversations.first { $0.id == other.id }?.messages.isEmpty == true)

        // Cold-start / evicted-conversation recovery: approval persisted in `original`, then a restarted
        // workspace has only `other` loaded in memory while `original` lives in `storage`.
        workspace.selectedID = original.id
        let coldStartEnvelope = """
        {
          "eventSeq": 52,
          "eventId": "evt_android_apr_cold",
          "type": "approval.created",
          "occurredAtMs": \(nowMs + 20),
          "conversationId": "\(foreignConvId)",
          "payload": {
            "id": "android_apr_mac_cold",
            "kind": "tool_approval",
            "conversationId": "\(foreignConvId)",
            "toolCallId": "tc-android-cold",
            "toolName": "android_virtual_screen_run",
            "detail": "高风险转账确认",
            "highRisk": true,
            "riskLevel": "L3",
            "requiresLocalApproval": false,
            "sourceDeviceId": "\(androidId)",
            "sourcePlatform": "android",
            "createdAtMs": \(nowMs + 20)
          }
        }
        """
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "52", event: "approval.created", data: coldStartEnvelope))
        let restartedWorkspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: DesktopKMPProvider(),
            initialConversations: [other]
        )
        restartedWorkspace.selectedID = other.id
        store.activeCrossDeviceCardStatusUpdater = { cardId, status in
            await restartedWorkspace.persistCrossDeviceCardStatus(cardId: cardId, status: status)
        }
        let coldResolved = #"{"type":"approval.status_synced","payload":{"id":"android_apr_mac_cold","status":"denied"}}"#
        await store.handleSSEFrame(DesktopCloudSSEFrame(id: "53", event: "approval.status_synced", data: coldResolved))
        let reloadedOriginal = try await storage.load(original.id)
        let coldStatuses = reloadedOriginal?.messages.compactMap(\.crossDeviceCard)
            .filter { $0.cardId == "approval:android_apr_mac_cold" }.map(\.status)
        XCTAssertEqual(coldStatuses, [.failed])
        XCTAssertTrue(restartedWorkspace.conversations.first { $0.id == other.id }?.messages.isEmpty == true)
        XCTAssertNil(CrossDeviceInboxCardHistory.approvalCardOwner("approval:android_apr_mac_cold", defaults: defaults))
    }
}

private final class ApprovalHTTPStubCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var approves = 0
    private var denies = 0

    func recordApprove() {
        lock.lock()
        approves += 1
        lock.unlock()
    }

    func recordDeny() {
        lock.lock()
        denies += 1
        lock.unlock()
    }

    func snapshot() -> (approves: Int, denies: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (approves, denies)
    }
}

private final class VoiceTTSURLProtocol: ApprovalStubURLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.absoluteString == "http://127.0.0.1:47822/v1/audio/speech"
    }
}

class ApprovalStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> (Int, Data))?

    static func setHandler(_ newHandler: (@Sendable (URLRequest) -> (Int, Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    private static func currentHandler() -> (@Sendable (URLRequest) -> (Int, Data))? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.currentHandler(),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Test Doubles

private final class MemoryCloudTokens: DesktopCloudTokenStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    var rejectDelete = false
    func load(key: String) -> String? { values[key] }
    @discardableResult func store(key: String, value: String) -> Bool { values[key] = value; return true }
    @discardableResult func delete(key: String) -> Bool {
        guard !rejectDelete else { return false }
        values.removeValue(forKey: key)
        return true
    }
}

@MainActor
private final class RecordingNotificationDelivery: DesktopNotificationDelivery {
    struct Entry { var id: String; var title: String; var body: String; var userInfo: [String: String] }
    var sent: [Entry] = []
    func requestAuthorization() async throws -> Bool { true }
    func isAuthorized() async -> Bool { true }
    func send(identifier: String, title: String, body: String, userInfo: [String: String]) async throws {
        sent.append(Entry(id: identifier, title: title, body: body, userInfo: userInfo))
    }
}

private final class NoopScheduleActivity: DesktopScheduleActivity {
    func begin() {}
    func end() {}
}

actor MockMacReportingTransport: DesktopCloudMacReportingTransport {
    var snapshots: [(DesktopTaskRoute, DesktopTaskProgress)] = []
    var decision: DesktopSSEApprovalResolvedPayload?
    var failNextReport = false

    func failOnce() { failNextReport = true }
    func setDecision(_ payload: DesktopSSEApprovalResolvedPayload) { decision = payload }
    func reportProgress(_ progress: DesktopTaskProgress, route: DesktopTaskRoute) async throws {
        snapshots.append((route, progress))
    }
    var fetchCount = 0
    func fetchDecision(id: String) async throws -> DesktopSSEApprovalResolvedPayload {
        fetchCount += 1
        guard let decision, decision.id == id else { throw DesktopCloudError.notFound }
        return decision
    }
    var reportedApprovals: [DesktopMacApprovalReportRequest] = []
    var resolvedApprovals: [(id: String, request: DesktopApprovalResolveRequest)] = []
    var lastTasksSnapshot: DesktopMacTasksSnapshotRequest?
    var externalSessionRequests: [DesktopMacExternalSessionsRequest] = []
    var return404 = false
    var taskExpired = false
    func expireTaskOnce() { taskExpired = true }

    func setReturn404(_ value: Bool) { return404 = value }

    func reportDeviceApproval(_ request: DesktopMacApprovalReportRequest) async throws -> DesktopMacApprovalReportResponse {
        if return404 { throw DesktopCloudError.notFound }
        if taskExpired { taskExpired = false; throw DesktopCloudError.taskNotFound }
        if failNextReport { failNextReport = false; throw DesktopCloudError.unreachable }
        reportedApprovals.append(request)
        return DesktopMacApprovalReportResponse(id: request.id, status: "pending", createdAtMs: 1000)
    }

    func resolveApproval(id: String, request: DesktopApprovalResolveRequest, trustedForeground: Bool, biometricVerified: Bool) async throws -> DesktopApprovalResolveResponse {
        if return404 { throw DesktopCloudError.notFound }
        resolvedApprovals.append((id, request))
        return DesktopApprovalResolveResponse(resolved: true, id: id, status: "approved")
    }

    func putDeviceTasksSnapshot(_ request: DesktopMacTasksSnapshotRequest) async throws -> DesktopMacTasksSnapshotResponse {
        if return404 { throw DesktopCloudError.notFound }
        lastTasksSnapshot = request
        return DesktopMacTasksSnapshotResponse(accepted: true, updatedAtMs: request.sampledAtMs)
    }

    func postExternalSessions(_ request: DesktopMacExternalSessionsRequest) async throws -> DesktopMacExternalSessionsResponse {
        if return404 { throw DesktopCloudError.notFound }
        externalSessionRequests.append(request)
        return DesktopMacExternalSessionsResponse(accepted: true, count: request.sessions.count)
    }
}

private struct FakeScreenRecordingBackend: DesktopScreenRecordingBackend {
    var granted: Bool
    var requestResult: Bool
    var sizeBytes: Int64
    var videoPath = "/tmp/fake-screen.mp4"
    var posterPath: String? = "/tmp/fake-poster.jpg"

    func hasPermission() -> Bool { granted }
    func requestPermission() -> Bool { requestResult }
    func recordMainDisplay(seconds: Int, maxBytes: Int64) async throws -> DesktopScreenRecordOutput {
        DesktopScreenRecordOutput(
            videoPath: videoPath,
            posterPath: posterPath,
            durationMs: seconds * 1_000,
            sizeBytes: sizeBytes
        )
    }
}

private actor MockDeviceToolLoopTransport: DesktopCloudDeviceToolTransport {
    struct Submission: Sendable {
        let callId: String
        let payload: DesktopDeviceCallResultPayload
    }
    var submissions: [Submission] = []
    var submittedCallIds: [String] { submissions.map(\.callId) }
    func putDeviceCapabilities(_ payload: DesktopDeviceCapabilitiesPayload) async throws {}
    func pollDeviceCalls(waitSeconds: Int) async throws -> [DesktopDeviceCallItem] {
        try? await Task.sleep(for: .milliseconds(200))
        return []
    }
    func submitDeviceCallResult(callId: String, payload: DesktopDeviceCallResultPayload) async throws -> Int {
        submissions.append(Submission(callId: callId, payload: payload))
        return 200
    }
}

@MainActor final class DesktopChatSyncTests: XCTestCase {
    func testPrimaryMigrationPrefersSyncOverPinnedHistoryAndSurvivesRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "primary.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopKMPConversationStorage(directory: root)
        let synced = try XCTUnwrap(DesktopChatSyncMessage(clientMessageId: "remote", conversationKey: "primary",
            role: "assistant", text: "云端", attachmentPlaceholders: [], createdAtMs: 1234,
            originDeviceId: "phone").incoming(local: "mac"))
        let main = try await storage.save(.init(messages: [synced]))
        let legacy = try await storage.save(.init(title: "历史", messages: [.init(role: .user, text: "留存")], isPinned: true))
        for _ in 0..<2 {
            let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: DesktopKMPProvider())
            await workspace.waitUntilLoaded()
            XCTAssertEqual(workspace.selectedID, main.id)
            workspace.openConversationRecord(legacy.id)
            XCTAssertEqual(workspace.recordPreview?.id, legacy.id)
            XCTAssertEqual(workspace.selectedID, main.id)
            workspace.createConversation()
            workspace.selectMainConversation()
            XCTAssertEqual(workspace.chatTargets, [main.id: "primary"])
            XCTAssertEqual(workspace.summaries.count, 2)
            XCTAssertEqual(defaults.string(forKey: DesktopWorkspace.primaryConversationKey), main.id.uuidString)
        }
        let preserved = try await storage.load(legacy.id)
        XCTAssertEqual(preserved?.messages.first?.text, "留存")
        var older = try XCTUnwrap(DesktopChatSyncMessage(clientMessageId: "older", conversationKey: "primary",
            role: "assistant", text: "之前", attachmentPlaceholders: [], createdAtMs: 1000,
            originDeviceId: "phone").incoming(local: "mac"))
        older.createdAt = Date(timeIntervalSince1970: 1)
        _ = try await storage.save(.init(updatedAt: Date(timeIntervalSince1970: 1), messages: [older], isPinned: true))
        defaults.removeObject(forKey: DesktopWorkspace.primaryConversationKey)
        let migrated = DesktopWorkspace(settings: settings, storage: storage, provider: DesktopKMPProvider())
        await migrated.waitUntilLoaded()
        XCTAssertEqual(migrated.selectedID, main.id)
    }

    func testSyncedMainOpensInsteadOfLastDelegatedConversation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "sync.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let connection = DesktopCloudConnection(gatewayId: "g", name: "Test", addrs: [], port: 1,
                                                fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "local")
        let cloud = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens, autoStartDeviceToolLoop: false)
        let delegated = DesktopConversation(messages: [.init(role: .user, text: "来自设备")])
        let main = DesktopConversation(messages: [])
        let local = [delegated, main]
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(local),
                                         provider: DesktopKMPProvider(), initialConversations: local)
        let coordinator = DesktopMacDialogueCoordinator(fileURL: root.appendingPathComponent("journal.json"))
        let receipt = try coordinator.submit(deviceId: "phone", requestId: "request", text: "任务", kind: "message").receipt
        let task = try XCTUnwrap(receipt.workItemIds.first)
        XCTAssertTrue(coordinator.markRunStarted(workItemId: task, localConversationID: delegated.id))
        coordinator.settle(workItemId: task, outcome: "cancelled", text: "已取消")
        workspace.attachMacDialogue(coordinator)
        workspace.cloudSelf = cloud
        XCTAssertEqual(workspace.resolvedMainConversationID, main.id)
        cloud.setChatSync(true)
        XCTAssertEqual(workspace.visibleFallbackConversationID, main.id)
        XCTAssertNil(workspace.chatTargets[delegated.id])
        let entries = try await workspace.manageExtendedData(domain: "conversation", action: "list", arguments: [:])
        XCTAssertEqual(entries["total"] as? Int, 1)
        let deletion = try await workspace.manageExtendedData(domain: "conversation", action: "delete",
            arguments: ["id": main.id.uuidString, "_owner": delegated.id.uuidString])
        XCTAssertEqual(deletion["status"] as? String, "unsupported")
        XCTAssertEqual(workspace.resolvedMainConversationID, main.id)
        XCTAssertFalse(workspace.sidebarResults.contains { $0.id == delegated.id })
        workspace.openConversationRecord(delegated.id)
        XCTAssertEqual(workspace.recordPreview?.id, delegated.id)
        let incoming = try XCTUnwrap(DesktopChatSyncMessage(clientMessageId: "remote", conversationKey: "primary",
            role: "assistant", text: "跨端回复", attachmentPlaceholders: [], createdAtMs: 1234,
            originDeviceId: "phone").incoming(local: "mac"))
        let applied = try await workspace.mergeChat([incoming], key: "primary", check: {})
        XCTAssertTrue(applied)
        XCTAssertEqual(workspace.selectedConversation?.messages.map(\.text), ["来自设备"])
        workspace.selectMainConversation()
        XCTAssertEqual(workspace.selectedID, main.id)
        XCTAssertEqual(workspace.selectedConversation?.messages.map(\.text), ["跨端回复"])
        workspace.recordPreview = nil
        workspace.openConversationRecord(delegated.id)
        XCTAssertEqual(workspace.selectedID, main.id)
        XCTAssertEqual(workspace.recordPreview?.id, delegated.id)
    }

    func testTerminalProjectionRedactionAndBatchLimits() throws {
        var message = DesktopMessage(role: .assistant, text: "sk-abcdefghijklmnop\0 " + String(repeating: "🙂", count: 20_000),
                                     state: .streaming, createdAt: Date())
        func row() -> DesktopChatSyncMessage? { DesktopChatSyncMessage.upload(message, botID: "writer", name: "Mac") }
        XCTAssertNil(row())
        message.state = .complete
        let terminal = try XCTUnwrap(row())
        XCTAssertEqual(terminal.conversationKey, "bot:writer")
        XCTAssertFalse(terminal.text.contains("abcdefghijklmnop") || terminal.text.contains("\0"))
        XCTAssertLessThanOrEqual(terminal.text.utf16.count, 32_768)
        let (body, count) = try DesktopChatSync.batch(Array(repeating: terminal, count: 55)[...])
        XCTAssertLessThanOrEqual(body.count, 256 * 1024)
        XCTAssertTrue((1...50).contains(count))
        message.text = "data:image/png;base64,AAAA"
        XCTAssertEqual(row()?.text, "")
        XCTAssertEqual(row()?.attachmentPlaceholders.count, 1)
        message.tools = [.init(id: "call", name: "write", status: .pending)]
        XCTAssertNil(row())
        message = try DesktopKMPProvider().userMessage(id: UUID(), text: "看文件",
            attachments: [.init(name: "a.txt", mimeType: "text/plain", kind: .text, text: "file-only")])
        XCTAssertEqual(row()?.text, "看文件")
        XCTAssertEqual(row()?.attachmentPlaceholders.count, 1)
    }

    func testSSEBoundedPullBusyDeferralDurabilityAndUnpair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "sync.\(UUID())")!
        let tokens = MemoryCloudTokens()
        let connection = DesktopCloudConnection(gatewayId: "g", name: "Test", addrs: [], port: 1, fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        tokens.store(key: "cloudSelf.deviceToken", value: "local")
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let cloud = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens)
        let storage = DesktopKMPConversationStorage(directory: root)
        let local = DesktopConversation(messages: [.init(role: .user, text: "later", createdAt: Date())])
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: DesktopKMPProvider(), initialConversations: [local])
        workspace.cloudSelf = cloud
        cloud.chatSync.workspace = workspace
        XCTAssertFalse(cloud.cloudChatSyncEnabled)
        XCTAssertFalse(cloud.cloudFullMemorySyncEnabled)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let page = Data("""
        {"items":[
          {"seq":102,"clientMessageId":"old","conversationKey":"primary","role":"user","text":"old","attachmentPlaceholders":[],"createdAtMs":1,"originDeviceId":"p"},
          {"seq":103,"clientMessageId":"new","conversationKey":"primary","role":"assistant","text":"early","attachmentPlaceholders":["[图片]"],"createdAtMs":\(now - 60000),"originDeviceId":"p","originDeviceName":"手机"}
        ],"nextSeq":301,"latestSeq":301,"hasMore":false}
        """.utf8)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        ApprovalStubURLProtocol.setHandler { request in
            requests.withLock { $0.append(request.url?.query ?? request.httpMethod ?? "") }
            if request.url?.path == "/v1/unpair" { return (200, Data("{}".utf8)) }
            return (200, page)
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }
        cloud.client = DesktopCloudClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", token: "test",
                                          protocolClasses: [ApprovalStubURLProtocol.self])
        let cursor = cloud.syncKey("chat.cursor")
        defaults.set(true, forKey: cloud.syncKey("chat.backfilled"))
        defaults.set(999, forKey: cursor)
        workspace.generatingConversationIDs.insert(local.id)
        cloud.setChatSync(true)
        await cloud.chatSync.worker?.value
        XCTAssertEqual(defaults.integer(forKey: cursor), 999)
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 1)
        workspace.generatingConversationIDs.remove(local.id)
        await cloud.handleSSEFrame(.init(id: "1", event: "chat.sync", data: "{}"))
        await cloud.chatSync.worker?.value
        XCTAssertTrue(requests.withLock { $0.contains("afterSeq=101&limit=200") })
        XCTAssertEqual(defaults.integer(forKey: cursor), 301)
        let saved = try await storage.load(local.id)
        XCTAssertEqual(saved?.messages.map(\.text), ["early\n[图片]", "later"])
        let item = try XCTUnwrap(saved?.messages.first)
        XCTAssertNil(workspace.bubbleArrivals[.local(local.id, item.id)])
        XCTAssertEqual(item.chatContextMessage.text, "[来自 手机] early\n[图片]")
        XCTAssertNil(DesktopChatSyncMessage.upload(item, botID: nil, name: "Mac"))
        cloud.setChatSync(false)
        XCTAssertEqual(workspace.selectedConversation?.messages.count, 2)
        await cloud.unpair()
        XCTAssertNil(defaults.object(forKey: cursor))
        XCTAssertFalse(requests.withLock { $0.dropLast().contains("POST") })
    }
}

extension DesktopChatSyncTests {
    func testFirstSyncPostsOnlyRecentTerminalMessagesThenUsesIncrementalQueue() async throws {
        let defaults = UserDefaults(suiteName: "chat.upload.\(UUID())")!
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "local")
        let connection = DesktopCloudConnection(gatewayId: "gw", name: "test", addrs: [], port: 1, fingerprint: "fp", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let cloud = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens)
        let now = Date()
        var messages = (0...201).map { DesktopMessage(role: .user, text: "\($0)", createdAt: now.addingTimeInterval(Double($0 - 300))) }
        messages.append(.init(role: .assistant, text: "stream", state: .streaming, createdAt: now))
        messages.append(.init(role: .user, text: "expired", createdAt: now.addingTimeInterval(-8 * 86400)))
        let local = DesktopConversation(messages: messages)
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([local]),
                                         provider: DesktopKMPProvider(), initialConversations: [local])
        workspace.cloudSelf = cloud
        cloud.chatSync.workspace = workspace
        let posts = OSAllocatedUnfairLock(initialState: [[String]]())
        ApprovalStubURLProtocol.setHandler { request in
            guard request.url?.path == "/v2/sync/messages" else { return (404, Data()) }
            if request.httpMethod == "GET" {
                return (200, Data(#"{"items":[],"latestSeq":0,"nextSeq":0,"hasMore":false}"#.utf8))
            }
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream, data.isEmpty {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&bytes, maxLength: bytes.count)
                    guard count > 0 else { break }
                    data.append(bytes, count: count)
                }
            }
            guard let rows = try? JSONDecoder().decode([String: [DesktopChatSyncMessage]].self, from: data)["messages"] else {
                return (400, Data())
            }
            posts.withLock { $0.append(rows.map(\.text)) }
            let results = rows.map { ["clientMessageId": $0.clientMessageId, "status": "accepted"] }
            return (200, (try? JSONEncoder().encode(["results": results])) ?? Data())
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }
        cloud.client = DesktopCloudClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", token: "test",
                                          protocolClasses: [ApprovalStubURLProtocol.self])
        cloud.setChatSync(true)
        await cloud.chatSync.worker?.value
        XCTAssertEqual(posts.withLock { $0.map(\.count) }, [50, 50, 50, 50])
        XCTAssertEqual(posts.withLock { $0.flatMap { $0 } }, (2...201).map(String.init))
        let queueKey = cloud.syncKey("chat.pending")
        defaults.set([UUID().uuidString: local.id.uuidString, UUID().uuidString: UUID().uuidString], forKey: queueKey)
        let reply = DesktopMessage(role: .assistant, text: "final", createdAt: now)
        workspace.conversations[0].messages.append(reply)
        cloud.chatSync.enqueue([reply], owner: local.id, store: cloud)
        await cloud.chatSync.worker?.value
        await cloud.handleSSEFrame(.init(id: "2", event: "chat.sync", data: "{}"))
        await cloud.chatSync.worker?.value
        XCTAssertEqual(posts.withLock { $0.count }, 5)
        XCTAssertEqual(posts.withLock { $0.last }, ["final"])
        XCTAssertTrue(defaults.dictionary(forKey: queueKey)?.isEmpty == true)
    }
}

// Exercise the production queue while offline, without starting an upload.
@MainActor func captureChatSyncQueue(_ workspace: DesktopWorkspace) throws -> DesktopCloudSelfStore {
    let defaults = UserDefaults(suiteName: "chat.offline.\(UUID())")!
    let tokens = MemoryCloudTokens()
    tokens.store(key: "cloudSelf.deviceToken", value: "test")
    let connection = DesktopCloudConnection(gatewayId: "test", name: "test", addrs: [], port: 1, fingerprint: "fp", deviceId: "mac")
    defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
    let store = DesktopCloudSelfStore(settings: workspace.settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                      defaults: defaults, tokens: tokens)
    store.client = nil
    workspace.cloudSelf = store
    store.chatSync.workspace = workspace
    store.setChatSync(true)
    return store
}

@MainActor final class DesktopVoiceMessageTests: XCTestCase {
    func testVoiceAndCompletedReactionEndTurnButPendingOrOtherToolsDoNot() async throws {
        let bridge = DesktopProviderBridge.shared
        let voice = try bridge.toolInvocation(callId: "v", name: VoiceMessageTool.name, arguments: #"{"text":"早安"}"#)
        let call = try XCTUnwrap(voice.parts.first as? UIMessagePart.Tool)
        let audio = try VoiceClip(url: URL(fileURLWithPath: "/tmp/v.mp3"), seconds: 2, transcript: "早安").part()
        let sent = PromptTranscript.shared.doCopyTool(tool: call, input: call.input, output: [audio])
        func batch(_ name: String, complete: Bool) throws -> UIMessage {
            let message = try bridge.toolInvocation(callId: "c", name: name, arguments: "{}")
            let other = try XCTUnwrap(message.parts.first as? UIMessagePart.Tool)
            let output = complete ? [UIMessagePart.Text(text: "ok", metadata: nil)] : []
            let companion = PromptTranscript.shared.doCopyTool(tool: other, input: other.input, output: output)
            return UIMessage(id: voice.id, role: voice.role, parts: [sent, companion], annotations: voice.annotations,
                             createdAt: voice.createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        }
        XCTAssertTrue(DesktopVoiceTurn.isTerminal(try batch("react_to_message", complete: true)))
        XCTAssertTrue(DesktopVoiceTurn.isTerminal(try batch("quote_reply", complete: true)))
        XCTAssertFalse(DesktopVoiceTurn.isTerminal(try batch("react_to_message", complete: false)))
        XCTAssertFalse(DesktopVoiceTurn.isTerminal(try batch("history_search", complete: true)))
        var scope = DesktopSkillToolScope()
        scope.apply(["history_search"])
        XCTAssertTrue(scope.permits(VoiceMessageTool.name))
        XCTAssertTrue(scope.permits("quote_reply"))
        let result = await DesktopMessageReactionTool.execute(arguments: ["emoji": NSNull()]) { _, emoji in
            XCTAssertNil(emoji)
            return DesktopLocalMessageReactionResult(applied: true, changed: true)
        }
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["action"] as? String, "removed")
    }

    func testLocalSystemVoiceEventProducesAudioAndReportsLengthFallback() async throws {
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials(),
                                       voiceSecrets: DesktopMemoryVoiceSecretStore())
        let tools = DesktopReplyTools(settings: settings, owner: UUID(), history: [])
        guard case .filledParts(let output) = await tools.send("你好", eventID: UUID().uuidString) else { return XCTFail() }
        let audio = try XCTUnwrap(output.first as? UIMessagePart.Audio)
        let clip = try XCTUnwrap(VoiceClip(audio))
        defer { try? FileManager.default.removeItem(at: clip.url) }
        XCTAssertGreaterThan(try AVAudioFile(forReading: clip.url).length, 0)
        XCTAssertEqual(clip.transcript, "你好")
        let long = String(repeating: "我", count: 600)
        guard case .filledParts(let parts) = await tools.send(long, eventID: UUID().uuidString) else { return XCTFail() }
        XCTAssertEqual((parts.first as? UIMessagePart.Text)?.text, long)
        XCTAssertTrue((parts.last as? UIMessagePart.Text)?.text.contains("已降级为文字。原因是语音超过 60 秒") == true)
    }

    func testDurationFallbackAndCanonicalHistory() async throws {
        XCTAssertEqual(try VoiceMessageTool.duration(60), 60)
        XCTAssertThrowsError(try VoiceMessageTool.duration(60.001))
        XCTAssertThrowsError(try VoiceMessageTool.duration(.nan))
        XCTAssertThrowsError(try VoiceMessageTool.check(String(repeating: "字", count: 121), speed: 0.5))
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        let tools = DesktopReplyTools(settings: settings, owner: UUID(), history: [])
        guard case .filledParts(let parts) = await tools.send("你好") else { return XCTFail("应回退文字") }
        XCTAssertEqual((parts.first as? UIMessagePart.Text)?.text, "你好")

        let bridge = DesktopProviderBridge.shared
        let invocation = try bridge.toolInvocation(callId: "v1", name: VoiceMessageTool.name, arguments: #"{"text":"你好"}"#)
        let call = try XCTUnwrap(invocation.parts.first as? UIMessagePart.Tool)
        func finished(_ output: [UIMessagePart]) -> UIMessage {
            let tool = PromptTranscript.shared.doCopyTool(tool: call, input: call.input, output: output)
            return UIMessage(id: invocation.id, role: invocation.role, parts: [tool], annotations: invocation.annotations,
                             createdAt: invocation.createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        }
        XCTAssertFalse(DesktopVoiceTurn.isTerminal(invocation))
        XCTAssertTrue(DesktopVoiceTurn.isTerminal(finished(parts)))
        let fallback = finished(parts)
        let textOnly = DesktopVoiceTurn.display(fallback).parts.compactMap { ($0 as? UIMessagePart.Text)?.text }
        XCTAssertEqual(textOnly, ["你好"])
        let model = DesktopVoiceTurn.request([fallback], index: "").first
        XCTAssertTrue((model?.parts.last as? UIMessagePart.Text)?.text.contains("已降级为文字") == true)
        let clip = VoiceClip(url: URL(fileURLWithPath: "/tmp/local-only.mp3"), seconds: 5, transcript: "你好")
        let result = finished([try clip.part()])
        XCTAssertTrue(DesktopVoiceTurn.isTerminal(result))
        let displayed = DesktopVoiceTurn.display(result)
        let json = try bridge.projectMessages(messages: [displayed])
        var message = try XCTUnwrap(DesktopJSON.decode([DesktopMessage].self, from: json).first)
        XCTAssertEqual(message.orderedContentParts.first?.audio?.voice, clip)
        let history = message.voiceHistoryMessage
        XCTAssertEqual(history.text, "[语音消息 5s] 你好")
        XCTAssertFalse(history.canonicalJSON?.contains("local-only") ?? true)
        let decoded = try bridge.messages(json: DesktopJSON.encode([history]))
        XCTAssertEqual((decoded.first?.parts.first as? UIMessagePart.Text)?.text, history.text)
        message.createdAt = Date()
        let upload = try XCTUnwrap(DesktopChatSyncMessage.upload(message, botID: nil, name: "Mac"))
        XCTAssertEqual(upload.text, history.text)
        XCTAssertTrue(upload.attachmentPlaceholders.isEmpty)
    }

    func testCloudAttachmentRealDurationCacheAndTranscriptFallback() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: source) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        try AVAudioFile(forWriting: source, settings: format.settings).write(from: buffer)
        let bytes = try Data(contentsOf: source)
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "a", "kind": "audio", "sourceDeviceId": "phone", "sourceDeviceName": "phone",
            "sourcePlatform": "ios", "mimeType": "audio/wav", "byteSize": bytes.count,
            "createdAtMs": 1, "expiresAtMs": 2, "dataBase64": bytes.base64EncodedString()
        ])
        let calls = OSAllocatedUnfairLock(initialState: 0)
        ApprovalStubURLProtocol.setHandler { request in
            calls.withLock { $0 += 1 }
            return request.url?.path == "/v2/relay/items/a" ? (200, data) : (404, Data())
        }
        defer { ApprovalStubURLProtocol.setHandler(nil) }
        let client = DesktopCloudClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test", token: "test",
                                        protocolClasses: [ApprovalStubURLProtocol.self])
        let connection = DesktopCloudConnection(gatewayId: UUID().uuidString, name: "test", addrs: [], port: 1,
                                                 fingerprint: "test", deviceId: "mac")
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        let event = try JSONDecoder().decode(DesktopCloudDialogueEvent.self, from: Data(#"""
        {"id":"v","kind":"proactive_message","seq":1,"text":"","proactive":{"signalId":"s"},
         "voiceMessage":{"version":"voice-msg-v1","transcript":"提醒","maxDurationSeconds":60,
                         "estimatedDurationSeconds":59,"audioAttachmentId":"a","pureVoice":true}}
        """#.utf8))
        session.applySSEDialogueEvent(event)
        await session.prepareVoice(event)
        XCTAssertEqual(session.proactiveCards.first?.text, "提醒")
        let clip = try XCTUnwrap(session.voiceClips[event.id])
        defer { try? FileManager.default.removeItem(at: clip.url) }
        XCTAssertEqual(clip.seconds, 1)
        XCTAssertEqual(event.body(hasClip: true), "")
        let reopened = DesktopCloudDialogueSession(client: client, connection: connection)
        await reopened.prepareVoice(event)
        XCTAssertEqual(reopened.voiceClips[event.id], clip)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        let fallback = DesktopCloudDialogueEvent(id: "fallback", kind: "assistant_reply", text: "", seq: 2,
            voiceMessage: .init(version: "voice-msg-v1", transcript: "仅文字", estimatedDurationSeconds: 3,
                                maxDurationSeconds: 60, audioAttachmentId: nil, pureVoice: true))
        await reopened.prepareVoice(fallback)
        XCTAssertNil(reopened.voiceClips[fallback.id])
        XCTAssertEqual(fallback.body(hasClip: false), "仅文字")
        // Exercise the configured OpenAI-compatible TTS path without calling a paid provider.
        let settings = DesktopSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                       credentials: DesktopMemoryCredentials(), voiceSecrets: DesktopMemoryVoiceSecretStore())
        let profile = TtsEngineProfile(id: "tts", name: "test", provider: .openaiCompatible,
            baseUrl: "http://127.0.0.1:47822/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts-1", voiceId: "alloy", speed: 1.25, instructions: "", streaming: false)
        XCTAssertNotNil(settings.upsertTtsProfile(profile, apiKey: "local-test", activate: true))
        XCTAssertTrue(URLProtocol.registerClass(VoiceTTSURLProtocol.self))
        defer { URLProtocol.unregisterClass(VoiceTTSURLProtocol.self) }
        ApprovalStubURLProtocol.setHandler { request in
            calls.withLock { $0 += 1 }
            return (200, bytes)
        }
        session.voiceSettings = settings
        await session.prepareVoice(fallback)
        let synthesized = try XCTUnwrap(session.voiceClips[fallback.id])
        defer { try? FileManager.default.removeItem(at: synthesized.url) }
        XCTAssertEqual(synthesized.seconds, 1)
        await session.prepareVoice(fallback)
        XCTAssertEqual(calls.withLock { $0 }, 2)
        session.invalidate()
        reopened.invalidate()
    }
}

@MainActor
final class DesktopCloudStorylineTests: XCTestCase {
    private let connection = DesktopCloudConnection(gatewayId: UUID().uuidString, name: "Test",
        addrs: [], port: 1, fingerprint: "test", deviceId: "mac")
    private let client = DesktopCloudClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test",
        token: "test", protocolClasses: [ApprovalStubURLProtocol.self])

    func testAppConfigCloudTimePatchRoundTripsOnlyValidatedFields() async throws {
        let suite = "amber.cloud.times.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); ApprovalStubURLProtocol.setHandler(nil) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens)
        store.client = client
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage(), provider: DesktopKMPProvider())
        workspace.cloudSelf = store
        let patch = ["quietHoursStart": "22:40", "quietHoursEnd": "07:05", "pulseTime": "09:15"]
        ApprovalStubURLProtocol.setHandler { request in
            if request.url?.path == "/v2/proactive/summary" { return (200, Data(#"{"restraint":{}}"#.utf8)) }
            guard request.url?.path == "/v2/proactive/restraint", request.httpMethod == "PATCH" else { return (404, Data()) }
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream, body.isEmpty {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count > 0 { body.append(bytes, count: count) }
            }
            guard (try? JSONDecoder().decode([String: String].self, from: body)) == patch else { return (400, Data()) }
            return (200, Data("{\"restraint\":".utf8) + body + Data("}".utf8))
        }
        let result = try await workspace.manageAppConfig(domain: "proactive", action: "set", arguments: ["values": patch])
        XCTAssertEqual(result["after"] as? [String: String], patch)
        XCTAssertEqual(result["ok"] as? Bool, true)
        let invalid = try await workspace.manageAppConfig(domain: "proactive", action: "set",
            arguments: ["key": "pulseTime", "value": "24:00"])
        XCTAssertEqual(invalid["status"] as? String, "invalid_value")
        XCTAssertEqual(store.proactiveSummary?.restraint.pulseTime, "09:15")
    }

    func testCloudSystemVoiceWithoutAttachmentHasPlayableAudioAndNoDuplicateText() async throws {
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        let suite = "amber.story.voice.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { session.invalidate(); defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(),
                                       voiceSecrets: DesktopMemoryVoiceSecretStore())
        session.voiceSettings = settings
        XCTAssertEqual(settings.activeTtsProfile().provider, .system)
        let event = DesktopCloudDialogueEvent(id: "morning", kind: "proactive_message", text: "早上好", seq: 1,
            voiceMessage: .init(version: "voice-msg-v1", transcript: "早上好", estimatedDurationSeconds: 3,
                                maxDurationSeconds: 60, audioAttachmentId: nil, pureVoice: true),
            sourceKind: "spontaneous_checkin")
        XCTAssertEqual(session.displayBody(event), "")
        await session.prepareVoice(event)
        let clip = try XCTUnwrap(session.voiceClips[event.id])
        defer { try? FileManager.default.removeItem(at: clip.url) }
        XCTAssertEqual(session.displayBody(event), "")
        XCTAssertEqual(clip.transcript, "早上好")
        XCTAssertGreaterThan(try AVAudioFile(forReading: clip.url).length, 0)
        XCTAssertTrue((1...60).contains(clip.seconds))
    }

    func testSSEVoiceGapMarksOnlyLiveVoiceDuringInitialRefresh() async throws {
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        let suite = "amber.voice.gap.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { session.invalidate(); defaults.removePersistentDomain(forName: suite); ApprovalStubURLProtocol.setHandler(nil) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials(),
                                       voiceSecrets: DesktopMemoryVoiceSecretStore())
        settings.automaticSpeech = true
        session.voiceSettings = settings
        let page = Data(#"""
        {"items":[
          {"id":"old","kind":"assistant_reply","text":"","seq":1,"voiceMessage":{"version":"voice-msg-v1","transcript":"旧","estimatedDurationSeconds":1,"maxDurationSeconds":60,"audioAttachmentId":"old"}},
          {"id":"live","kind":"assistant_reply","text":"","seq":2,"voiceMessage":{"version":"voice-msg-v1","transcript":"新","estimatedDurationSeconds":1,"maxDurationSeconds":60,"audioAttachmentId":"live"}}
        ],"nextCursor":2}
        """#.utf8)
        ApprovalStubURLProtocol.setHandler { request in
            request.url?.path.contains("/relay/") == true ? (404, Data()) : (200, page)
        }
        session.select(DesktopCloudDialogueProjection.primaryConversationID)
        let event = try JSONDecoder().decode(DesktopCloudDialoguePage.self, from: page).items[1]
        session.applySSEDialogueEvent(event)
        XCTAssertEqual(session.liveVoiceIDs, ["live"])
        settings.automaticSpeech = false
        let deadline = Date().addingTimeInterval(3)
        while session.liveVoiceIDs.contains("live") && Date() < deadline { await Task.yield() }
        XCTAssertEqual(session.projection.cursor, 2)
        XCTAssertTrue(session.liveVoiceIDs.isEmpty)
        XCTAssertNil(session.voiceClips["old"])
        XCTAssertFalse(session.failedVoice.contains("old"))
    }

    func testSSEGapPullsMissingHeartbeatBeforeAdvancingCursorAndDeduplicates() async throws {
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        defer { session.invalidate(); ApprovalStubURLProtocol.setHandler(nil) }
        session.select(DesktopCloudDialogueProjection.primaryConversationID)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        ApprovalStubURLProtocol.setHandler { request in
            let after = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "after" }?.value ?? ""
            requests.withLock { $0.append(after) }
            switch after {
            case "1": return (200, Data(#"{"items":[{"kind":"proactive_message","id":"heartbeat","seq":2,"text":"新进展","proactive":{"signalId":"s"}}],"nextCursor":2}"#.utf8))
            case "2": return (200, Data(#"{"items":[{"kind":"assistant_reply","id":"reply","seq":3,"text":"回答"}],"nextCursor":3}"#.utf8))
            default: return (400, Data())
            }
        }
        var proactiveArrivals = 0
        session.onProactiveMessage = { proactiveArrivals += 1 }
        session.applySSEDialogueEvent(.init(id: "first", kind: "user_message", text: "问题", seq: 1))
        let reply = DesktopCloudDialogueEvent(id: "reply", kind: "assistant_reply", text: "回答", seq: 3)
        session.applySSEDialogueEvent(reply)
        session.applySSEDialogueEvent(reply)
        XCTAssertEqual(session.projection.cursor, 1)
        let deadline = Date().addingTimeInterval(3)
        while session.needsCatchUp && Date() < deadline { await Task.yield() }
        XCTAssertFalse(session.needsCatchUp)
        session.applySSEDialogueEvent(reply)
        XCTAssertEqual(session.projection.cursor, 3)
        XCTAssertEqual(proactiveArrivals, 1)
        XCTAssertEqual(session.projection.messages.map(\.id), ["first", "heartbeat", "reply"])
        let historical = try XCTUnwrap(session.projection.messages[1].origin)
        let live = try XCTUnwrap(session.projection.messages[2].origin)
        XCTAssertNil(session.bubbleArrivals[.cloud(historical)])
        XCTAssertTrue(try XCTUnwrap(session.bubbleArrivals[.cloud(live)]).claim(.row))
        session.applySSEDialogueEvent(reply)
        XCTAssertFalse(try XCTUnwrap(session.bubbleArrivals[.cloud(live)]).claim(.row))
        XCTAssertEqual(requests.withLock { $0 }, ["1", "2"])
    }

    func testPrimaryGapRefreshPreservesOtherScopeAndDoesNotReplayPastApprovals() async throws {
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        defer { session.invalidate(); ApprovalStubURLProtocol.setHandler(nil) }
        session.select("other")
        session.draft = "本机草稿"
        ApprovalStubURLProtocol.setHandler { _ in
            (200, Data(#"""
            {"items":[
              {"kind":"approval","id":"old","seq":1,"text":"","approvalId":"past"},
              {"kind":"proactive_message","id":"heartbeat","seq":2,"text":"新进展","proactive":{"signalId":"s"}},
              {"kind":"approval","id":"new","seq":3,"text":"","approvalId":"present"}
            ],"nextCursor":3}
            """#.utf8))
        }
        var approvals: [String] = []
        session.onApprovalEvent = { id, _ in approvals.append(id) }
        session.applySSEDialogueEvent(.init(id: "new", kind: "approval", text: "", seq: 3, approvalId: "present"))
        let deadline = Date().addingTimeInterval(3)
        while session.proactiveCards.isEmpty && Date() < deadline { await Task.yield() }
        XCTAssertEqual(session.proactiveCards.map(\.signalId), ["s"])
        XCTAssertEqual(approvals, ["present"])
        XCTAssertEqual(session.conversationID, "other")
        XCTAssertEqual(session.projection.cursor, 0)
        XCTAssertEqual(session.draft, "本机草稿")
    }

    func testLegacyDigestNeverLeaksViaChatOrQuoteAndSilentDeliveryRemains() throws {
        let owner = DesktopCloudDialogueProjection.primaryConversationID
        let page = try JSONDecoder().decode(DesktopCloudDialoguePage.self, from: Data("""
        {"items":[
          {"kind":"proactive_message","id":"dirty","seq":1,"text":"旧便签","proactive":{"signalId":"a","category":"OPEN_LOOP","urgency":"digest","silent":true}},
          {"kind":"proactive_message","id":"quiet","seq":2,"text":"静默投递","sourceKind":"open_loop_storyline","proactive":{"signalId":"b","category":"OPEN_LOOP","urgency":"normal","silent":true}},
          {"kind":"assistant_reply","id":"reply","seq":3,"text":"结果","replyTo":{"conversationId":"\(owner)","originLedgerId":"cloud-main","eventId":"dirty","preview":"旧便签"}}
        ],"nextCursor":3}
        """.utf8))
        var projection = DesktopCloudDialogueProjection()
        projection.apply(page, conversationID: owner)
        XCTAssertEqual(projection.messages.map(\.id), ["quiet", "reply"])
        XCTAssertNil(projection.messages.last?.replyTo)
        XCTAssertEqual(projection.proactiveCards.map(\.signalId), ["b"])
        // A v1 on-disk cache can already contain both the bad event and a quoted preview.
        let session = DesktopCloudDialogueSession(client: client, connection: connection)
        defer { session.invalidate() }
        var cached = DesktopCloudDialogueProjection()
        cached.cursor = page.nextCursor
        cached.messages = page.items.map { item in
            var event = item
            event.conversationId = owner
            return event
        }
        let digest = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        try FileManager.default.createDirectory(at: session.cacheDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(cached).write(to: session.cacheDirectory.appendingPathComponent(digest + ".json"))
        session.select(owner)
        XCTAssertEqual(session.projection.messages.map(\.id), ["quiet", "reply"])
        XCTAssertNil(session.projection.messages.last?.replyTo)
        XCTAssertEqual(page.items[1].displayName("赵匡胤"), "赵匡胤")
        XCTAssertEqual(page.items[2].displayName("赵匡胤"), "赵匡胤·云端")
        var voice = try JSONDecoder().decode(DesktopCloudDialogueEvent.self, from: Data(#"""
        {"id":"v","kind":"proactive_message","text":"配文","seq":4,"sourceKind":"spontaneous_checkin",
         "voiceMessage":{"version":"voice-msg-v1","maxDurationSeconds":60,"pureVoice":false,"transcript":"早安"}}
        """#.utf8))
        XCTAssertEqual(voice.displayName("赵匡胤"), "赵匡胤")
        XCTAssertEqual(voice.body(hasClip: true), "配文")
        voice.sourceKind = nil
        voice.omitOriginSuffix = true
        XCTAssertEqual(voice.displayName("赵匡胤"), "赵匡胤")
        let ordinary = DesktopCloudDialogueEvent(id: "t", kind: "task_result", text: "结果", seq: 5,
            omitOriginSuffix: true, sourceKind: "open_loop_storyline")
        XCTAssertEqual(ordinary.displayName("赵匡胤"), "赵匡胤·云端")
    }

    func testStorylinePrivacyAndParameters() throws {
        func make(_ text: String, mode: String = "explicit", time: Int64? = nil) throws -> DesktopCloudStorylineRequest {
            try DesktopCloudStorylineRequest(subject: text, facet: "发布时间", knownFact: "",
                deviceID: "mac", conversationID: UUID(), anchor: DesktopMessage(role: .user, text: text),
                mode: mode, nextMilestoneAtMs: time)
        }
        XCTAssertThrowsError(try make("R1"))
        let valid = try DesktopCloudStorylineRequest(subject: "R1", facet: "发布时间", knownFact: "",
            deviceID: "mac", conversationID: UUID(), anchor: DesktopMessage(role: .user, text: "帮我关注 R1 的发布时间"))
        XCTAssertEqual(valid.mode, "explicit")
        XCTAssertThrowsError(try make("123456789012"))
        XCTAssertThrowsError(try make("R1", mode: "invalid"))
        XCTAssertThrowsError(try make("R1", time: 0))
        XCTAssertThrowsError(try make("sk-abcdefghijklmnop"))
        XCTAssertFalse(DesktopSubagentToolPolicy.toolNames(for: nil).contains(DesktopStorylineTool.name))
        let running = DesktopToolCall(id: "watch", name: DesktopStorylineTool.name,
                                      input: #"{"action":"watch"}"#, status: .running)
        XCTAssertEqual(DesktopHumanStatusPhrase.livePhrase(for: running, hidesDetails: true), "在交给云端持续盯着")
    }

    func testStorylineTransportWallLocalQuoteAndTransientFacts() async throws {
        let suite = "amber.story.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); ApprovalStubURLProtocol.setHandler(nil) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tokens = MemoryCloudTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(settings: settings, searchSettings: DesktopSearchSettings(defaults: defaults),
                                          defaults: defaults, tokens: tokens)
        store.client = client
        let user = DesktopMessage(role: .user, text: "这条用户原话只能留在我的本机")
        let owner = DesktopConversation(messages: [user])
        let workspace = DesktopWorkspace(settings: settings, storage: DesktopMemoryConversationStorage([owner]),
                                          provider: DesktopKMPProvider())
        func context(_ roundtrip: String? = nil) -> DesktopRunContext {
            workspace.toolRunContext(conversationID: owner.id, toolsEnabled: true, subagentsEnabled: false,
                                     roundtripId: roundtrip, storylineAnchor: user)
        }
        XCTAssertNil(context().storylineTool)
        workspace.cloudSelf = store
        XCTAssertNil(context("incoming").storylineTool)
        let tool = try XCTUnwrap(context().storylineTool)
        XCTAssertFalse(DesktopStorylineTool.declaration.needsApproval)
        let request = try DesktopCloudStorylineRequest(subject: "公开主题", facet: "进度", knownFact: "尚未发布",
            deviceID: connection.deviceId, conversationID: owner.id, anchor: user)
        let encoded = try JSONEncoder().encode(request)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(user.text))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["subjectKey","facet","questionSummary","searchQuery","knownFacts","mode",
                                          "localDeviceId","localConversationId","localAnchorMessageId"])
        XCTAssertThrowsError(try DesktopCloudStorylineRequest(subject: user.text, facet: "进度", knownFact: "",
            deviceID: connection.deviceId, conversationID: owner.id, anchor: user))
        XCTAssertThrowsError(try DesktopCloudStorylineRequest(subject: "公开主题", facet: "进度", knownFact: "sk-abcdefghijklmnop",
            deviceID: connection.deviceId, conversationID: owner.id, anchor: user))
        let line = #"{"id":"line","subjectKey":"公开主题","facet":"进度","state":"在路上","canManage":true}"#
        let note = #"{"signalId":"note","topicKey":"t","title":"消息","summary":"便签","recordedAtEpochMs":1}"#
        let posted = OSAllocatedUnfairLock(initialState: Data())
        let paths = OSAllocatedUnfairLock(initialState: [String]())
        ApprovalStubURLProtocol.setHandler { request in
            let path = "\(request.httpMethod!) \(request.url!.path)"
            paths.withLock { $0.append(path) }
            let body: String
            switch path {
            case "GET /v2/proactive/summary":
                body = #"{"activeStorylinesCount":1,"storylines":[\#(line)],"silentNotes":[\#(note),{"signalId":"private","topicKey":"t","title":"私密","summary":"隐私","recordedAtEpochMs":2,"isPrivate":true}]}"#
            case "POST /v2/proactive/storylines":
                var data = request.httpBody ?? Data()
                if let stream = request.httpBodyStream, data.isEmpty {
                    stream.open()
                    defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&bytes, maxLength: bytes.count)
                        guard count > 0 else { break }
                        data.append(bytes, count: count)
                    }
                }
                posted.withLock { [data] in $0 = data }
                body = #"{"storyline":\#(line)}"#
            case "GET /v2/proactive/storylines":
                body = #"{"storylines":[\#(line)],"silentNotes":[\#(note)],"deliveredFacts":[{"storylineId":"line","subjectKey":"公开主题","facet":"进度","eventId":"e","summary":"新进展已送达","sourceLabel":"发布方","fetchedAtMs":1}]}"#
            case "PATCH /v2/proactive/storylines/line": body = #"{"ok":true,"item":{"id":"line","revision":7,"status":"active"}}"#
            case "POST /v2/proactive/storylines/line/mute": body = #"{"id":"line","muted":true}"#
            case "DELETE /v2/proactive/storylines/line": body = #"{"id":"line","deleted":true}"#
            default: return (404, Data())
            }
            return (200, Data(body.utf8))
        }
        _ = try await tool.execute(#"{"action":"watch","subject":"公开主题","angle":"进度","known_fact":"尚未发布","mode":"probe","next_milestone_ms":1900000000000,"localDeviceId":"forged"}"#)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: posted.withLock { $0 }) as? [String: Any])
        XCTAssertEqual(body["mode"] as? String, "probe")
        XCTAssertEqual(body["nextMilestoneAtMs"] as? Int64, 1_900_000_000_000)
        XCTAssertEqual(body["localDeviceId"] as? String, connection.deviceId)
        XCTAssertEqual(body["localConversationId"] as? String, owner.id.uuidString.lowercased())
        XCTAssertEqual(body["localAnchorMessageId"] as? String, user.id.uuidString.lowercased())
        XCTAssertEqual(body["knownFacts"] as? [String], ["尚未发布"])
        XCTAssertFalse(String(decoding: posted.withLock { $0 }, as: UTF8.self).contains(user.text))
        let listing = try await tool.execute(#"{"action":"list"}"#)
        let result = try DesktopJSON.decode([String: [[String: String]]].self, from: listing)
        XCTAssertEqual(result["storylines"]?.first?["storyline_id"], "line")
        XCTAssertFalse(listing.contains("silentNotes"))
        XCTAssertEqual(store.proactiveSummary?.activeStorylinesCount, 1)
        XCTAssertEqual(store.proactiveSummary?.silentNotes.count, 2)
        XCTAssertEqual(store.proactiveCards.map(\.signalId), ["note"])
        XCTAssertEqual(workspace.notesWallUnreadCount, 1)
        let saved = try XCTUnwrap(store.storylines.first)
        XCTAssertEqual(saved.currentState, "在路上")
        let rejected = try await workspace.manageExtendedData(domain: "storyline", action: "resume",
            arguments: ["id": "line", "values": ["searchQuery": "公开主题"]])
        XCTAssertEqual(rejected["ok"] as? Bool, false)
        let update = try await workspace.manageExtendedData(domain: "storyline", action: "update",
            arguments: ["id": "line", "values": ["searchQuery": "公开主题 新进度"]])
        XCTAssertEqual(update["revision"] as? Int64, 7)
        XCTAssertTrue(paths.withLock { $0.contains("PATCH /v2/proactive/storylines/line") })
        let shelf = DesktopStorylineShelf(store: store).frame(width: 420).padding()
        let image = try XCTUnwrap(ImageRenderer(content: shelf).nsImage)
        XCTAssertGreaterThan(image.size.height, 0)
        let snapshot = XCTAttachment(image: image)
        snapshot.name = "StorylineShelf"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        var event = DesktopCloudDialogueEvent(id: "event", kind: "proactive_message", text: "新进展", seq: 1,
            localDeviceId: connection.deviceId, localConversationId: request.localConversationId,
            localAnchorMessageId: request.localAnchorMessageId)
        let quote = await workspace.localStorylineQuote(for: event)
        XCTAssertEqual(quote?.preview, user.text)
        event.localDeviceId = "other"
        let foreign = await workspace.localStorylineQuote(for: event)
        XCTAssertNil(foreign)
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "test-model"
        let messages = try workspace.requestMessages(owner.messages, conversationID: owner.id,
                                                     configuration: config, rendererVersion: .v2)
        XCTAssertTrue(messages.contains { $0.role == .user && $0.text.contains("新进展已送达") })
        XCTAssertFalse(messages.contains { $0.role == .system && $0.text.contains("新进展已送达") })
        XCTAssertEqual(owner.messages.first?.text, user.text)
        _ = try await tool.execute(#"{"action":"mute","storyline_id":"line"}"#)
        XCTAssertTrue(store.storylines.isEmpty)
        XCTAssertTrue(store.storylinePage?.deliveredFacts.isEmpty == true)
        await store.refreshProactiveSummary()
        _ = try await tool.execute(#"{"action":"stop","storyline_id":"line"}"#)
        XCTAssertTrue(store.storylines.isEmpty)
        XCTAssertTrue(paths.withLock { $0.contains("POST /v2/proactive/storylines/line/mute") })
        XCTAssertEqual(paths.withLock { $0.last }, "DELETE /v2/proactive/storylines/line")
        XCTAssertTrue(store.forgetIfRevoked(DesktopCloudError.unauthorized))
        XCTAssertNil(context().storylineTool)
        do {
            _ = try await tool.execute(#"{"action":"list"}"#)
            XCTFail("已撤销配对的旧工具必须失效")
        } catch let error as DesktopCloudError {
            XCTAssertEqual(error, .server("云端配对已变更。"))
        }
    }
}

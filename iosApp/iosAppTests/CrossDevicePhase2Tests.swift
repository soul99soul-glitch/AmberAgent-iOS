import Foundation
import SwiftUI
import UIKit
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class CrossDevicePhase2Tests: XCTestCase {

    private struct FixedBiometricAuth: MacGatewayBiometricAuthenticating {
        let shouldApprove: Bool
        func verifyForegroundApproval(reason: String) async -> Bool { shouldApprove }
    }

    private func makeStubClient(
        handler: @escaping @Sendable (URLRequest) throws -> (Int, Data),
        sseHandler: MacGatewayClient.SSETransport? = nil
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
            },
            sseTransport: sseHandler
        )
    }

    private func makeStore(
        defaults: UserDefaults,
        biometric: Bool = true,
        foreground: Bool = true
    ) -> MacGatewayStore {
        MacGatewayStore(
            defaults: defaults,
            biometricAuthenticator: FixedBiometricAuth(shouldApprove: biometric),
            isApplicationForeground: { foreground },
            endpointRole: .cloud,
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
    }

    func testDeviceEventPollingResumesFromRestartedStream() async throws {
        let suite = "test.xdev2.device-events.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "crossDevice.selfEventsSeq.gw.ios"
        let oldID = UUID().uuidString.lowercased()
        let newID = UUID().uuidString.lowercased()
        defaults.set(["seq": 20, "streamId": oldID], forKey: key)
        let resumed = expectation(description: "Client reuses the new stream and cursor")
        let store = makeStore(defaults: defaults)
        defer { store.stopForegroundDeviceEventsConsumer() }
        let client = makeStubClient { request in
            guard let url = request.url, url.path == "/v2/devices/self/events" else { return (404, Data()) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let streamID = query.first { $0.name == "streamId" }?.value
            let sinceSeq = query.first { $0.name == "sinceSeq" }?.value
            if streamID == oldID && sinceSeq == "20" {
                return (200, Data("""
                    {"events":[],"latestSeq":2,"serverTimeMs":100,"streamId":"\(newID)","needsSnapshot":true}
                    """.utf8))
            }
            XCTAssertEqual(streamID, newID)
            XCTAssertEqual(sinceSeq, "2")
            resumed.fulfill()
            return (404, Data())
        }
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios"),
            client: client
        )
        store.startForegroundDeviceEventsConsumer()
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertEqual(defaults.dictionary(forKey: key)?["seq"] as? Int, 2)
    }

    // MARK: - 1. §1 Handoff Completion (Target Selection, Origin Pointer & `return_result` Write-Back)

    func testHandoffV2FieldsOriginStoreAndReturnResultWriteBack() async throws {
        let suite = "test.xdev2.handoff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Builder encodes `kind` and `targetConversationId`
        let req = CrossDeviceHandoffBuilder.buildRequest(
            kind: "return_result",
            targetDeviceId: "ios-origin",
            targetConversationId: "conv-origin-1",
            sourceDeviceName: "MacBook Pro",
            sourceConversationId: "conv-mac-2",
            title: "整理结果",
            summary: "合同要点已整理完毕",
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: "共 3 条核心条款")],
            pendingTask: nil
        )
        XCTAssertEqual(req.kind, "return_result")
        XCTAssertEqual(req.targetDeviceId, "ios-origin")
        XCTAssertEqual(req.targetConversationId, "conv-origin-1")

        // Origin pointer persistence
        let localConvId = UUID().uuidString.lowercased()
        let pointer = CrossDeviceHandoffOriginPointer(
            handoffId: "h-1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "Mac Studio",
            sourceConversationId: "mac-conv-9"
        )
        IOSHandoffOriginStore.save(pointer, for: localConvId, defaults: defaults)
        XCTAssertEqual(IOSHandoffOriginStore.origin(for: localConvId, defaults: defaults), pointer)

        // Incoming `kind = "return_result"` downloads attachment, writes `.result` card to original conversation, and deletes handoff ONLY after persistence.
        final class Recorder: @unchecked Sendable {
            var deletedIds: [String] = []
            var attachmentAvailable = false
        }
        let recorder = Recorder()
        let pdfBytes = Data("%PDF-1.7\nresult".utf8)
        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path == "/v2/relay/items/rly-out-1" && request.httpMethod == "GET" {
                guard recorder.attachmentAvailable else { return (503, Data()) }
                let json = """
                {
                  "id": "rly-out-1",
                  "kind": "file",
                  "sourceDeviceId": "mac-1",
                  "sourceDeviceName": "Mac Studio",
                  "sourcePlatform": "macos",
                  "mimeType": "application/pdf",
                  "filename": "summary.pdf",
                  "byteSize": \(pdfBytes.count),
                  "createdAtMs": 1765000010000,
                  "expiresAtMs": 9999999999000,
                  "dataBase64": "\(pdfBytes.base64EncodedString())"
                }
                """
                return (200, Data(json.utf8))
            }
            if path.hasPrefix("/v2/handoff/") && request.httpMethod == "DELETE" {
                let deletedId = String(path.dropFirst("/v2/handoff/".count))
                recorder.deletedIds.append(deletedId)
                return (200, Data(#"{"deleted":true,"id":"\#(deletedId)"}"#.utf8))
            }
            return (404, Data())
        }

        let store = makeStore(defaults: defaults)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )

        var inserted: [(CrossDeviceCard, String?)] = []
        store.activeCrossDeviceCardInserter = { card, targetConv in
            inserted.append((card, targetConv))
            return true
        }

        let returnItem = IOSHandoffItem(
            id: "hoff-ret-1",
            kind: "return_result",
            sourceConversationId: "mac-conv-9",
            targetConversationId: "conv-ios-orig",
            title: "合同重点清单",
            summary: "Mac 已整理完成",
            messages: [
                CrossDeviceHandoffMessage(
                    role: "assistant",
                    text: "已输出重点清单 PDF。",
                    attachments: [CrossDeviceHandoffAttachment(relayId: "rly-out-1", mimeType: "application/pdf", name: "summary.pdf")]
                )
            ],
            sourceDeviceId: "mac-1",
            sourceDeviceName: "Mac Studio",
            sourcePlatform: "macos",
            targetDeviceId: "ios-self",
            createdAtMs: 1_765_000_020_000,
            expiresAtMs: 9_999_999_999_000
        )

        let failed = await store.applyReturnResultHandoff(returnItem)
        XCTAssertFalse(failed)
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertTrue(recorder.deletedIds.isEmpty)

        recorder.attachmentAvailable = true
        let ok = await store.applyReturnResultHandoff(returnItem)
        XCTAssertTrue(ok)
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(inserted[0].1, "conv-ios-orig")
        XCTAssertEqual(inserted[0].0.kind, .result)
        XCTAssertEqual(inserted[0].0.payload.targetLabel, "Mac Studio")
        let savedPath = try XCTUnwrap(inserted[0].0.payload.attachments?.first?.localPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath))
        XCTAssertEqual(recorder.deletedIds, ["hoff-ret-1"])

        // §4.2: Deleted origin conversation safely discards & ACKs without inserting into any other conversation.
        var moved = returnItem
        moved.targetConversationId = "deleted-conversation"
        moved.id = "hoff-fallback"
        store.activeCrossDeviceConversationExists = { _ in false }
        let appliedAfterDeletion = await store.applyReturnResultHandoff(moved)
        XCTAssertTrue(appliedAfterDeletion)
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(recorder.deletedIds, ["hoff-ret-1", "hoff-fallback"])

    }

    func testHandoffToolAutoSelectsSingleOnlinePeer() async throws {
        let suite = "test.xdev2.handoff.single.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            var targetDeviceId: String?
            var kind: String?
        }
        let recorder = Recorder()
        let client = makeStubClient { request in
            if request.url?.path == "/v2/handoff",
               let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                recorder.targetDeviceId = obj["targetDeviceId"] as? String
                recorder.kind = obj["kind"] as? String
                let json = """
                {
                  "id": "hoff-auto-1",
                  "kind": "continue",
                  "sourceConversationId": "conv-1",
                  "title": "T",
                  "summary": "S",
                  "messages": [{"role":"user","text":"继续"}],
                  "sourceDeviceId": "ios-self",
                  "sourceDeviceName": "iPhone",
                  "sourcePlatform": "ios",
                  "targetDeviceId": "mac-only",
                  "createdAtMs": 1765000030000,
                  "expiresAtMs": 9999999999000
                }
                """
                return (201, Data(json.utf8))
            }
            return (404, Data())
        }

        let store = makeStore(defaults: defaults)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mac-only", deviceName: "Mac Studio", platform: "macos",
                protocol: "device-tool/1", appVersion: "2.9.0", tools: ["mac_run_task"],
                consent: [:], live: true, updatedAtMs: 100
            )
        ]

        _ = await IOSRelayToolService.execute(
            name: "handoff_to_device",
            arguments: "{}",
            conversationId: "conv-1",
            store: store,
            clientProvider: { client },
            cardInserter: { _, _ in true },
            handoffProvider: { targetId, pending in
                CrossDeviceHandoffBuilder.buildRequest(
                    targetDeviceId: targetId,
                    sourceDeviceName: "iPhone",
                    sourceConversationId: "conv-1",
                    title: "T",
                    summary: "S",
                    messages: [CrossDeviceHandoffMessage(role: "user", text: "继续")],
                    pendingTask: pending
                )
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: "handoff_to_device", arguments: "{}", conversationId: "conv-1",
                target: "mac-only", pairingDeviceId: "ios-self"
            )
        )
        XCTAssertEqual(recorder.targetDeviceId, "mac-only")
        XCTAssertEqual(recorder.kind, "continue")

        var secondPeer = store.pairedDevicesCapabilities[0]
        secondPeer.deviceId = "another-peer"
        store.pairedDevicesCapabilities.append(secondPeer)
        recorder.targetDeviceId = nil
        let ambiguous = await IOSRelayToolService.execute(
            name: "handoff_to_device", arguments: "{}", conversationId: "conv-1", store: store,
            clientProvider: { client }, handoffProvider: { _, _ in
                XCTFail("Must choose a target before preparing the handoff")
                return nil
            }
        )
        XCTAssertTrue(ambiguous.contains("target_required"))
        XCTAssertNil(recorder.targetDeviceId)
    }

    // MARK: - 2. §2 B Real-Time SSE Event Stream, 404 Fallback & APNs Push/Deep Links

    func testSSEFrameParserEnvelopeAndBackoffSchedule() throws {
        var parser = CrossDeviceSSEFrameParser()
        XCTAssertEqual(parser.feed(line: ": ping 1733238020123"), .heartbeat("ping 1733238020123"))
        XCTAssertEqual(parser.feed(line: "id: 1042"), .none)
        XCTAssertEqual(parser.feed(line: "event: approval.created"), .none)
        let dataLine = #"data: {"eventSeq":1042,"eventId":"evt_1","type":"approval.created","occurredAtMs":1733238000123,"conversationId":"conv-9","payload":{"id":"apr-1"}}"#
        XCTAssertEqual(parser.feed(line: dataLine), .none)

        guard case .frame(let frame) = parser.feed(line: "") else {
            return XCTFail("Expected complete SSE frame on blank line")
        }
        let envelope = try XCTUnwrap(CrossDeviceEventEnvelope.decode(from: frame))
        XCTAssertEqual(envelope.eventSeq, 1042)
        XCTAssertEqual(envelope.eventId, "evt_1")
        XCTAssertEqual(envelope.type, "approval.created")
        XCTAssertEqual(envelope.conversationId, "conv-9")

        // Backoff: 1 -> 2 -> 4 -> 8 -> 15s (±20% jitter)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 0, jitterUnit: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 1, jitterUnit: 0), 2.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 2, jitterUnit: 0), 4.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 3, jitterUnit: 0), 8.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 4, jitterUnit: 0), 15.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 9, jitterUnit: 1.0), 18.0, accuracy: 0.001)
        XCTAssertEqual(CrossDeviceSSEBackoff.delaySeconds(attempt: 0, jitterUnit: -1.0), 0.8, accuracy: 0.001)
    }

    func testSSEConnectedDispatchesEventsAndPausesPollingThen404FallsBackSilently() async throws {
        let suite = "test.xdev2.sse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = makeStore(defaults: defaults)
        var insertedCards: [CrossDeviceCard] = []
        var statusUpdates: [(String, CrossDeviceCard.Status)] = []
        store.activeCrossDeviceCardInserter = { card, _ in
            insertedCards.append(card)
            return true
        }
        store.activeCrossDeviceCardStatusUpdater = { cardId, status, _ in
            statusUpdates.append((cardId, status))
        }

        // 1) Connected SSE stream delivers approval.created -> approval.resolved -> orchestration.step_updated -> device.presence
        let streamHolder = AsyncThrowingStream<String, Error>.makeStream()
        let terminated = expectation(description: "Stopping the store cancels the stream reader")
        streamHolder.continuation.onTermination = { _ in terminated.fulfill() }
        let sseClient = makeStubClient(
            handler: { _ in (200, Data(#"{"now":1,"approvals":[],"handoffs":[],"relayItems":[],"callReceipts":[]}"#.utf8)) },
            sseHandler: { request in
                XCTAssertEqual(request.url?.path, "/v2/events/stream")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
                return (200, streamHolder.stream)
            }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: sseClient
        )
        store.startForegroundCrossDeviceEventStream()

        for _ in 0..<40 where store.crossDeviceEventStreamState != .connected {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.crossDeviceEventStreamState, .connected)
        XCTAssertNil(store.crossDeviceInboxPollingTask, "10s inbox polling must stop while SSE is connected")
        XCTAssertTrue(store.deviceToolLoop.isLongPollPaused, "Redundant device-tool long poll must pause while SSE is connected")

        streamHolder.continuation.yield(": ping 100")
        streamHolder.continuation.yield("id: 11")
        streamHolder.continuation.yield("event: approval.created")
        streamHolder.continuation.yield(#"data: {"eventSeq":11,"eventId":"e11","type":"approval.created","occurredAtMs":1765000000000,"payload":{"id":"apr-sse-1","kind":"tool_approval","toolCallId":"tc-1","toolName":"shell","detail":"rm -rf tmp","highRisk":true,"riskLevel":"L3","requiresLocalApproval":true,"sourceDeviceId":"mac-1","sourcePlatform":"macos","createdAtMs":1765000000000,"expiresAtMs":9999999999000}}"#)
        streamHolder.continuation.yield("")

        for _ in 0..<40 where store.pendingCrossDeviceApprovals.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pending = try XCTUnwrap(store.pendingCrossDeviceApprovals.first)
        store.crossDeviceApprovalErrorsBySourceKey[pending.sourceKey] = "请重试"
        streamHolder.continuation.yield("id: 12")
        streamHolder.continuation.yield("event: approval.resolved")
        streamHolder.continuation.yield(#"data: {"eventSeq":12,"eventId":"e12","type":"approval.resolved","occurredAtMs":1765000001000,"payload":{"id":"apr-sse-1","status":"approved"}}"#)
        streamHolder.continuation.yield("")

        streamHolder.continuation.yield("id: 13")
        streamHolder.continuation.yield("event: orchestration.step_updated")
        streamHolder.continuation.yield(#"data: {"eventSeq":13,"eventId":"e13","type":"orchestration.step_updated","occurredAtMs":1765000002000,"conversationId":"conv-orch","payload":{"kind":"orchestration","cardId":"orch:1","sourceDeviceId":"cloud","sourceDeviceName":"云端","title":"拍合同整理清单","status":"running","createdAt":1765000002000,"payload":{"taskId":"orch_1","currentStepIndex":0,"steps":[{"stepId":"s1","title":"手机拍照","targetDeviceId":"ios-self","targetDeviceName":"iPhone","tool":"device_media_latest","status":"done"}]}}}"#)
        streamHolder.continuation.yield("")

        for _ in 0..<40 where store.lastCrossDeviceEventSeq < 13 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.lastCrossDeviceEventSeq, 13)
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty, "approval.resolved must clear pending approval")
        XCTAssertNil(store.crossDeviceApprovalError(for: pending))
        XCTAssertEqual(statusUpdates.last?.0, "approval:apr-sse-1")
        XCTAssertEqual(statusUpdates.last?.1, .done)
        XCTAssertTrue(insertedCards.contains { $0.kind == .orchestration && $0.cardId == "orch:1" })

        store.stopForegroundCrossDeviceEventStream()
        await fulfillment(of: [terminated], timeout: 1)
        streamHolder.continuation.finish()

        // 2) HTTP 404 on /v2/events/stream silently degrades to 10s inbox polling without error notice
        let legacy404Client = makeStubClient { _ in (404, Data(#"{"error":"not_found"}"#.utf8)) }
        store.configureForTesting(
            connection: .init(gatewayId: "gw-old", name: "Old Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: legacy404Client
        )
        store.startForegroundCrossDeviceEventStream()
        for _ in 0..<40 where store.cloudFeatureAvailability.eventStreamSupported {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.cloudFeatureAvailability.eventStreamSupported)
        XCTAssertEqual(store.crossDeviceEventStreamState, .fallbackPolling)
        XCTAssertNil(store.notice, "404 SSE degradation must be silent")
        XCTAssertFalse(store.deviceToolLoop.isLongPollPaused)
        XCTAssertNotNil(store.crossDeviceInboxPollingTask)
        store.stopForegroundCrossDeviceInboxPolling()
    }

    func testSSEReconnectsWithLastEventIDAndResetsInboxCursor() async throws {
        let suite = "test.xdev2.sse.resume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AsyncThrowingStream<String, Error>.makeStream()
        let resumed = AsyncThrowingStream<String, Error>.makeStream()
        let store = makeStore(defaults: defaults)
        store.crossDeviceEventStreamReconnectBaseSeconds = [0.05]
        defer { store.stopForegroundCrossDeviceEventStream() }
        let requestedInboxReplay = expectation(description: "Reset reads the inbox from the start")
        let client = makeStubClient(handler: { request in
            if request.url?.path == "/v2/cross-device/inbox",
               request.url?.query?.contains("since=0") == true {
                requestedInboxReplay.fulfill()
            }
            return (200, Data(#"{"now":1234,"approvals":[],"handoffs":[],"relayItems":[],"callReceipts":[]}"#.utf8))
        }, sseHandler: { request in
            switch request.value(forHTTPHeaderField: "Last-Event-ID") {
            case "0": return (200, first.stream)
            case "10": return (200, resumed.stream)
            default:
                XCTFail("Reconnect must use the last consumed event ID")
                return (404, resumed.stream)
            }
        })
        store.configureForTesting(
            connection: .init(gatewayId: "resume", name: "Cloud", addrs: ["127.0.0.1"], port: 443, fingerprint: "fp", deviceId: "ios-self"),
            client: client
        )
        store.activeCrossDeviceCardInserter = { _, _ in true }
        store.lastCrossDeviceInboxCursorMs = 1234
        store.startForegroundCrossDeviceEventStream()
        first.continuation.yield(#"data: {"eventSeq":10,"eventId":"event-10","type":"relay.deleted","occurredAtMs":1000,"payload":{"id":"r10"}}"#)
        first.continuation.yield("")
        first.continuation.finish()
        resumed.continuation.yield(#"data: {"eventSeq":42,"eventId":"reset","type":"stream.reset","occurredAtMs":1001,"payload":{"reason":"cursor_expired","latestEventSeq":42}}"#)
        resumed.continuation.yield("")

        await fulfillment(of: [requestedInboxReplay], timeout: 2)
        for _ in 0..<40 where store.lastCrossDeviceEventSeq != 42 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.lastCrossDeviceEventSeq, 42)
        XCTAssertEqual(defaults.object(forKey: "crossDevice.eventCursor.resume.ios-self") as? Int64, 42)
    }

    func testCloudDialogueLiveEventsAndHistoryOnlyWriteBackOwnedTaskResults() async throws {
        let suite = "test.xdev2.cloud-history.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let localID = UUID().uuidString.lowercased()
        let cloudID = MacGatewayMessageReactionConstants.primaryConversationId
        let store = makeStore(defaults: defaults)
        let history = [
            MacGatewayCloudDialogueEvent(seq: 2, id: "old-chat-reply", kind: .assistantReply, role: "assistant",
                text: "Earlier cloud chat reply", topicId: "old-chat", workItemId: nil, conversationId: localID,
                causedByRequestId: "old-chat-request"),
            MacGatewayCloudDialogueEvent(seq: 3, id: "other-result", kind: .taskResult, role: "assistant",
                text: "Standalone cloud result", topicId: "other-task", workItemId: "work:other", conversationId: cloudID,
                causedByRequestId: "local-task-request"),
            MacGatewayCloudDialogueEvent(seq: 4, id: "local-result", kind: .taskResult, role: "assistant",
                text: "Task delegated from this conversation", topicId: "local-task", workItemId: "work:local",
                conversationId: localID, causedByRequestId: "local-task-request", createdAtMs: 1_700_000_000_000),
        ]
        let page = try JSONEncoder().encode(MacGatewayCloudDialogueEventsPage(items: history, nextCursor: 4))
        let client = makeStubClient { request in
            switch request.url?.path {
            case "/v2/cross-device/inbox":
                return (200, Data(#"{"now":1234,"approvals":[],"handoffs":[],"relayItems":[],"callReceipts":[]}"#.utf8))
            case "/v2/dialogue/events": return (200, page)
            default: return (404, Data())
            }
        }
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 443,
                              fingerprint: "fp", deviceId: "ios-self"),
            client: client
        )
        store.isCloudMainDialogueSelected = true
        store.cloudDialogueConversationId = cloudID
        for (id, conversationID, workID, unified) in [
            ("old-chat-request", localID, nil as String?, true),
            ("local-task-request", localID, "work:local", true),
            ("standalone-request", cloudID, nil as String?, false),
        ] {
            store.cloudDialogueSubmissions.append(.init(gatewayId: "gw", deviceId: "ios-self", kind: .mainMessage,
                requestId: id, workItemId: workID, text: id, receipt: nil, lastError: nil,
                updatedAt: Date(), conversationId: conversationID, isUnifiedDelegation: unified))
        }
        var inserted: [CrossDeviceCard] = []
        var targets: [String?] = []
        let saved = expectation(description: "Owned task result is written back")
        store.activeCrossDeviceCardInserter = { card, target in
            inserted.append(card)
            targets.append(target)
            if card.cardId == "result:cloud:local-task-request#\(localID)#work:local" { saved.fulfill() }
            return true
        }
        let liveEvent = MacGatewayCloudDialogueEvent(seq: 1, id: "standalone-reply", kind: .assistantReply,
            role: "assistant", text: "Standalone cloud chat", topicId: "standalone", workItemId: nil,
            conversationId: cloudID, causedByRequestId: "standalone-request")
        await store.handleCrossDeviceStreamEvent(.init(eventSeq: 100, eventId: liveEvent.id, type: "dialogue.event",
            occurredAtMs: 1000, conversationId: cloudID, payloadData: try JSONEncoder().encode(liveEvent)))
        await store.handleCrossDeviceStreamEvent(.init(eventSeq: 1, eventId: "reset", type: "stream.reset",
            occurredAtMs: 1001, conversationId: nil, payloadData: Data(#"{"latestEventSeq":1}"#.utf8)))
        await fulfillment(of: [saved], timeout: 1)

        XCTAssertEqual(store.lastCrossDeviceEventSeq, 1)
        XCTAssertTrue(store.cloudDialogueEvents.contains { $0.id == liveEvent.id })
        XCTAssertEqual(inserted.map(\.payload.detailText), [history[2].text])
        XCTAssertEqual(inserted.first?.sourceDeviceId, "cloud")
        XCTAssertEqual(inserted.first?.createdAt, 1_700_000_000_000)
        XCTAssertEqual(targets, [localID])
        XCTAssertFalse(store.allUnifiedDelegatedRuns(for: localID).contains { $0.workItemId == "work:other" })
    }

    func testStartupCleanupRemovesOnlyVerifiedCopiesAndPreservesMessageVariants() async throws {
        let suite = "test.xdev2.cloud-cleanup.\(UUID().uuidString)"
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
        let gateway = makeStore(defaults: defaults)
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "input", requestId: "chat", topicId: "topic",
            workItemIds: [], state: .consumed, replayed: false, conversationId: conversationId)
        gateway.cloudDialogueSubmissions = [.init(gatewayId: "gw", deviceId: "ios-self", kind: .mainMessage,
            requestId: "chat", workItemId: nil, text: "Earlier chat", receipt: receipt, lastError: nil,
            updatedAt: Date(), conversationId: conversationId, isUnifiedDelegation: true)]
        let original = MacGatewayCloudDialogueEvent(seq: 2, id: "reply", kind: .assistantReply, role: "assistant",
            text: "Earlier reply", topicId: "topic", workItemId: nil, conversationId: conversationId,
            causedByInputId: receipt.eventId, causedByRequestId: receipt.requestId)
        gateway.cloudDialogueEvents = [original]

        let user = UIMessage.companion.user(prompt: "Local user message")
        let assistant = UIMessage.companion.assistant(prompt: "Local assistant variant")
        let duplicate = CrossDeviceCard(kind: .result, cardId: "result:cloud:chat", sourceDeviceId: "ios-self",
            sourceDeviceName: "Cloud", title: "Earlier chat", status: .done, createdAt: 1,
            payload: .init(targetLabel: "云端", summary: original.text, detailText: original.text))
        var task = duplicate
        task.cardId = "result:cloud:task"
        let taskMessage = ChatCrossDeviceCardMetadata.makeMessage(for: task)
        let saved = await conversations.save(messages: [user, assistant, taskMessage], to: id)
        XCTAssertTrue(saved)
        let branch = await conversations.appendVariant(messageIndex: 1, message: ChatCrossDeviceCardMetadata.makeMessage(for: duplicate))
        XCTAssertEqual(branch, 1)
        let originalUpdateTime = try XCTUnwrap(conversations.currentConversation?.updateAt)

        let copies = try XCTUnwrap(gateway.legacyCloudReplyCardsByConversation()[conversationId])
        await conversations.removeLegacyCloudReplyCards(copies, from: id)
        let stored = try await conversations.loadConversationForOrchestration(id)
        let reloaded = try XCTUnwrap(stored)
        XCTAssertEqual(reloaded.currentMessages.map(\.id), [user.id, assistant.id, taskMessage.id])
        XCTAssertEqual(reloaded.messageNodes[1].messages.count, 1)
        XCTAssertEqual(reloaded.updateAt, originalUpdateTime)
        XCTAssertEqual(gateway.cloudDialogueEvents, [original])
    }

    func testAPNsDeepLinksAndPushTokenUnregister() async throws {
        // New §2.3 APNs deep links round-trip cleanly
        let cases: [(String, IOSAppDeepLink.Destination)] = [
            ("amber://approval/apr_123", .crossDeviceApproval(id: "apr_123")),
            ("amber://handoff/hnd_456", .crossDeviceHandoff(id: "hnd_456")),
            ("amber://relay/rly_789", .crossDeviceRelay(id: "rly_789")),
            ("amber://cloud-dialogue", .cloudDialogue),
        ]
        for (raw, expected) in cases {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(IOSAppDeepLink.parse(url), expected)
            XCTAssertEqual(IOSAppDeepLink.url(for: expected)?.absoluteString, raw)
        }

        // Fallback userInfo resolution without explicit deepLink
        XCTAssertEqual(
            AmberAppDelegate.resolveCrossDeviceDeepLink(from: ["approvalId": "apr_99"])?.absoluteString,
            "amber://approval/apr_99"
        )
        XCTAssertEqual(
            AmberAppDelegate.resolveCrossDeviceDeepLink(from: ["type": "cloud_reply"])?.absoluteString,
            "amber://cloud-dialogue"
        )

        // POST /v1/push-token sends provider="apns"; DELETE /v1/push-token unregisters; 503 maps to plain Chinese message
        final class Recorder: @unchecked Sendable {
            var registerBody: [String: Any]?
            var didDelete = false
        }
        let recorder = Recorder()
        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path == "/v1/push-token" && request.httpMethod == "POST" {
                recorder.registerBody = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return (200, Data("{}".utf8))
            }
            if path == "/v1/push-token" && request.httpMethod == "DELETE" {
                recorder.didDelete = true
                return (200, Data("{}".utf8))
            }
            if path == "/v1/test-push" {
                return (503, Data(#"{"error":"push_provider_not_configured"}"#.utf8))
            }
            return (404, Data())
        }
        try await client.registerPushToken("deadbeef", environment: "sandbox")
        XCTAssertEqual(recorder.registerBody?["provider"] as? String, "apns")
        XCTAssertEqual(recorder.registerBody?["platform"] as? String, "ios")
        XCTAssertEqual(recorder.registerBody?["appId"] as? String, Bundle.main.bundleIdentifier)
        try await client.unregisterPushToken()
        XCTAssertTrue(recorder.didDelete)

        do {
            try await client.testPush()
            XCTFail("Expected 503 error")
        } catch let err as MacGatewayError {
            XCTAssertEqual(err.localizedDescription, "云端尚未配置该平台推送凭据")
        }
    }

    // MARK: - 3. §3 C — D6 Biometric L3 Approval, Cloud-Routed Mac & LAN Acceleration

    func testD6AllowsForegroundBiometricApprovalOfMacL3RequiresLocalApproval() async throws {
        let suite = "test.xdev2.d6.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class HeaderRecorder: @unchecked Sendable {
            var lastHeaders: [String: String] = [:]
            var lastBody: [String: Any]?
        }
        let recorder = HeaderRecorder()
        let client = makeStubClient { request in
            if request.url?.path.hasSuffix("/resolve") == true {
                recorder.lastHeaders = request.allHTTPHeaderFields ?? [:]
                recorder.lastBody = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let status = recorder.lastBody?["decision"] as? String == "deny" ? "denied" : "approved"
                return (200, Data(#"{"resolved":true,"id":"apr-l3-mac","status":"\#(status)"}"#.utf8))
            }
            return (404, Data())
        }

        let l3Item = IOSPendingApprovalItem(
            id: "apr-l3-mac",
            kind: "tool_approval",
            toolCallId: "tc-rm",
            toolName: "shell_exec",
            detail: "rm -rf ./build",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        // 1) Foreground + biometric verified -> succeeds with both trust headers
        let store = makeStore(defaults: defaults, biometric: true, foreground: true)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pendingCrossDeviceApprovals = [l3Item]
        let approved = await store.resolveCrossDeviceApproval(item: l3Item, decision: "approve")
        XCTAssertTrue(approved)
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Trusted-Foreground"], "true")
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Biometric-Verified"], "true")
        XCTAssertEqual(recorder.lastBody?["biometricVerified"] as? Bool, true)

        // 2) Failed biometric -> blocked locally
        let deniedBioStore = makeStore(defaults: defaults, biometric: false, foreground: true)
        deniedBioStore.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        deniedBioStore.pendingCrossDeviceApprovals = [l3Item]
        recorder.lastHeaders = [:]
        let rejected = await deniedBioStore.resolveCrossDeviceApproval(item: l3Item, decision: "approve")
        XCTAssertFalse(rejected)
        XCTAssertTrue(recorder.lastHeaders.isEmpty)

        let voiceRejected = await deniedBioStore.resolveCrossDeviceApproval(item: l3Item, decision: "approve", allowBiometricPrompt: false)
        XCTAssertFalse(voiceRejected)
        XCTAssertTrue(recorder.lastHeaders.isEmpty)

        let denied = await deniedBioStore.resolveCrossDeviceApproval(item: l3Item, decision: "deny")
        XCTAssertTrue(denied)
        XCTAssertNil(recorder.lastHeaders["X-Amber-Trusted-Foreground"])
        XCTAssertNil(recorder.lastHeaders["X-Amber-Biometric-Verified"])
        XCTAssertEqual(recorder.lastBody?["trustedForeground"] as? Bool, false)
    }

    func testH02SuspendedRemoteL3ApprovalGivesExplicitFeedbackAndPreservesDeny() async throws {
        let suite = "test.h02.suspended.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/resolve") {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                if body["decision"] as? String == "deny" {
                    return (200, Data(#"{"resolved":true,"id":"apr-l3-susp","status":"denied"}"#.utf8))
                }
                return (403, Data(#"{"error":"操作（L3）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝","code":"remote_l3_approval_suspended","requiresLocalApproval":true,"riskLevel":"L3"}"#.utf8))
            }
            if path == "/v1/amber/decision" {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                if body["sessionKey"] as? String == "amber:ordinary" { return (200, Data("{}".utf8)) }
                if body["allow"] as? Bool == false {
                    return (200, Data("{}".utf8))
                }
                return (403, Data(#"{"error":"操作（L3）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝","code":"remote_l3_approval_suspended","requiresLocalApproval":true,"riskLevel":"L3"}"#.utf8))
            }
            return (200, Data("{}".utf8))
        }

        let store = makeStore(defaults: defaults, biometric: true, foreground: true)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )

        // 1) Unified /v2/approvals/{id}/resolve returns 403 suspended -> explicit suspended/waiting feedback & item stays pending
        let l3Item = IOSPendingApprovalItem(
            id: "apr-l3-susp",
            kind: "tool_approval",
            toolCallId: "tc-l3-susp",
            toolName: "ssh_profile_create",
            detail: "add host",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: false,
            sourceDeviceId: "cloud",
            sourcePlatform: "linux",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )
        store.pendingCrossDeviceApprovals = [l3Item]
        let resolveOk = await store.resolveCrossDeviceApproval(item: l3Item, decision: "approve")
        XCTAssertFalse(resolveOk)
        XCTAssertEqual(store.notice?.isError, true)
        XCTAssertTrue(store.notice?.text.contains("暂挂") == true)
        XCTAssertTrue(store.notice?.text.contains("等待") == true)
        XCTAssertEqual(store.pendingCrossDeviceApprovals.count, 1)

        // Deny still works
        let denyOk = await store.resolveCrossDeviceApproval(item: l3Item, decision: "deny")
        XCTAssertTrue(denyOk)
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)

        // 2) Legacy /v1/amber/decision returns 403 suspended -> explicit suspended/waiting feedback; deny still works
        let legacyAllow = await store.decide(
            sessionKey: "amber:run-l3",
            toolCallId: "tc-l3-legacy",
            allow: true,
            source: .foregroundApp,
            refreshAfterDecision: false
        )
        XCTAssertFalse(legacyAllow)
        XCTAssertEqual(store.notice?.isError, true)
        XCTAssertTrue(store.notice?.text.contains("暂挂") == true)
        XCTAssertTrue(store.notice?.text.contains("等待") == true)

        let ordinary = await store.decide(sessionKey: "amber:ordinary", toolCallId: "tc-l3-legacy",
            allow: true, source: .foregroundApp, refreshAfterDecision: false)
        XCTAssertTrue(ordinary, "An L3 rejection in another session must not block this approval")

        let legacyDeny = await store.decide(
            sessionKey: "amber:run-l3",
            toolCallId: "tc-l3-legacy",
            allow: false,
            source: .foregroundApp,
            refreshAfterDecision: false
        )
        XCTAssertTrue(legacyDeny)
    }

    func testLanAccelSuccessFallbackAndOver8MBError() async throws {
        let suite = "test.xdev2.lan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            var lanTicketHeader: String?
            var relayUploadCount = 0
        }
        let recorder = Recorder()

        let cloudClient = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path == "/v2/devices/mac-1/lan-ticket" {
                let json = """
                {
                  "ticketId": "lan_t1",
                  "secret": "sec_abc",
                  "expiresAtMs": 9999999999000,
                  "lanAccel": {
                    "enabled": true,
                    "addresses": ["192.168.1.24"],
                    "port": 47823,
                    "spkiFingerprint": "mac-spki"
                  }
                }
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/relay/items" && request.httpMethod == "POST" {
                recorder.relayUploadCount += 1
                let json = """
                {
                  "id": "rly-fallback-1",
                  "kind": "file",
                  "sourceDeviceId": "ios-self",
                  "sourceDeviceName": "iPhone",
                  "sourcePlatform": "ios",
                  "targetDeviceId": "mac-1",
                  "mimeType": "application/pdf",
                  "filename": "small.pdf",
                  "byteSize": 100,
                  "createdAtMs": 1,
                  "expiresAtMs": 9999999999000
                }
                """
                return (200, Data(json.utf8))
            }
            return (404, Data())
        }

        let store = makeStore(defaults: defaults)
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: cloudClient
        )
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mac-1", deviceName: "MacBook Pro", platform: "macos",
                protocol: "device-tool/1", appVersion: "2.9.0", tools: ["mac_run_task", "screen.snapshot"],
                consent: ["screen.snapshot": true], live: true, updatedAtMs: 100,
                lanAccel: CrossDeviceLanAccelInfo(enabled: true, addresses: ["192.168.1.24"], port: 47823, spkiFingerprint: "mac-spki")
            )
        ]

        // 1) LAN fast-path succeeds and sends `X-Amber-Lan-Ticket: <ticketId>.<secret>`
        let okAccel = IOSCrossDeviceLanAccelerator(rawTransport: { request in
            recorder.lanTicketHeader = request.value(forHTTPHeaderField: "X-Amber-Lan-Ticket")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let lanOutcome = try await store.sendFileWithLanFallback(
            deviceId: "mac-1",
            data: Data(repeating: 0x01, count: 1024),
            filename: "deck.pdf",
            mimeType: "application/pdf",
            accelerator: okAccel
        )
        XCTAssertTrue(lanOutcome.usedLanAccel)
        XCTAssertEqual(recorder.lanTicketHeader, "lan_t1.sec_abc")

        // 2) Unreachable LAN + file ≤ 8 MiB falls back silently to Cloud relay
        let failingAccel = IOSCrossDeviceLanAccelerator(rawTransport: { _ in throw URLError(.timedOut) })
        let fallbackOutcome = try await store.sendFileWithLanFallback(
            deviceId: "mac-1",
            data: Data(repeating: 0x02, count: 100),
            filename: "small.pdf",
            mimeType: "application/pdf",
            accelerator: failingAccel
        )
        XCTAssertFalse(fallbackOutcome.usedLanAccel)
        XCTAssertEqual(fallbackOutcome.relayId, "rly-fallback-1")
        XCTAssertEqual(recorder.relayUploadCount, 1)

        // 3) Unreachable LAN + file > 8 MiB returns plain Chinese retry guidance
        let bigData = Data(repeating: 0x03, count: (8 * 1024 * 1024) + 128)
        do {
            _ = try await store.sendFileWithLanFallback(
                deviceId: "mac-1",
                data: bigData,
                filename: "video.mov",
                mimeType: "video/quicktime",
                accelerator: failingAccel
            )
            XCTFail("Expected fileTooLargeForCloud error")
        } catch let error as CrossDeviceLanAccelError {
            XCTAssertEqual(error, .fileTooLargeForCloud)
            XCTAssertEqual(error.localizedDescription, "文件超过 8 MB，请在与 Mac 处于同一局域网时重试")
        }

        // 4) Cloud-routed Mac target becomes available even without legacy direct macSlot
        XCTAssertTrue(store.shouldRouteMacThroughCloud)
        XCTAssertTrue(store.hasEffectiveMacTarget)
    }

    // MARK: - 4. §4 Orchestration Card & Local Agent Sequential In-Place Updates

    func testOrchestrationCardInPlaceUpdatesAndPersistence() async throws {
        IOSCrossDeviceOrchestrationTracker.shared.reset()
        defer { IOSCrossDeviceOrchestrationTracker.shared.reset() }

        let client = makeStubClient { request in
            if request.url?.path == "/v2/devices/mac-1/calls" {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let tool = body?["tool"] as? String ?? ""
                if tool == "step_one" {
                    return (200, Data(#"{"callId":"c1","status":"completed","result":{"summary":"已拍照","relayId":"rly_photo"},"error":null}"#.utf8))
                }
                return (200, Data(#"{"callId":"c2","status":"completed","result":{"summary":"已整理 3 条重点"},"error":null}"#.utf8))
            }
            return (404, Data())
        }

        var emitted: [CrossDeviceCard] = []
        let step1Args = """
        {
          "deviceId": "mac-1",
          "tool": "step_one",
          "arguments": {},
          "orchestrationTaskId": "orch-99",
          "orchestrationTitle": "拍合同并整理重点",
          "stepId": "s1",
          "stepTitle": "获取合同照片",
          "plannedSteps": [
            {"stepId": "s1", "title": "获取合同照片", "targetDeviceName": "iPhone", "tool": "step_one"},
            {"stepId": "s2", "title": "Mac 整理重点", "targetDeviceName": "Mac", "tool": "step_two"}
          ]
        }
        """
        _ = await IOSRelayToolService.execute(
            name: "device_call",
            arguments: step1Args,
            conversationId: "conv-orch",
            clientProvider: { client },
            cardInserter: { card, _ in emitted.append(card); return true }
        )

        let step2Args = """
        {
          "deviceId": "mac-1",
          "tool": "step_two",
          "arguments": {"inputRelayIds": ["rly_photo"]},
          "orchestrationTaskId": "orch-99",
          "stepId": "s2",
          "stepTitle": "Mac 整理重点",
          "isFinalStep": true,
          "finalSummary": "合同重点已全部整理完毕"
        }
        """
        _ = await IOSRelayToolService.execute(
            name: "device_call",
            arguments: step2Args,
            conversationId: "conv-orch",
            clientProvider: { client },
            cardInserter: { card, _ in emitted.append(card); return true }
        )

        XCTAssertEqual(emitted.count, 4)
        XCTAssertEqual(Set(emitted.map(\.cardId)), ["orch:orch-99"], "All updates must target the same cardId in place")
        let finalCard = try XCTUnwrap(emitted.last)
        XCTAssertEqual(finalCard.kind, .orchestration)
        XCTAssertEqual(finalCard.status, .done)
        XCTAssertEqual(finalCard.payload.steps?.map(\.status), ["done", "done"])
        XCTAssertEqual(finalCard.payload.finalResult?.summary, "合同重点已全部整理完毕")
        XCTAssertTrue(finalCard.agentReadableText().contains("拍合同并整理重点"))
        XCTAssertTrue(finalCard.agentReadableText().contains("合同重点已全部整理完毕"))
    }

    // MARK: - 5. D-lite: `toolSpecs` in `device_call` Description & iOS Capabilities Payload

    func testDLiteEmbedsOnlineDeviceToolSpecsIntoDeviceCallDescription() throws {
        let suite = "test.xdev2.dlite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1) iOS capabilities payload publishes compact `toolSpecs` (≤ 16 KiB)
        let consent = IOSDeviceToolConsentStore(defaults: defaults)
        let executor = IOSDeviceToolExecutor(consentStore: consent)
        let payload = executor.buildCapabilitiesPayload(appVersion: "2.9.0")
        XCTAssertFalse(payload.toolSpecs?.isEmpty ?? true)
        let encodedPayload = try JSONEncoder().encode(payload)
        XCTAssertLessThan(encodedPayload.count, 16 * 1024)

        // 2) `device_call` description embeds online devices' toolSpecs and omits offline devices
        let onlineMac = IOSPairedDeviceCapabilitiesSnapshot(
            deviceId: "mac-1",
            deviceName: "Mac Studio",
            platform: "macos",
            protocol: "device-tool/1",
            appVersion: "2.9.0",
            tools: ["mac_run_task", "custom_ocr"],
            consent: [:],
            live: true,
            updatedAtMs: 100,
            toolSpecs: [
                CrossDeviceToolSpec(
                    name: "custom_ocr",
                    description: "识别指定文件里的文字内容",
                    parameters: .object(["type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])])])
                )
            ]
        )
        let offlineAndroid = IOSPairedDeviceCapabilitiesSnapshot(
            deviceId: "and-off",
            deviceName: "Offline Phone",
            platform: "android",
            protocol: "device-tool/1",
            appVersion: "2.9.0",
            tools: ["hidden_tool"],
            consent: [:],
            live: false,
            updatedAtMs: 50,
            toolSpecs: [CrossDeviceToolSpec(name: "hidden_tool", description: "不应暴露")]
        )
        let decl = IOSRelayToolCatalog.deviceCallDeclaration(onlineDevices: [onlineMac, offlineAndroid])
        XCTAssertTrue(decl.description_.contains("Mac Studio"))
        XCTAssertTrue(decl.description_.contains("custom_ocr"))
        XCTAssertTrue(decl.description_.contains("识别指定文件里的文字内容"))
        XCTAssertFalse(decl.description_.contains("hidden_tool"))
    }

    // MARK: - 6. F-lite: `device_screen_record` & Video / Poster Fallback Screen Cards

    func testPendingFinalOrchestrationStepStaysRunningAndSettlesAfterRestart() async throws {
        let tracker = IOSCrossDeviceOrchestrationTracker.shared
        tracker.reset()
        defer { tracker.reset() }
        let suite = "test.xdev2.orchestration.pending.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = makeStubClient { _ in
            (200, Data(#"{"callId":"orch-call","status":"pending","result":null,"error":null}"#.utf8))
        }
        let pairing = MacGatewayConnection(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 443, fingerprint: "fp", deviceId: "ios")
        let before = makeStore(defaults: defaults)
        before.configureForTesting(connection: pairing, client: client)
        var cards: [CrossDeviceCard] = []
        before.activeCrossDeviceCardInserter = { card, _ in cards.append(card); return true }

        _ = await IOSRelayToolService.execute(
            name: "device_call",
            arguments: #"{"deviceId":"mac","tool":"device_status","arguments":{},"orchestrationTaskId":"task","stepId":"s1","isFinalStep":true}"#,
            conversationId: "original",
            store: before
        )
        XCTAssertEqual(cards.map(\.status), [.running])
        XCTAssertEqual(cards.last?.payload.steps?.first?.status, "running")

        tracker.reset()
        let after = makeStore(defaults: defaults)
        after.configureForTesting(connection: pairing, client: client)
        after.activeCrossDeviceCardInserter = { card, destination in
            XCTAssertEqual(destination, "original")
            cards.append(card)
            return true
        }
        let settled = await after.writeBackCrossDeviceCall(
            .init(callId: "orch-call", status: "completed", result: .object(["summary": .string("已完成")])), now: 1000
        )
        XCTAssertTrue(settled)
        XCTAssertEqual(cards.map(\.status), [.running, .done])
        XCTAssertEqual(cards.first?.cardId, cards.last?.cardId)
        XCTAssertEqual(cards.last?.payload.steps?.first?.status, "done")
    }

    func testMacTerminalReceiptProjectsInlineAndRelayAttachments() throws {
        let bytes = Data("完整文件内容".utf8)
        let payload: CrossDeviceJSONValue = .object([
            "summary": .string("已整理"),
            "detailText": .string("完整任务结论"),
            "relayId": .string("large-result"),
            "attachments": .array([
                .object(["name": .string("summary.txt"), "mimeType": .string("text/plain"), "dataBase64": .string(bytes.base64EncodedString())]),
                .object(["name": .string("report.pdf"), "mimeType": .string("application/pdf"), "relayId": .string("large-result"), "sizeBytes": .int(81920)])
            ])
        ])
        let owner = CrossDevicePendingCall(conversationId: "original", deviceId: "mac1", deviceName: "Mac", tool: "mac_run_task")
        let card = owner.card(for: .init(callId: "mac-call", status: "completed", result: payload), now: 1000)
        let attachments = try XCTUnwrap(card.payload.attachments)
        XCTAssertEqual(card.status, .done)
        XCTAssertEqual(card.payload.summary, "已整理")
        XCTAssertEqual(card.payload.detailText, "完整任务结论")
        XCTAssertEqual(attachments.map(\.name), ["summary.txt", "report.pdf"])
        let localPath = try XCTUnwrap(attachments.first?.localPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: localPath)), bytes)
        XCTAssertEqual(attachments.last?.relayId, "large-result")
        XCTAssertEqual(attachments.last?.sizeBytes, 81_920)
    }

    func testPendingRecordingReturnsToOriginalConversationAfterStoreRecreation() async throws {
        let suite = "test.xdev2.recording.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let videoBytes = Data("recorded video".utf8)
        let posterBytes = Data("recorded poster".utf8)
        let client = makeStubClient { request in
            switch request.url?.path {
            case "/v2/devices/mac1/calls":
                XCTAssertEqual(request.httpMethod, "POST")
                return (200, Data(#"{"callId":"record1","status":"pending","result":null,"error":null}"#.utf8))
            case "/v2/relay/items/video1", "/v2/relay/items/poster1":
                let isVideo = request.url?.lastPathComponent == "video1"
                let bytes = isVideo ? videoBytes : posterBytes
                let mimeType = isVideo ? "video/mp4" : "image/jpeg"
                let id = isVideo ? "video1" : "poster1"
                let json = """
                {"id":"\(id)","kind":"file","sourceDeviceId":"mac1","sourceDeviceName":"Mac",
                 "sourcePlatform":"macos","mimeType":"\(mimeType)","byteSize":\(bytes.count),
                 "createdAtMs":1000,"expiresAtMs":9999999999000,"dataBase64":"\(bytes.base64EncodedString())"}
                """
                return (200, Data(json.utf8))
            default:
                return (404, Data())
            }
        }
        let pairing = MacGatewayConnection(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 443, fingerprint: "fp", deviceId: "ios-self")
        let before = makeStore(defaults: defaults)
        before.configureForTesting(connection: pairing, client: client)
        let response = await IOSRelayToolService.execute(
            name: "device_screen_record",
            arguments: #"{"deviceId":"mac1","seconds":7}"#,
            conversationId: "original",
            store: before
        )
        let pending = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        XCTAssertEqual(pending["status"] as? String, "pending")
        XCTAssertEqual(CrossDevicePendingCall.load(from: defaults, deviceId: "ios-self")["record1"]?.conversationId, "original")

        let after = makeStore(defaults: defaults)
        after.configureForTesting(connection: pairing, client: client)
        var saved: [(CrossDeviceCard, String?)] = []
        after.activeCrossDeviceCardInserter = { card, id in saved.append((card, id)); return true }
        let envelope = CrossDeviceEventEnvelope(
            eventSeq: 101, eventId: "device_call_completed:record1", type: "device_call.completed",
            occurredAtMs: 1001, conversationId: "original",
            payloadData: Data(#"{"callId":"record1","status":"completed","result":{"relayId":"video1","posterRef":"poster1","durationMs":7000,"sizeBytes":14}}"#.utf8)
        )
        await after.handleCrossDeviceStreamEvent(envelope)
        await after.handleCrossDeviceStreamEvent(envelope)

        XCTAssertEqual(saved.count, 1)
        let (card, destination) = try XCTUnwrap(saved.first)
        XCTAssertEqual(destination, "original")
        XCTAssertEqual(card.kind, .screen)
        XCTAssertEqual(card.payload.durationMs, 7000)
        let localPath = try XCTUnwrap(card.payload.videoRef)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: localPath)), videoBytes)
        XCTAssertNil(CrossDevicePendingCall.load(from: defaults, deviceId: "ios-self")["record1"])
    }

    func testFLiteScreenRecordApprovalToolExecutionAndPosterFallback() async throws {
        // 1) Mandatory single-use approval gate
        let decl = IOSRelayToolCatalog.deviceScreenRecordDeclaration
        XCTAssertEqual(decl.name, "device_screen_record")
        XCTAssertTrue(decl.needsApproval)
        XCTAssertFalse(decl.allowsAutoApproval)
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("device_screen_record", arguments: #"{"deviceId":"mac-1","seconds":5}"#))
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("device_call", arguments: #"{"deviceId":"mac-1","tool":"screen.record","arguments":{}}"#))

        // 2) Empty deviceId on iOS returns friendly unsupported error (iOS is not a recording executor)
        let localReject = await IOSRelayToolService.execute(
            name: "device_screen_record",
            arguments: #"{"seconds":5}"#
        )
        XCTAssertTrue(localReject.contains("screen_record_unsupported"))

        // 3) Remote recording clamps seconds (1..30), downloads video & poster, inserts video card without base64 in tool output
        final class Recorder: @unchecked Sendable {
            var sentSeconds: Int?
        }
        let recorder = Recorder()
        let fakeVideo = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]) // minimal ftyp header bytes
        let fakePoster = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            if path == "/v2/devices/mac-1/calls" {
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let args = body?["arguments"] as? [String: Any]
                recorder.sentSeconds = args?["seconds"] as? Int
                let json = """
                {
                  "callId": "rec-call-1",
                  "status": "completed",
                  "result": {
                    "relayId": "rly-vid-1",
                    "posterRef": "rly-poster-1",
                    "durationMs": 30000,
                    "sizeBytes": \(fakeVideo.count)
                  },
                  "error": null
                }
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/relay/items/rly-vid-1" {
                let json = """
                {
                  "id": "rly-vid-1", "kind": "file", "sourceDeviceId": "mac-1", "sourceDeviceName": "Mac",
                  "sourcePlatform": "macos", "mimeType": "video/mp4", "filename": "clip.mp4",
                  "byteSize": \(fakeVideo.count), "createdAtMs": 1, "expiresAtMs": 9999999999000,
                  "dataBase64": "\(fakeVideo.base64EncodedString())"
                }
                """
                return (200, Data(json.utf8))
            }
            if path == "/v2/relay/items/rly-poster-1" {
                let json = """
                {
                  "id": "rly-poster-1", "kind": "image", "sourceDeviceId": "mac-1", "sourceDeviceName": "Mac",
                  "sourcePlatform": "macos", "mimeType": "image/jpeg", "filename": "poster.jpg",
                  "byteSize": \(fakePoster.count), "createdAtMs": 1, "expiresAtMs": 9999999999000,
                  "dataBase64": "\(fakePoster.base64EncodedString())"
                }
                """
                return (200, Data(json.utf8))
            }
            return (404, Data())
        }

        var cards: [CrossDeviceCard] = []
        let out = await IOSRelayToolService.execute(
            name: "device_screen_record",
            arguments: #"{"deviceId":"mac-1","seconds":99}"#,
            conversationId: "conv-1",
            clientProvider: { client },
            cardInserter: { card, _ in cards.append(card); return true }
        )
        XCTAssertEqual(recorder.sentSeconds, 30, "seconds must clamp to 1..30")
        XCTAssertFalse(out.contains("dataBase64"))
        let outObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        XCTAssertEqual(outObj["relayId"] as? String, "rly-vid-1")
        XCTAssertEqual(outObj["durationMs"] as? Int, 30_000)

        let videoCard = try XCTUnwrap(cards.first)
        XCTAssertEqual(videoCard.kind, .screen)
        XCTAssertEqual(videoCard.payload.durationMs, 30_000)
        let savedVideoPath = try XCTUnwrap(videoCard.payload.videoRef)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedVideoPath))
        let savedPosterPath = try XCTUnwrap(videoCard.payload.posterRef)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPosterPath))

        // 4) Poster-only fallback card (no videoRef, no imageRef -> keeps posterRef)
        let posterOnlyJSON = """
        {
          "kind": "screen",
          "cardId": "scr-poster-only",
          "sourceDeviceId": "and-1",
          "sourceDeviceName": "Android",
          "title": "Android 录屏首帧",
          "status": "done",
          "createdAt": 1765000000000,
          "payload": {
            "posterRef": "\(savedPosterPath)",
            "durationMs": 8000
          }
        }
        """
        let decodedPosterOnly = try XCTUnwrap(CrossDeviceCard.decode(fromJSONString: posterOnlyJSON))
        XCTAssertNil(decodedPosterOnly.payload.videoRef)
        XCTAssertNil(decodedPosterOnly.payload.imageRef)
        XCTAssertEqual(decodedPosterOnly.payload.posterRef, savedPosterPath)
        XCTAssertTrue(decodedPosterOnly.agentReadableText().contains(savedPosterPath))
    }

    func testCrossDeviceApprovalsBannerSuppressesInlineTimelineDuplicates() {
        let inlineScreenApproval = IOSPendingApprovalItem(
            id: "apr-screen-10s",
            kind: "tool_approval",
            toolCallId: "tc-1",
            toolName: "device_screen_record",
            detail: "录制 10 秒屏幕画面",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )
        let otherConversationApproval = IOSPendingApprovalItem(
            id: "apr-other-conv",
            kind: "tool_approval",
            toolCallId: "tc-2",
            toolName: "shell_exec",
            detail: "git status",
            highRisk: false,
            riskLevel: "L2",
            requiresLocalApproval: false,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_100,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )
        let askUserItem = IOSPendingApprovalItem(
            id: "apr-ask-1",
            kind: "ask_user",
            toolCallId: "",
            toolName: "ask_user",
            detail: "要继续吗？",
            highRisk: false,
            riskLevel: "L1",
            requiresLocalApproval: false,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_200,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        let visible = IOSCrossDeviceApprovalsBanner.visibleItems(
            allPending: [inlineScreenApproval, otherConversationApproval, askUserItem],
            suppressedRequestIds: ["apr-screen-10s", "apr-ask-1"]
        )
        XCTAssertEqual(visible.map(\.id), ["apr-other-conv", "apr-ask-1"])

        var macApproval = inlineScreenApproval
        macApproval.endpointRole = .mac
        let ambiguous = IOSCrossDeviceApprovalsBanner.visibleItems(
            allPending: [inlineScreenApproval, macApproval], suppressedRequestIds: [inlineScreenApproval.id]
        )
        XCTAssertEqual(ambiguous.map(\.sourceKey), [inlineScreenApproval.sourceKey, macApproval.sourceKey])
    }

    func testBiometricApprovalRecoversFromTransientInactiveOverlayAndUpdatesCardStatus() async throws {
        let suite = "test.xdev2.biometric.inactive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            var resolveCount = 0
            var lastHeaders: [String: String] = [:]
            var status = "approved"
        }
        let recorder = Recorder()
        let client = makeStubClient { req in
            if req.url?.path == "/v2/approvals/apr-screen-rec/resolve" {
                recorder.resolveCount += 1
                recorder.lastHeaders = req.allHTTPHeaderFields ?? [:]
                return (200, Data(#"{"resolved":true,"id":"apr-screen-rec","status":"\#(recorder.status)"}"#.utf8))
            }
            return (404, Data())
        }

        let item = IOSPendingApprovalItem(
            id: "apr-screen-rec",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-rec",
            toolName: "device_screen_record",
            detail: "录制 10 秒屏幕画面",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        // Simulate real iOS Face ID overlay: active before prompt -> .inactive for 3 checks right after evaluatePolicy -> .active.
        final class ForegroundPhase {
            var callsAfterBiometric = 0
            var biometricCompleted = false
            var inBackground = false
        }
        let phase = ForegroundPhase()
        struct PhaseBiometric: MacGatewayBiometricAuthenticating {
            let onAuth: @MainActor @Sendable () -> Void
            func verifyForegroundApproval(reason: String) async -> Bool {
                await onAuth()
                return true
            }
        }
        let store = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: PhaseBiometric {
                phase.biometricCompleted = true
            },
            isApplicationForeground: {
                guard phase.biometricCompleted else { return true }
                phase.callsAfterBiometric += 1
                return phase.callsAfterBiometric >= 3
            },
            isApplicationInBackground: { phase.inBackground },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        var cardStatusUpdates: [(String, CrossDeviceCard.Status, String?)] = []
        store.activeCrossDeviceCardStatusUpdater = { cardId, status, convId in
            cardStatusUpdates.append((cardId, status, convId))
        }
        store.pendingCrossDeviceApprovals = [item]

        let approved = await store.resolveCrossDeviceApproval(
            item: item, decision: "approve", targetConversationId: "original-local-conversation"
        )
        XCTAssertTrue(approved, "Transient .inactive after Face ID must wait briefly for .active and submit")
        XCTAssertEqual(recorder.resolveCount, 1)
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Trusted-Foreground"], "true")
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Biometric-Verified"], "true")
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertEqual(cardStatusUpdates.count, 1)
        XCTAssertEqual(cardStatusUpdates.first?.0, "approval:apr-screen-rec")
        XCTAssertEqual(cardStatusUpdates.first?.1, .done)
        XCTAssertEqual(cardStatusUpdates.first?.2, "original-local-conversation")

        // Real backgrounding after Face ID must still be rejected immediately without network request.
        phase.biometricCompleted = false
        phase.callsAfterBiometric = 0
        phase.inBackground = false
        let bgStore = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: PhaseBiometric {
                phase.biometricCompleted = true
                phase.inBackground = true
            },
            isApplicationForeground: { !phase.biometricCompleted },
            isApplicationInBackground: { phase.inBackground },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        bgStore.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        bgStore.pendingCrossDeviceApprovals = [item]
        let bgApproved = await bgStore.resolveCrossDeviceApproval(item: item, decision: "approve")
        XCTAssertFalse(bgApproved)
        XCTAssertEqual(recorder.resolveCount, 1, "Backgrounded post-biometric state must never hit server")

        // A successful HTTP reply can be an acknowledgement of an earlier decision.
        phase.biometricCompleted = false
        phase.callsAfterBiometric = 0
        phase.inBackground = false
        recorder.status = "already_resolved"
        store.pendingCrossDeviceApprovals = [item]
        let replayed = await store.resolveCrossDeviceApproval(item: item, decision: "approve")
        XCTAssertFalse(replayed)
        XCTAssertEqual(recorder.resolveCount, 2)
        XCTAssertEqual(cardStatusUpdates.count, 1, "A replay must not invent a card outcome")
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
    }

    func testPendingCallWritebackFilteringDeviceWakeLabelAndFailedErrorReason() {
        // 1. Only explicit async writeback tools or orchestrated calls register pending writeback cards.
        XCTAssertFalse(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "device_wake", orchestration: nil))
        XCTAssertFalse(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "android_virtual_screen_run", orchestration: nil))
        XCTAssertFalse(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "device_status", orchestration: nil))
        XCTAssertTrue(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "mac_run_task", orchestration: nil))
        XCTAssertTrue(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "screen.record", orchestration: nil))
        let orchCard = CrossDeviceCard(
            kind: .orchestration,
            cardId: "orch:1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "Mac",
            title: "编排任务",
            status: .running,
            createdAt: 100,
            payload: CrossDeviceCardPayload(taskId: "task-1")
        )
        let orch = CrossDevicePendingCall.Orchestration(card: orchCard, stepId: "step-1", isFinalStep: true, finalSummary: nil)
        XCTAssertTrue(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: "device_wake", orchestration: orch))

        // 2. Human label for `device_wake`
        XCTAssertEqual(CrossDeviceCapabilityDisplay.humanLabel(for: "device_wake"), "远程唤醒")

        // 3. Failed receipt preserves real error message instead of generic fallback
        let pending = CrossDevicePendingCall(
            conversationId: "conv-1",
            deviceId: "oppo-1",
            deviceName: "OPPO Find X9 Ultra",
            tool: "device_wake"
        )
        let failedReceiptWithError = CrossDeviceInboxCallReceipt(
            callId: "call-1",
            targetDeviceId: "oppo-1",
            targetDeviceName: "OPPO Find X9 Ultra",
            tool: "device_wake",
            status: "failed",
            summary: nil,
            error: CrossDeviceCallError(code: "rate_limited", message: "已达到每分钟 6 次调用上限"),
            result: nil,
            createdAtMs: 1_000
        )
        let cardFromError = pending.card(for: failedReceiptWithError, now: 2_000)
        XCTAssertEqual(cardFromError.title, "远程唤醒")
        XCTAssertEqual(cardFromError.status, CrossDeviceCard.Status.failed)
        XCTAssertEqual(cardFromError.payload.summary, "已达到每分钟 6 次调用上限")

        let failedReceiptWithSummary = CrossDeviceInboxCallReceipt(
            callId: "call-2",
            targetDeviceId: "oppo-1",
            targetDeviceName: "OPPO Find X9 Ultra",
            tool: "device_wake",
            status: "failed",
            summary: "目标设备未授予锁屏唤醒权限",
            error: nil,
            result: nil,
            createdAtMs: 1_000
        )
        let cardFromSummary = pending.card(for: failedReceiptWithSummary, now: 2_000)
        XCTAssertEqual(cardFromSummary.payload.summary, "目标设备未授予锁屏唤醒权限")
    }

    func testBiometricApprovalSurvivesInactiveWindowExceedingOnePointFiveSecondsAndWakesOnDidBecomeActive() async throws {
        let suite = "test.xdev2.biometric.slow-inactive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            var resolveCount = 0
            var lastHeaders: [String: String] = [:]
        }
        let recorder = Recorder()
        let client = makeStubClient { req in
            if req.url?.path == "/v2/approvals/apr-slow-active/resolve" {
                recorder.resolveCount += 1
                recorder.lastHeaders = req.allHTTPHeaderFields ?? [:]
                return (200, Data(#"{"resolved":true,"id":"apr-slow-active","status":"approved"}"#.utf8))
            }
            return (404, Data())
        }

        let item = IOSPendingApprovalItem(
            id: "apr-slow-active",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-slow",
            toolName: "search_web",
            detail: "查清秋乐游原主线",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "oppo-1",
            sourcePlatform: "android",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        var isForeground = true
        let isBackground = false
        struct DelayedRestoreBiometric: MacGatewayBiometricAuthenticating {
            let onEnterInactive: @MainActor @Sendable () -> Void
            let scheduleRestore: @MainActor @Sendable () -> Void
            func verifyForegroundApproval(reason: String) async -> Bool {
                await onEnterInactive()
                await scheduleRestore()
                return true
            }
        }
        var restoreTask: Task<Void, Never>?
        defer { restoreTask?.cancel() }
        let store = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: DelayedRestoreBiometric(
                onEnterInactive: { isForeground = false },
                scheduleRestore: {
                    restoreTask = Task { @MainActor in
                        // Exceeds the previous 1.5s timeout to prove Face ID dismissal > 1.5s succeeds.
                        try? await Task.sleep(nanoseconds: 1_700_000_000)
                        isForeground = true
                        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                    }
                }
            ),
            isApplicationForeground: { isForeground },
            isApplicationInBackground: { isBackground },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pendingCrossDeviceApprovals = [item]

        let result = await store.resolveCrossDeviceApprovalDetailed(item: item, decision: "approve")
        XCTAssertTrue(result.resolved, "Inactive dismissal lasting >1.5s before returning active must succeed")
        XCTAssertNil(result.errorMessage)
        XCTAssertNil(store.crossDeviceApprovalError(for: item))
        XCTAssertEqual(recorder.resolveCount, 1)
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Trusted-Foreground"], "true")
        XCTAssertEqual(recorder.lastHeaders["X-Amber-Biometric-Verified"], "true")
    }

    func testBiometricApprovalRejectsRealBackgroundImmediatelyWithoutWaiting() async throws {
        let suite = "test.xdev2.biometric.bg-reject.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            var resolveCount = 0
            var biometricCalls = 0
        }
        let recorder = Recorder()
        let client = makeStubClient { req in
            if req.url?.path == "/v2/approvals/apr-bg-check/resolve" {
                recorder.resolveCount += 1
                return (200, Data(#"{"resolved":true,"id":"apr-bg-check","status":"approved"}"#.utf8))
            }
            return (404, Data())
        }

        let item = IOSPendingApprovalItem(
            id: "apr-bg-check",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-bg",
            toolName: "device_screen_record",
            detail: "录制屏幕",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "mac-1",
            sourcePlatform: "macos",
            createdAtMs: 1_765_000_000_000,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        var isForeground = false
        var isBackground = true
        var resumeImmediately = false
        var backgroundTransitionTask: Task<Void, Never>?
        defer { backgroundTransitionTask?.cancel() }

        struct BackgroundingBiometric: MacGatewayBiometricAuthenticating {
            let onPrompt: @MainActor @Sendable () -> Void
            func verifyForegroundApproval(reason: String) async -> Bool {
                await onPrompt()
                return true
            }
        }
        let store = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: BackgroundingBiometric {
                recorder.biometricCalls += 1
                isForeground = false
                backgroundTransitionTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    isBackground = true
                    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                    if resumeImmediately {
                        isBackground = false
                        isForeground = true
                        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                    }
                }
            },
            isApplicationForeground: { isForeground },
            isApplicationInBackground: { isBackground },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pendingCrossDeviceApprovals = [item]

        // 1) Already in background -> rejected immediately without biometric prompt.
        let preBgStart = DispatchTime.now().uptimeNanoseconds
        let preBgResult = await store.resolveCrossDeviceApprovalDetailed(item: item, decision: "approve")
        let preBgElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- preBgStart) / 1_000_000
        XCTAssertFalse(preBgResult.resolved)
        XCTAssertEqual(recorder.biometricCalls, 0)
        XCTAssertEqual(recorder.resolveCount, 0)
        XCTAssertLessThan(preBgElapsedMs, 500)

        // 2) Started in foreground, then entered background while inactive after Face ID -> rejected immediately.
        isForeground = true
        isBackground = false
        let postBgStart = DispatchTime.now().uptimeNanoseconds
        let postBgResult = await store.resolveCrossDeviceApprovalDetailed(item: item, decision: "approve")
        let postBgElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- postBgStart) / 1_000_000
        XCTAssertFalse(postBgResult.resolved)
        XCTAssertEqual(postBgResult.errorMessage, "请回到 App 前台重新验证")
        XCTAssertEqual(store.crossDeviceApprovalError(for: item), "请回到 App 前台重新验证")
        XCTAssertEqual(recorder.biometricCalls, 1)
        XCTAssertEqual(recorder.resolveCount, 0)
        XCTAssertLessThan(postBgElapsedMs, 1_000, "Must abort immediately on real background instead of waiting full timeout")

        // A rapid return before the waiter resumes must not revalidate the previous prompt.
        isForeground = true
        isBackground = false
        resumeImmediately = true
        let bounced = await store.resolveCrossDeviceApprovalDetailed(item: item, decision: "approve")
        XCTAssertFalse(bounced.resolved)
        XCTAssertEqual(recorder.resolveCount, 0)
    }

    func testCancelledMacApprovalLeavesQueueWhileCloudPromptIsStillOpen() async throws {
        let suite = "test.xdev2.biometric.cancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = makeStore(defaults: defaults)
        let mac = cloud.slot(for: .mac)
        XCTAssertTrue(mac.biometricApprovalGate === cloud.biometricApprovalGate)
        var cancelledResult: MacGatewayStore.BiometricForegroundVerificationOutcome?
        await cloud.biometricApprovalGate.withExclusiveAccess {
            let queued = Task { @MainActor in
                cancelledResult = await mac.performSerializedBiometricForegroundVerification(
                    reason: "Mac", allowBiometricPrompt: true
                )
            }
            await Task.yield()
            queued.cancel()
            for _ in 0..<30 where cancelledResult == nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(cancelledResult, .preconditionFailed)
        }
        let next = await cloud.performSerializedBiometricForegroundVerification(reason: "Cloud", allowBiometricPrompt: true)
        XCTAssertEqual(next, .verified)
        XCTAssertFalse(cloud.biometricApprovalGate.isActive)
    }

    func testConcurrentHighRiskApprovalsSerializeBiometricAndDoNotFalseFailForeground() async throws {
        let suite = "test.xdev2.biometric.concurrent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var resolvedIds: [String] = []
            var headersById: [String: [String: String]] = [:]

            func record(id: String, headers: [String: String]) {
                lock.lock()
                defer { lock.unlock() }
                resolvedIds.append(id)
                headersById[id] = headers
            }
        }
        let recorder = Recorder()
        let client = makeStubClient { req in
            let path = req.url?.path ?? ""
            if path == "/v2/approvals/apr-card-a/resolve" {
                recorder.record(id: "apr-card-a", headers: req.allHTTPHeaderFields ?? [:])
                return (200, Data(#"{"resolved":true,"id":"apr-card-a","status":"approved"}"#.utf8))
            }
            if path == "/v2/approvals/apr-card-b/resolve" {
                recorder.record(id: "apr-card-b", headers: req.allHTTPHeaderFields ?? [:])
                return (200, Data(#"{"resolved":true,"id":"apr-card-b","status":"approved"}"#.utf8))
            }
            return (404, Data())
        }

        let itemA = IOSPendingApprovalItem(
            id: "apr-card-a",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-a",
            toolName: "device_screen_record",
            detail: "查清秋乐游原主线",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "oppo-1",
            sourcePlatform: "android",
            createdAtMs: 1_765_000_000_100,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )
        let itemB = IOSPendingApprovalItem(
            id: "apr-card-b",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-b",
            toolName: "device_screen_record",
            detail: "查12月4日更新",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "oppo-1",
            sourcePlatform: "android",
            createdAtMs: 1_765_000_000_200,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        @MainActor
        final class SerializedFaceIDSimulator: MacGatewayBiometricAuthenticating {
            var isForeground = true
            var activePrompts = 0
            var maxConcurrentPrompts = 0
            var totalPrompts = 0
            var reasons: [String] = []
            var onFirstPromptStarted: (() -> Void)?

            func verifyForegroundApproval(reason: String) async -> Bool {
                reasons.append(reason)
                activePrompts += 1
                totalPrompts += 1
                maxConcurrentPrompts = max(maxConcurrentPrompts, activePrompts)
                isForeground = false
                if totalPrompts == 1 {
                    onFirstPromptStarted?()
                }
                // Simulate Face ID sheet remaining visible for 120ms, then staying transiently
                // `.inactive` for another 80ms after evaluatePolicy resolves.
                try? await Task.sleep(nanoseconds: 120_000_000)
                activePrompts -= 1
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard let self, self.activePrompts == 0 else { return }
                    self.isForeground = true
                    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                }
                return true
            }
        }

        let faceID = SerializedFaceIDSimulator()
        let store = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: faceID,
            isApplicationForeground: { faceID.isForeground },
            isApplicationInBackground: { false },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pendingCrossDeviceApprovals = [itemA, itemB]

        // Start Card B while Card A's Face ID overlay is actively holding the app `.inactive`.
        var taskB: Task<CrossDeviceApprovalResolutionResult, Never>?
        faceID.onFirstPromptStarted = {
            taskB = Task { @MainActor in
                await store.resolveCrossDeviceApprovalDetailed(item: itemB, decision: "approve")
            }
        }

        let resultA = await store.resolveCrossDeviceApprovalDetailed(item: itemA, decision: "approve")
        let awaitedTaskB = try XCTUnwrap(taskB)
        let resultB = await awaitedTaskB.value

        XCTAssertTrue(resultA.resolved, "Card A must not fail with false foreground error: \(resultA.errorMessage ?? "")")
        XCTAssertTrue(resultB.resolved, "Card B queued during Card A Face ID must succeed: \(resultB.errorMessage ?? "")")
        XCTAssertNil(resultA.errorMessage)
        XCTAssertNil(resultB.errorMessage)
        XCTAssertEqual(faceID.maxConcurrentPrompts, 1, "Biometric prompts must never overlap concurrently")
        XCTAssertEqual(faceID.totalPrompts, 2)
        for (reason, item) in zip(faceID.reasons, [itemA, itemB]) {
            XCTAssertTrue(reason.contains("oppo-1"))
            XCTAssertTrue(reason.contains(item.detail))
        }
        XCTAssertEqual(Set(recorder.resolvedIds), ["apr-card-a", "apr-card-b"])
        XCTAssertEqual(recorder.headersById["apr-card-a"]?["X-Amber-Biometric-Verified"], "true")
        XCTAssertEqual(recorder.headersById["apr-card-b"]?["X-Amber-Biometric-Verified"], "true")
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        XCTAssertTrue(store.crossDeviceApprovalErrorsBySourceKey.isEmpty)
    }

    func testApprovalErrorIsIsolatedToFailedCardAndDoesNotPolluteSiblingCard() async throws {
        let suite = "test.xdev2.biometric.error-isolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let client = makeStubClient { req in
            let path = req.url?.path ?? ""
            if path == "/v2/approvals/apr-sib-a/resolve" {
                return (200, Data(#"{"resolved":true,"id":"apr-sib-a","status":"approved"}"#.utf8))
            }
            if path == "/v2/approvals/apr-sib-b/resolve" {
                return (200, Data(#"{"resolved":true,"id":"apr-sib-b","status":"approved"}"#.utf8))
            }
            return (404, Data())
        }

        let itemA = IOSPendingApprovalItem(
            id: "apr-sib-a",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-sib-a",
            toolName: "device_screen_record",
            detail: "查清秋乐游原主线",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "oppo-1",
            sourcePlatform: "android",
            createdAtMs: 1_765_000_000_100,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )
        let itemB = IOSPendingApprovalItem(
            id: "apr-sib-b",
            kind: "tool_approval",
            conversationId: "conv-1",
            toolCallId: "tc-sib-b",
            toolName: "device_screen_record",
            detail: "查12月4日更新",
            highRisk: true,
            riskLevel: "L3",
            requiresLocalApproval: true,
            sourceDeviceId: "oppo-1",
            sourcePlatform: "android",
            createdAtMs: 1_765_000_000_200,
            expiresAtMs: 9_999_999_999_000,
            endpointRole: .cloud,
            pairingDeviceId: "ios-self"
        )

        @MainActor
        final class ToggleBiometric: MacGatewayBiometricAuthenticating {
            var shouldApprove = false
            var onPrompt: (() -> Void)?
            func verifyForegroundApproval(reason: String) async -> Bool {
                onPrompt?()
                return shouldApprove
            }
        }
        let bio = ToggleBiometric()
        let store = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: nil,
            biometricAuthenticator: bio,
            isApplicationForeground: { true },
            isApplicationInBackground: { false },
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self"),
            client: client
        )
        store.pendingCrossDeviceApprovals = [itemA, itemB]

        // 1) Card A fails biometric verification -> ONLY Card A shows an error; sibling Card B stays clean.
        let failA = await store.resolveCrossDeviceApprovalDetailed(item: itemA, decision: "approve")
        XCTAssertFalse(failA.resolved)
        XCTAssertEqual(failA.errorMessage, "未通过生物识别验证，已取消批准")
        XCTAssertEqual(store.crossDeviceApprovalError(for: itemA), "未通过生物识别验证，已取消批准")
        XCTAssertNil(store.crossDeviceApprovalError(for: itemB), "Sibling card B must never inherit Card A's failure")

        // 2) Duplicate tap on Card B while busy must not pick up Card A's shared notice.
        store.busyCrossDeviceApprovalIds.insert(itemB.id)
        let dupB = await store.resolveCrossDeviceApprovalDetailed(item: itemB, decision: "approve")
        store.busyCrossDeviceApprovalIds.remove(itemB.id)
        XCTAssertFalse(dupB.resolved)
        XCTAssertTrue(dupB.ignoredAsDuplicate)
        XCTAssertNil(dupB.errorMessage)
        XCTAssertNil(store.crossDeviceApprovalError(for: itemB))

        // 3) Approving Card B succeeds independently without erasing Card A's error.
        bio.shouldApprove = true
        let okB = await store.resolveCrossDeviceApprovalDetailed(item: itemB, decision: "approve")
        XCTAssertTrue(okB.resolved)
        XCTAssertNil(store.crossDeviceApprovalError(for: itemB))
        XCTAssertEqual(store.crossDeviceApprovalError(for: itemA), "未通过生物识别验证，已取消批准")

        // 4) Retrying Card A clears its error once resolved.
        let okA = await store.resolveCrossDeviceApprovalDetailed(item: itemA, decision: "approve")
        XCTAssertTrue(okA.resolved)
        XCTAssertNil(store.crossDeviceApprovalError(for: itemA))
        XCTAssertTrue(store.crossDeviceApprovalErrorsBySourceKey.isEmpty)

        // A late failure from a replaced connection must not recreate the old error.
        store.pendingCrossDeviceApprovals = [itemA]
        bio.shouldApprove = false
        bio.onPrompt = { [weak store] in store?.client = nil }
        let stale = await store.resolveCrossDeviceApprovalDetailed(item: itemA, decision: "approve")
        XCTAssertFalse(stale.resolved)
        XCTAssertTrue(store.crossDeviceApprovalErrorsBySourceKey.isEmpty)
    }

    // MARK: - Wave 2A: Foreground 3s Single-Flight Deduplication & Background Poll Classification

    func testForegroundCrossDeviceRefreshSingleFlightCoalescesAndRespectsForce() async throws {
        let suite = "test.xdev2.singleflight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var now: TimeInterval = 1_000
            func get() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return now }
            func advance(_ seconds: TimeInterval) { lock.lock(); now += seconds; lock.unlock() }
        }
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            func record(_ path: String) { lock.lock(); counts[path, default: 0] += 1; lock.unlock() }
            func count(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[path, default: 0] }
        }

        let clock = ClockBox()
        let hits = HitCounter()
        let singleFlight = CrossDeviceRefreshSingleFlight.shared
        let originalClock = singleFlight.clock
        let originalCooldown = singleFlight.cooldownSeconds
        singleFlight.clock = { clock.get() }
        singleFlight.cooldownSeconds = 3.0
        defer {
            singleFlight.clock = originalClock
            singleFlight.cooldownSeconds = originalCooldown
            singleFlight.reset()
        }

        let store = makeStore(defaults: defaults)
        defer {
            store.stopForegroundDeviceEventsConsumer()
            store.stopForegroundCrossDeviceEventStream()
            singleFlight.reset(for: store)
        }

        let polledEvents = expectation(description: "device/events consumer connects directly without pre-poll fanout")
        let client = makeStubClient { request in
            let path = request.url?.path ?? ""
            hits.record(path)
            switch path {
            case "/v2/approvals/pending", "/v2/relay/items":
                return (200, Data(#"{"items":[],"serverTimeMs":1000}"#.utf8))
            case "/v2/handoff/latest":
                return (200, Data(#"{"items":[],"serverTimeMs":1000}"#.utf8))
            case "/v2/devices/checkpoints":
                return (200, Data(#"{"checkpoints":[],"serverTimeMs":1000}"#.utf8))
            case "/v2/cross-device/inbox":
                return (200, Data(#"{"now":1000,"approvals":[],"handoffs":[],"relayItems":[],"callReceipts":[]}"#.utf8))
            case "/v2/devices/self/events":
                polledEvents.fulfill()
                return (404, Data())
            default:
                return (200, Data(#"{}"#.utf8))
            }
        }
        store.configureForTesting(
            connection: .init(gatewayId: "gw-sf", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-sf"),
            client: client
        )
        store.activeCrossDeviceCardInserter = { _, _ in true }

        var roundtripResumeCalls = 0
        store.activePendingRoundtripResumer = {
            roundtripResumeCalls += 1
        }

        // 1) device/events consumer must NOT issue pre-poll approvals/handoffs/checkpoints/relay fetches before /v2/devices/self/events.
        store.startForegroundDeviceEventsConsumer()
        await fulfillment(of: [polledEvents], timeout: 2)
        store.stopForegroundDeviceEventsConsumer()
        store.stopForegroundCrossDeviceInboxPolling()
        XCTAssertEqual(hits.count("/v2/approvals/pending"), 0)
        XCTAssertEqual(hits.count("/v2/handoff/latest"), 0)
        XCTAssertEqual(hits.count("/v2/devices/checkpoints"), 0)
        XCTAssertEqual(hits.count("/v2/relay/items"), 0)

        // 2) Concurrent & repeated foreground refreshes within 3s coalesce into a single request per endpoint.
        async let r1: Void = store.refreshPendingCrossDeviceApprovals()
        async let r2: Void = store.refreshPendingCrossDeviceApprovals()
        async let h1: Bool = store.refreshIncomingHandoffs()
        async let h2: Bool = store.refreshIncomingHandoffs()
        async let c1: Void = store.refreshRemoteSessionCheckpoints()
        async let c2: Void = store.refreshRemoteSessionCheckpoints()
        async let rt1: Void = store.resumePendingRoundtripsIfNeeded()
        async let rt2: Void = store.resumePendingRoundtripsIfNeeded()
        _ = await (r1, r2, h1, h2, c1, c2, rt1, rt2)

        // Subsequent fallback sync & individual calls within 3s must be deduplicated completely.
        await store.triggerCrossDeviceFallbackSync(includeCloudDialogue: false)
        await store.refreshPendingCrossDeviceApprovals()
        _ = await store.refreshIncomingHandoffs()
        await store.refreshRemoteSessionCheckpoints()
        await store.refreshRelayInbox()
        await store.resumePendingRoundtripsIfNeeded()

        XCTAssertEqual(hits.count("/v2/approvals/pending"), 1)
        XCTAssertEqual(hits.count("/v2/handoff/latest"), 1)
        XCTAssertEqual(hits.count("/v2/devices/checkpoints"), 1)
        XCTAssertEqual(hits.count("/v2/relay/items"), 1)
        XCTAssertEqual(hits.count("/v2/cross-device/inbox"), 0)
        XCTAssertEqual(roundtripResumeCalls, 1)

        // 3) force: true bypasses the 3s cooldown (used by event hints and stream.reset).
        await store.refreshPendingCrossDeviceApprovals(force: true)
        _ = await store.refreshIncomingHandoffs(force: true)
        await store.refreshRemoteSessionCheckpoints(force: true)
        await store.refreshRelayInbox(force: true)
        await store.resumePendingRoundtripsIfNeeded(force: true)
        XCTAssertEqual(hits.count("/v2/approvals/pending"), 2)
        XCTAssertEqual(hits.count("/v2/handoff/latest"), 2)
        XCTAssertEqual(hits.count("/v2/devices/checkpoints"), 2)
        XCTAssertEqual(hits.count("/v2/relay/items"), 2)
        XCTAssertEqual(roundtripResumeCalls, 2)

        // 4) Advancing past the 3s window allows fresh non-forced calls.
        clock.advance(3.1)
        await store.refreshPendingCrossDeviceApprovals()
        _ = await store.refreshIncomingHandoffs()
        await store.refreshRemoteSessionCheckpoints()
        await store.refreshRelayInbox()
        await store.resumePendingRoundtripsIfNeeded()
        XCTAssertEqual(hits.count("/v2/approvals/pending"), 3)
        XCTAssertEqual(hits.count("/v2/handoff/latest"), 3)
        XCTAssertEqual(hits.count("/v2/devices/checkpoints"), 3)
        XCTAssertEqual(hits.count("/v2/relay/items"), 3)
        XCTAssertEqual(roundtripResumeCalls, 3)
    }

    func testDeviceEventsPollClassificationSkipsMainActorWorkWhenIdleAndDecodesOffMain() {
        let streamID = UUID()
        let idleResponse = IOSDeviceEventsResponse(
            events: [],
            latestSeq: 42,
            serverTimeMs: 1_765_000_000_000,
            needsSnapshot: false,
            streamId: streamID.uuidString.lowercased()
        )
        let idleBatch = MacGatewayStore.classifyDeviceEventsPollResponse(
            idleResponse,
            cursor: 42,
            currentStreamID: streamID
        )
        XCTAssertFalse(idleBatch.hasAnyWork, "Empty long-poll timeout with unchanged cursor/streamId must not wake MainActor")

        let activeResponse = IOSDeviceEventsResponse(
            events: [
                IOSDeviceEvent(
                    seq: 43,
                    type: "proactive.whisper",
                    sourceDeviceId: "cloud",
                    sourceDeviceName: "Cloud",
                    sourcePlatform: "cloud",
                    entityId: "sig-43",
                    createdAtMs: 1_765_000_001_000,
                    payload: [
                        "signalId": .string("sig-43"),
                        "title": .string("提醒"),
                        "summary": .string("后台已完成")
                    ]
                ),
                IOSDeviceEvent(
                    seq: 44,
                    type: "handoff.created",
                    sourceDeviceId: "mac-1",
                    sourceDeviceName: "Mac",
                    sourcePlatform: "macos",
                    createdAtMs: 1_765_000_002_000
                )
            ],
            latestSeq: 44,
            serverTimeMs: 1_765_000_002_000,
            needsSnapshot: false,
            streamId: streamID.uuidString.lowercased()
        )
        let activeBatch = MacGatewayStore.classifyDeviceEventsPollResponse(
            activeResponse,
            cursor: 42,
            currentStreamID: streamID
        )
        XCTAssertTrue(activeBatch.hasAnyWork)
        XCTAssertTrue(activeBatch.needsIncomingHandoffsRefresh)
        XCTAssertFalse(activeBatch.needsCheckpointsRefresh)
        XCTAssertTrue(activeBatch.cursorChanged)
        XCTAssertEqual(activeBatch.nextSeq, 44)
        XCTAssertEqual(activeBatch.actions.count, 1)
        if case .proactiveWhisper(let whisper) = activeBatch.actions.first {
            XCTAssertEqual(whisper.signalId, "sig-43")
            XCTAssertEqual(whisper.summary, "后台已完成")
        } else {
            XCTFail("Expected pre-decoded proactive whisper action")
        }
    }
}

extension CrossDevicePhase2Tests {
    private func progressStore(
        _ defaults: UserDefaults, client: MacGatewayClient
    ) -> MacGatewayStore {
        let store = makeStore(defaults: defaults)
        store.configureForTesting(
            connection: .init(gatewayId: "cloud", name: "Cloud", addrs: ["127.0.0.1"],
                              port: 443, fingerprint: "fp", deviceId: "phone"),
            client: client
        )
        return store
    }

    func testDeviceTaskReadoutUsesReadableReplyFields() {
        let fields = ["detailText", "reply", "answer", "text", "output", "summary", "message"]
        var result = Dictionary(uniqueKeysWithValues: fields.map { ($0, CrossDeviceJSONValue.string(" \($0) \n")) })
        for (index, key) in fields.enumerated() {
            XCTAssertEqual(MacGatewayStore.readableCrossDeviceAnswer(.object(result)), key)
            result[key] = .string(index.isMultiple(of: 2) ? " \n" : " {\"value\":1} ")
        }
        XCTAssertNil(MacGatewayStore.readableCrossDeviceAnswer(.object(result)))
        XCTAssertNil(MacGatewayStore.readableCrossDeviceAnswer(.string(" [1,2] ")))
        XCTAssertEqual(MacGatewayStore.readableCrossDeviceAnswer(.string(" 已完成 ")), "已完成")
    }

    func testDeviceTaskWaitingForInputBeatsPassiveProgress() {
        var task = IOSCrossDeviceTask(id: "c", conversationId: "conv", targetDeviceId: "mac",
                                     snapshot: .init(phase: .queued, revision: -1), clockOffsetMs: 0)
        var signals = ChatTopBarDockSignals(deviceTask: task, offscreenAskUserID: "question",
            awaitingUserNotice: .init(conversationId: "other", title: "确认", kind: .awaitingUser,
                                      preview: nil, occurredAt: Date()))
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals).dismissID, "approval:ask_user:question")
        signals.offscreenAskUserID = nil
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals).dismissID, "approval:notice:other")
        task.snapshot.phase = .waitingApproval
        signals.deviceTask = task
        XCTAssertEqual(ChatTopBarDockState.resolve(signals: signals).dismissID, task.signalID)
    }

    func testDeviceTaskRefreshExpiresOnlyAbandonedLocalPlaceholders() async throws {
        let suite = "test.orphan.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = progressStore(defaults, client: makeStubClient { _ in
            (200, Data(#"{"items":[],"serverTimeMs":10000}"#.utf8))
        })
        let old = Date().addingTimeInterval(-3_601)
        for id in ["orphan", "server"] {
            XCTAssertTrue(store.applyTaskProgress(.init(callId: id, conversationId: "origin", targetDeviceId: "mac",
                phase: .queued, revision: id == "orphan" ? -1 : 0), now: old))
        }
        store.registerOutgoingTask(callId: "orphan", conversationId: "origin", target: "mac", name: "Mac")
        store.registerOutgoingTask(callId: "new", conversationId: "origin", target: "mac", name: "Mac")
        await store.refreshActiveCrossDeviceTasks()
        XCTAssertNil(store.crossDeviceTasks["orphan"])
        XCTAssertEqual(store.tasksForDock(conversationId: "origin").map(\.id), ["new", "server"])
    }

    func testReturnResultSettlesOnlyFinalTextAndNeverContinues() async throws {
        let suite = "test.return.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = progressStore(defaults, client: makeStubClient { _ in (200, Data(#"{"deleted":true}"#.utf8)) })
        var continuations: [String] = []
        var bodies: [String] = []
        store.continueDeviceReply = { continuations.append($0.key) }
        store.activeCrossDeviceAssistantMessageInserter = { _, text, _, _, _, _ in bodies.append(text); return true }
        var cards: [CrossDeviceCard] = []
        store.activeCrossDeviceCardInserter = { card, _ in cards.append(card); return true }
        for id in ["written", "empty", "card"] {
            if id == "card" { store.activeCrossDeviceAssistantMessageInserter = nil }
            PendingDeviceReply.track(.init(conversationId: "origin", target: "mac"), id: id, defaults: defaults)
            let item = IOSHandoffItem(id: id, kind: "return_result", roundtripId: id, targetConversationId: "origin",
                summary: id == "empty" ? " " : "已整理好", sourceDeviceId: "mac", sourceDeviceName: "Mac",
                sourcePlatform: "macos", targetDeviceId: "phone", createdAtMs: 100, expiresAtMs: 9_999_999_999_000)
            let persisted = await store.applyReturnResultHandoff(item)
            XCTAssertTrue(persisted)
            XCTAssertEqual(PendingDeviceReply.load(defaults)[id] != nil, id == "empty")
        }
        XCTAssertEqual(bodies, ["已整理好"])
        XCTAssertEqual(cards.map(\.status), [.running, .done])
        XCTAssertEqual(cards.last?.payload.detailText, "已整理好")
        XCTAssertTrue(continuations.isEmpty)
        XCTAssertEqual(store.finalVisibleInsertCount, 2)
    }

    func testDeviceTaskProgressApprovalResumeAndTerminalWriteback() async throws {
        let suite = "test.progress.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = progressStore(defaults, client: makeStubClient { request in
            switch request.url?.path {
            case "/v2/devices/mac/calls":
                let args = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
                XCTAssertEqual(args?["waitSeconds"] as? Int, 0)
                return (200, Data(#"{"callId":"c","status":"pending","phase":"queued","revision":0,"startedAtMs":1000}"#.utf8))
            case "/v2/approvals/a/resolve":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Biometric-Verified"), "true")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Trusted-Foreground"), "true")
                return (200, Data(#"{"resolved":true,"id":"a","status":"approved"}"#.utf8))
            default: return (404, Data())
            }
        })
        var owners: [String] = []
        store.activeCrossDeviceCardInserter = { _, owner in owners.append(owner ?? "unknown"); return true }
        let submitted = await store.invokeRemoteDeviceCall(deviceId: "mac", tool: "mac_run_task", conversationId: "origin")
        XCTAssertEqual(try submitted.get().progress?.revision, 0)
        func latest() throws -> IOSCrossDeviceTask { try XCTUnwrap(store.crossDeviceTasks["c"]) }
        func send(_ seq: Int64, _ payload: String, type: String = "device_call.progress") async {
            await store.handleCrossDeviceStreamEvent(.init(eventSeq: seq, eventId: "event-\(seq)", type: type,
                occurredAtMs: 200_000, conversationId: nil, payloadData: Data(payload.utf8)))
        }
        func signal() throws -> String? {
            ChatTopBarDockState.resolve(signals: .init(deviceTask: try latest(),
                pendingCrossDeviceApproval: store.pendingCrossDeviceApprovals.first)).dismissID
        }
        XCTAssertEqual(try latest().elapsedLabel(at: Date()), "等待接手")
        let id = try signal()
        XCTAssertEqual(id, "device-task:c")
        await send(1, #"{"callId":"c","status":"pending","phase":"running","revision":1,"statusLine":"正在整理文件"}"#)
        XCTAssertEqual(try latest().statusLine, "正在整理文件")
        await send(2, #"{"callId":"c","status":"pending","phase":"waiting_approval","revision":3,"approvalId":"a","serverTimeMs":193000,"statusLine":"Mac 正等你确认删除重复文件","steps":[{"stepId":"1","title":"检查目录中的文件","status":"done"},{"stepId":"2","title":"删除重复文件","status":"waiting_approval"},{"stepId":"3","title":"汇总整理结果","status":"pending"}]}"#)
        await send(3, #"{"callId":"c","phase":"running","status":"pending","revision":2}"#)
        XCTAssertEqual(try latest().snapshot.phase, .waitingApproval)
        let stopped = ChatTopBarDockState.resolve(signals: .init(deviceTask: try latest(),
            isTakeoverActiveOutsideLiveControl: true, activeTakeoverID: "takeover"))
        XCTAssertEqual(stopped.dismissID, "stop:takeover")
        XCTAssertEqual(try latest().snapshot.steps?.count, 3)
        XCTAssertEqual(try signal(), id)
        await send(4, #"{"id":"a","callId":"c","conversationId":"foreign","kind":"tool_approval","toolCallId":"tc","toolName":"shell","detail":"确认删除","highRisk":true,"riskLevel":"L3","requiresLocalApproval":true,"sourceDeviceId":"mac","createdAtMs":100}"#, type: "approval.created")
        XCTAssertEqual(owners, ["origin"])
        let task = try latest()
        let approval = try XCTUnwrap(store.taskApproval(task))
        var other = approval
        other.id = "b"
        var wrongSource = approval
        wrongSource.sourceDeviceId = "other"
        store.pendingCrossDeviceApprovals = [other, wrongSource]
        XCTAssertNil(store.taskApproval(task))
        store.pendingCrossDeviceApprovals = [other, approval]
        XCTAssertEqual(store.taskApproval(task), approval)
        XCTAssertEqual(try signal(), id)
        let panel = ChatDeviceTaskPanel(store: store, conversationID: "origin",
                                        controller: ChatTopBarDynamicSignalController(), close: {})
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 400)
        window.rootViewController = UIHostingController(rootView: VStack(alignment: .trailing, spacing: 15) {
            ChatTopBarTrailingDock(state: .deviceTask(task), onTap: {}, onDismiss: { _ in }, onNewConversation: {})
            panel.frame(width: 316).background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 30))
        })
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Task approval"
        attachment.lifetime = .keepAlways
        add(attachment)
        let result = await store.resolveCrossDeviceApprovalDetailed(item: approval, decision: "approve", taskID: "c")
        XCTAssertTrue(result.resolved)
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.id), ["b"])
        XCTAssertEqual(try latest().statusLine, "已批准，等待 Mac 继续")
        await send(5, #"{"callId":"c","status":"pending","phase":"running","revision":4}"#)
        XCTAssertEqual(try latest().statusLine, "Mac 正在继续处理")
        XCTAssertEqual(try signal(), "approval:b")
        store.pendingCrossDeviceApprovals = []
        XCTAssertEqual(try signal(), id)
        await send(6, #"{"callId":"c","status":"pending","phase":"completed","revision":5,"finishedAtMs":200000}"#)
        XCTAssertEqual(try latest().statusLine, "正在带回结果")
        XCTAssertEqual(CrossDevicePendingCall.load(from: defaults, deviceId: "phone")["c"]?.conversationId, "origin")
        XCTAssertEqual(owners, ["origin"])
        let completed = #"{"callId":"c","status":"completed","result":{"summary":"已完成"}}"#
        await send(7, completed, type: "device_call.completed")
        await send(8, completed, type: "device_call.completed")
        await send(9, #"{"callId":"c","phase":"running","revision":10}"#)
        XCTAssertEqual(try latest().snapshot.phase, .completed)
        XCTAssertTrue(store.tasksForDock(conversationId: "origin").isEmpty)
        XCTAssertTrue(CrossDevicePendingCall.load(from: defaults, deviceId: "phone").isEmpty)
        XCTAssertEqual(owners, ["origin", "origin"])
    }

    func testDeviceTaskClockSkewForegroundAndStoppedTimer() throws {
        let suite = "test.clock.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = progressStore(defaults, client: makeStubClient { _ in (404, Data()) })
        let now = Date(timeIntervalSince1970: 1_000)
        var snapshot = IOSCrossDeviceTaskSnapshot(roundtripId: "rt", conversationId: "local", targetDeviceId: "mac",
            phase: .running, startedAtMs: 10_000, serverTimeMs: 166_000, revision: 1)
        XCTAssertTrue(store.applyTaskProgress(snapshot, now: now))
        let started = try XCTUnwrap(store.crossDeviceTasks["rt"])
        XCTAssertEqual(started.elapsedLabel(at: now), "▸ 02:36")
        XCTAssertEqual(started.elapsedLabel(at: now.addingTimeInterval(3_600)), "▸ 1:02:36")
        snapshot.phase = .waitingApproval
        snapshot.revision = 2
        snapshot.serverTimeMs = 202_000
        snapshot.statusLine = "terminal_job_start --token secret"
        XCTAssertTrue(store.applyTaskProgress(snapshot, now: now.addingTimeInterval(50)))
        XCTAssertEqual(store.crossDeviceTasks["rt"]?.elapsedLabel(at: now.addingTimeInterval(50)), "◷ 03:12")
        XCTAssertEqual(store.crossDeviceTasks["rt"]?.statusLine, "正在等你确认")
        snapshot.phase = .completed
        snapshot.revision = 3
        snapshot.finishedAtMs = 204_000
        store.applyTaskProgress(snapshot, now: now)
        XCTAssertEqual(store.crossDeviceTasks["rt"]?.elapsedLabel(at: now.addingTimeInterval(7_000)), "▸ 03:14")
    }

    func testDeviceTaskReconnectRecoversParallelCallsRoundtripsAndMissedResult() async throws {
        let suite = "test.reconnect.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AsyncThrowingStream<String, Error>.makeStream()
        let second = AsyncThrowingStream<String, Error>.makeStream()
        let requests = expectation(description: "initial subscription, reconnect and cursor reset")
        requests.expectedFulfillmentCount = 3
        let store = progressStore(defaults, client: makeStubClient(handler: { request in
            switch request.url?.path {
            case "/v2/cross-device/tasks/active":
                XCTAssertEqual(request.httpMethod, "GET")
                requests.fulfill()
                return (200, Data(#"""
                {"serverTimeMs":100000,"items":[
                    {"callId":"c","targetDeviceId":"mac","originDeviceId":"phone","conversationId":"one","status":"pending","phase":"running","revision":4,"startedAtMs":1000},
                    {"roundtripId":"rt","targetDeviceId":"mac","conversationId":"one","phase":"waiting_approval","approvalId":"a","revision":6},
                    {"roundtripId":"other","targetDeviceId":"mac","conversationId":"two","phase":"running","revision":2},
                    {"callId":"miss","targetDeviceId":"mac","conversationId":"two","phase":"completed","status":"completed","finishedAtMs":84000,"revision":7},
                    {"callId":"alien","targetDeviceId":"mac","originDeviceId":"foreign","conversationId":"two","phase":"running","revision":2}
                ]}
                """#.utf8))
            case "/v2/devices/calls/miss":
                return (200, Data(#"{"callId":"miss","status":"completed","result":{"summary":"已处理"}}"#.utf8))
            case "/v2/cross-device/inbox":
                return (200, Data(#"{"now":100000,"approvals":[],"handoffs":[],"relayItems":[],"callReceipts":[]}"#.utf8))
            default: return (404, Data())
            }
        }, sseHandler: { request in
            (200, request.value(forHTTPHeaderField: "Last-Event-ID") == "0" ? first.stream : second.stream)
        }))
        store.crossDeviceEventStreamReconnectBaseSeconds = [0.05]
        defer { store.stopForegroundCrossDeviceEventStream(); second.continuation.finish() }
        CrossDevicePendingCall.save(["miss": .init(conversationId: "two", deviceId: "mac", deviceName: "Mac",
                                                    tool: "mac_run_task")], to: defaults, deviceId: "phone")
        var owners: [String] = []
        store.activeCrossDeviceCardInserter = { _, owner in owners.append(owner ?? "unknown"); return true }
        store.startForegroundCrossDeviceEventStream()
        first.continuation.yield(#"data: {"eventSeq":1,"type":"device_call.progress","payload":{"callId":"c","phase":"queued","revision":1}}"#)
        first.continuation.yield("")
        first.continuation.finish()
        second.continuation.yield(#"data: {"eventSeq":9,"type":"stream.reset","payload":{"latestEventSeq":9}}"#)
        second.continuation.yield("")
        await fulfillment(of: [requests], timeout: 4)
        XCTAssertEqual(store.tasksForDock(conversationId: "one").map(\.id), ["rt", "c"])
        XCTAssertEqual(store.tasksForDock(conversationId: "two").map(\.id), ["other"])
        XCTAssertEqual(store.crossDeviceTasks["c"]?.snapshot.phase, .running)
        XCTAssertNil(store.crossDeviceTasks["alien"])
        XCTAssertEqual(owners, ["two"])
        store.client = nil
        XCTAssertTrue(store.crossDeviceTasks.isEmpty)
    }
}

extension CrossDevicePhase2Tests {
    func testDeviceTaskDispatchTargetsCapableMacAndBindsRoundtripApprovals() async throws {
        let suite = "test.dispatch.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = progressStore(defaults, client: makeStubClient { request in
            switch request.url?.path {
            case "/v2/handoff":
                return (200, Data(#"{"id":"h","roundtripId":"rt","messages":[{"role":"user","text":"整理"}]}"#.utf8))
            case "/v2/devices/mac/calls":
                let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
                XCTAssertEqual(body?["tool"] as? String, "mac_run_task")
                XCTAssertEqual(body?["waitSeconds"] as? Int, 0)
                return (200, Data(#"{"callId":"c","status":"pending"}"#.utf8))
            default: return (404, Data())
            }
        })
        var mac = IOSPairedDeviceCapabilitiesSnapshot(deviceId: "unsupported", deviceName: "Mac", platform: "macos",
            protocol: "device-tool/1", appVersion: "2.9", tools: [], consent: [:], live: true, updatedAtMs: 100)
        store.pairedDevicesCapabilities = [mac]
        XCTAssertFalse(store.shouldRouteMacThroughCloud)
        mac.deviceId = "mac"
        mac.tools = ["mac_run_task"]
        store.pairedDevicesCapabilities.append(mac)
        XCTAssertEqual(store.onlineCloudMacDevice?.deviceId, "mac")
        for (name, args, owner) in [
            ("delegate_to", #"{"target":"mac","task":"整理"}"#, "one"),
            ("send_to_device", #"{"deviceId":"mac","message":"整理"}"#, "two")
        ] {
            let grant = CrossDeviceEgressAuthorization(name: name, arguments: args, conversationId: owner,
                                                       target: "mac", pairingDeviceId: "phone")
            let result = await IOSRelayToolService.execute(name: name, arguments: args, conversationId: owner,
                                                            store: store, egressAuthorization: grant)
            let data = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            XCTAssertEqual(data?["ok"] as? Bool, true, result)
        }
        XCTAssertEqual(store.tasksForDock(conversationId: "one").map(\.id), ["c"])
        XCTAssertEqual(store.tasksForDock(conversationId: "two").map(\.id), ["rt"])
        XCTAssertEqual(PendingDeviceReply.load(defaults)["rt"]?.conversationId, "two")
        var owners: [String] = []
        store.activeCrossDeviceCardInserter = { _, id in owners.append(id ?? "unknown"); return true }
        for (index, fields) in [#""roundtripId":"rt""#, #""conversationId":"foreign""#].enumerated() {
            let json = #"{"id":"a\#(index)",\#(fields),"kind":"tool_approval","toolName":"shell","toolCallId":"tc","detail":"","sourceDeviceId":"mac","highRisk":false,"riskLevel":"L2","requiresLocalApproval":false,"createdAtMs":1}"#
            await store.handleCrossDeviceStreamEvent(.init(eventSeq: Int64(index + 1), eventId: "event",
                type: "approval.created", occurredAtMs: 1000, conversationId: nil, payloadData: Data(json.utf8)))
        }
        XCTAssertEqual(owners, ["two"])
        XCTAssertEqual(store.allPendingCrossDeviceApprovals.count, 2)
    }

    func testDeviceTaskDirectMacL3BiometricAndRecoverable403() async throws {
        let suite = "test.legacy.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)
        let client = makeStubClient { request in
            switch request.url?.path {
            case "/v1/amber/board":
                return (200, Data(#"{"board":[{"id":"run:x","kind":"run","column":"needsYou","title":"删除","detail":"确认","updatedAt":1800000000,"waitingForReply":false,"failed":false,"approval":{"sessionKey":"amber:x","toolCallId":"tc","tool":"shell","highRisk":true,"requiresLocalApproval":true,"riskLevel":"L3"}}]}"#.utf8))
            case "/v1/amber/decision":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Trusted-Foreground"), "true")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Biometric-Verified"), "true")
                return (403, Data(#"{"error":"请重新验证身份","code":"biometric_required","requiresLocalApproval":true}"#.utf8))
            default: return (404, Data())
            }
        }
        store.configureForTesting(role: .mac, connection: .init(gatewayId: "mac", name: "Mac", addrs: ["127.0.0.1"],
            port: 443, fingerprint: "fp", deviceId: "phone"), client: client)
        await store.mac.refreshBoard()
        XCTAssertTrue(store.mac.requiresLocalApprovalOnly(sessionKey: "amber:x", toolCallId: "tc"))
        let ok = await store.mac.decide(sessionKey: "amber:x", toolCallId: "tc", allow: true, refreshAfterDecision: false)
        XCTAssertFalse(ok)
        XCTAssertEqual(store.mac.notice?.text, "请重新验证身份")
        XCTAssertFalse(store.mac.wasRejectedAsLocalOnly(sessionKey: "amber:x", toolCallId: "tc"))
    }
}

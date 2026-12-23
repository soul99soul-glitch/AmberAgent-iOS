import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSChatCloudContinuationTests: XCTestCase {
    private let connection = MacGatewayConnection(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
                                                  port: 443, fingerprint: "fp", deviceId: "i", role: .cloud)
    private let objective = "整理公开的月球探测进展并比较多国计划"

    private func row(_ name: String, parts: [UIMessagePart] = []) -> IOSToolTransactionSnapshot {
        IOSToolTransactionSnapshot(runId: "run", toolCallId: UUID().uuidString, toolName: name,
            argsDigest: "fixture", effectClass: .networkRead, state: .finished, outcome: "completed",
            resultPayload: IosToolOutputJsonBridge.shared.encode(parts: parts))
    }

    private func search(_ query: String) -> IOSToolTransactionSnapshot {
        let output = IOSSearchToolOutput(text: "untrusted snippet",
            results: [.init(title: "Title", url: "https://example.invalid", snippet: "untrusted snippet")],
            query: query)
        return row("search_web", parts: output.parts)
    }

    private func plan(_ transactions: [IOSToolTransactionSnapshot], userText: String? = nil,
                      auto: Bool = true, attachment: Bool = false) -> IOSChatCloudContinuation? {
        var parts: [UIMessagePart] = [UIMessagePart.Text(text: userText ?? objective, metadata: nil)]
        if attachment { parts.append(UIMessagePart.Image(url: "file:///private.jpg", metadata: nil)) }
        let user = UIMessage(id: KotlinUuid.companion.random(), role: .user, parts: parts,
                             annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: nil,
                             modelId: nil, usage: nil, translation: nil)
        return IOSChatCloudContinuation.plan(runID: "run", conversationID: "conversation", user: user,
                                            transactions: transactions, connection: connection, mayAutoDelegate: auto)
    }

    func testUnprovenOrPrivateGoalsAndLocalOrAlreadyDelegatedStepsNeverTransfer() {
        XCTAssertNil(plan([]))
        XCTAssertNil(plan([search("月球探测")]))
        XCTAssertNil(plan([search(objective)], auto: false))
        XCTAssertNil(plan([search(objective)], attachment: true))
        XCTAssertNil(plan([search("password=private")], userText: "password=private"))
        for name in ["calendar_events_list", "phone_run_goal", "workspace_file_read", "delegate_to", "mcp_call"] {
            XCTAssertNil(plan([row(name), search(objective)]), name)
        }
    }

    func testStandbyRequiresScopedApprovalAndNeverSubmitsEarly() async throws {
        let store = try makeStore(Recorder())
        let input = #"{"target":"cloud","task":"整理月球探测公开进展","ifBackgroundExpires":true}"#
        let name = CrossDeviceToolNames.delegateTo
        let denied = await IOSRelayToolService.execute(name: name, arguments: input, conversationId: "conversation", store: store)
        XCTAssertNil(plan([row(name, parts: [UIMessagePart.Text(text: denied, metadata: nil)])]))
        let grant = CrossDeviceEgressAuthorization(name: name, arguments: input, conversationId: "conversation",
                                                    target: connection.gatewayId, pairingDeviceId: connection.deviceId)
        let output = await IOSRelayToolService.execute(name: name, arguments: input, conversationId: "conversation",
                                                      store: store, egressAuthorization: grant)
        XCTAssertTrue(store.cloudDialogueSubmissions.isEmpty)
        let standby = row(name, parts: [UIMessagePart.Text(text: output, metadata: nil)])
        XCTAssertEqual(plan([standby], auto: false)?.text, "整理月球探测公开进展")
        XCTAssertNil(plan([standby, row("phone_observe")]))
        XCTAssertNil(plan([standby, standby]))
    }

    actor Recorder {
        var bodies: [MacGatewayCloudDialogueInputRequest] = []
        func response(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
            guard let url = request.url, url.path == "/v2/dialogue/messages",
                  let body = request.httpBody else { throw URLError(.unsupportedURL) }
            let input = try JSONDecoder().decode(MacGatewayCloudDialogueInputRequest.self, from: body)
            bodies.append(input)
            let receipt = MacGatewayCloudDialogueReceipt(eventId: "e", requestId: input.requestId,
                topicId: "t", workItemIds: ["work"], state: .received, replayed: false,
                conversationId: input.conversationId)
            return (try JSONEncoder().encode(receipt), HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: nil, headerFields: nil)!)
        }
    }

    private func makeStore(_ recorder: Recorder) throws -> MacGatewayStore {
        let store = MacGatewayStore(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let client = MacGatewayClient(addrs: connection.addrs, port: connection.port,
                                      fingerprint: connection.fingerprint, token: "fixture",
                                      transport: { request, _ in try await recorder.response(for: request) })
        store.configureForTesting(connection: connection, client: client)
        store.crossDeviceEventStreamState = .connected
        return store
    }

    func testTimelineKeepsOnlyOneCopyAfterMatchingWorkItemWasWrittenBack() throws {
        let store = try makeStore(Recorder())
        let id = IOSChatCloudContinuation.requestID(for: "run")
        store.cloudDialogueSubmissions = [.init(gatewayId: "g", deviceId: "i", kind: .mainMessage,
            requestId: id, workItemId: "work", text: "topic", receipt: nil, lastError: nil, updatedAt: Date(),
            conversationId: "conversation", isUnifiedDelegation: true)]
        store.cloudDialogueProgressByWorkItem["work"] = .init(workItemId: "work", topicId: "t",
            statusLine: "done", processEventCount: 0, lastEventSeq: 3, outcome: .completed, conversationId: "conversation")
        store.cloudDialogueEvents = [.init(seq: 3, id: "result", kind: .taskResult, role: "assistant",
            text: "新进展", topicId: "t", workItemId: "work", conversationId: "conversation")]
        let rows = UnifiedDelegatedTimelineRow.make(runs: store.allUnifiedDelegatedRuns(for: "conversation"),
            store: store, history: ScopedCloudDialogueHistory(), scope: nil, conversationId: "conversation", animated: [])
        let expectedKey = UnifiedDelegationResultKey.make(role: .cloud, conversationId: "conversation",
                                                         requestId: id, workItemId: "work")
        XCTAssertEqual(rows.compactMap(\.continuationResultKey), [expectedKey])
        func remoteCount(localKey: String) -> Int {
            let local = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: localKey,
                text: "新进展", sourceLabel: "云端")
            let entries = NativeTimelineProjector.build(messages: [local], event: .historyPrepended).entries
            let placement = NativeTimelineDelegatedPlacement(entries: entries, sortedRows: rows, after: nil)
            return placement.leading.count + placement.afterEntry.values.flatMap { $0 }.count
        }
        XCTAssertEqual(remoteCount(localKey: expectedKey), 0)
        XCTAssertEqual(remoteCount(localKey: "other"), 1)
    }

    func testOfflineRefusedAndPublicRunUsesSingleDurableRequestOwnedByOriginalConversation() async throws {
        let recorder = Recorder()
        let store = try makeStore(recorder)
        defer { store.stopCloudDialoguePolling() }
        let request = try XCTUnwrap(plan([search(objective)]))
        store.isReachable = false
        let offline = await request.submit(to: store, connection: connection)
        XCTAssertFalse(offline)
        XCTAssertTrue(store.cloudDialogueSubmissions.isEmpty)
        store.isReachable = true
        for _ in 0..<2 {
            let transferred = await request.submit(to: store, connection: connection)
            XCTAssertTrue(transferred)
        }
        let posts = await recorder.bodies
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts.first?.conversationId, "conversation")
        XCTAssertEqual(posts.first?.text, objective + "\n本机已完成 1 次公开检索，请核实资料后继续。")
        XCTAssertTrue(store.cloudDialogueSubmissions.first?.isUnifiedDelegation == true)
        XCTAssertEqual(store.cloudDialogueSubmissions.first?.receipt?.workItemIds, ["work"])
    }
}

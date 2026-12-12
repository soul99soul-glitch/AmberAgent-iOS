import XCTest
@testable import iosApp

@MainActor
final class ChatComposerDestinationTests: XCTestCase {
    func testFollowupModelFollowsActualEndpointAndIsReadOnlyUntilCancelled() {
        for target in AmberComposerExecutionTarget.allCases {
            for role in MacGatewayEndpointRole.allCases {
                var state = ChatComposerLocalState()
                state.unifiedMacFollowupWorkItemId = "work:1"
                state.unifiedFollowupTargetRole = role
                let selected = ChatView.ComposerDestination.unified(target: target, state: state, hasMacConnection: true)
                XCTAssertEqual(selected.role, role)
                XCTAssertFalse(selected.allowsModelChange)
                let label = ChatView.composerModelDisplayLabel(
                    isCloudTarget: selected.role == .cloud, isMacTarget: selected.role == .mac,
                    cloudModelId: "cloud-model", cloudLoading: false, macModelId: "mac-model", localModelId: "local-model"
                )
                XCTAssertEqual(label, role == .cloud ? "cloud-model" : "mac-model")
                let submitted = state.takeUnifiedRemoteTarget(executionTarget: target)
                XCTAssertEqual(submitted.role, selected.role)
                XCTAssertEqual(submitted.workItemId, selected.workItemId)

                let reset = ChatView.ComposerDestination.unified(target: target, state: state, hasMacConnection: true)
                XCTAssertEqual(reset.role, target.endpointRole)
                XCTAssertNil(reset.workItemId)
                XCTAssertEqual(reset.allowsModelChange, target != .mac)
            }
        }
    }

    func testDelayedStopFailureStaysWithOriginalConversationTargetClientAndOperation() async throws {
        enum Change: CaseIterable { case none, conversation, target, task, client, laterStop, laterSend, cloudHost }
        for change in Change.allCases {
            let suite = "ComposerStop-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let connection = MacGatewayConnection(
                gatewayId: "gw", name: "Cloud", addrs: ["cloud.example"], port: 443, fingerprint: "fp", deviceId: "dev"
            )
            let sent = expectation(description: "stop \(change)")
            let (gate, release) = AsyncStream<Void>.makeStream()
            let client = MacGatewayClient(
                addrs: connection.addrs, port: 443, fingerprint: "fp", token: "test",
                transport: { request, _ in
                    guard let url = request.url, url.path.hasSuffix("/stop") else { throw URLError(.badURL) }
                    sent.fulfill()
                    for await _ in gate { break }
                    return (Data(#"{"error":"forbidden"}"#.utf8),
                            HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
                }
            )
            let slot = MacGatewayStore(defaults: defaults)
            slot.configureForTesting(connection: connection, client: client)
            defer { slot.stopCloudDialoguePolling() }
            let operation = ChatView.ComposerStopContext(
                requestId: "stop-a", conversationId: "a", cloudScope: nil,
                destination: .init(role: .cloud, workItemId: "work:1"), submitGeneration: 1
            )
            var visible = operation
            let pending = Task { @MainActor in
                await operation.stop(workItemId: "work:1", on: slot, current: { visible })
            }
            await fulfillment(of: [sent], timeout: 3)
            if change == .client {
                slot.client = MacGatewayClient(addrs: connection.addrs, port: 443, fingerprint: "fp", token: "new")
            }
            visible = ChatView.ComposerStopContext(
                requestId: change == .laterStop ? "stop-b" : "stop-a",
                conversationId: change == .conversation ? "b" : "a",
                cloudScope: change == .cloudHost ? "main" : nil,
                destination: .init(role: change == .target ? nil : .cloud, workItemId: change == .task ? "work:2" : "work:1"),
                submitGeneration: change == .laterSend ? 2 : 1
            )
            release.finish()
            let error = await pending.value
            XCTAssertEqual(error != nil, change == .none, "\(change)")
            if change != .client {
                let submission = try XCTUnwrap(slot.cloudDialogueSubmissions.first { $0.requestId == "stop-a" })
                XCTAssertEqual(submission.conversationId, "a")
                XCTAssertNotNil(submission.lastError)
            }
        }
    }
}

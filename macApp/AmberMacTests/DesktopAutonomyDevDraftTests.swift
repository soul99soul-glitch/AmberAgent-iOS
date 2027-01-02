import Foundation
import XCTest
@testable import AmberMac

@MainActor final class DesktopAutonomyDevDraftTests: XCTestCase {
    typealias Store = DesktopAutonomyDevDraft
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let identity = UUID()
    private let transport = Fixture()
    private let inbox = Store.Inbox(serverID: UUID(), integrationID: "integration", projectID: "project", threadID: "intake")
    private var store: Store { Store(directory: directory, identityID: identity) }
    private var issue: Store.Proposal {
        .init(title: "视频读取", problem: "读取  视频失败", expectedBehavior: "可查看片段", evidence: "PRIVATE-EVIDENCE",
              affectedPlatforms: ["macOS", "iOS"], existingAlternatives: ["手动选择"],
              acceptanceCriteria: ["支持回读"], risk: "只读")
    }
    private var allow: DesktopAutonomyAuthorization { .init(current: { true }, approve: { _ in true }) }

    override func setUp() async throws {
        let path = directory
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
    }

    private func manager(connected: Bool = true) async throws -> DesktopMCPManager {
        let config = DesktopMCPStore(defaults: UserDefaults(suiteName: UUID().uuidString)!, credentials: DesktopMemoryCredentials())
        let manager = DesktopMCPManager(store: config, transportFactory: { [transport] _ in transport })
        if connected {
            try config.upsert(.init(id: inbox.serverID, name: "Fixture", transport: .stdio, command: "fixture", arguments: ["mcp", "serve"]))
            try await manager.connect(id: inbox.serverID)
        }
        return manager
    }

    func testRedactionAndDedupSurviveRestartWithoutCollapsingDifferentProblems() throws {
        var proposal = issue
        proposal.title += " /Users/fixture/private"
        proposal.problem += " token=TEST_PRIVATE"
        proposal.risk += " person@example.org"
        proposal.evidence = "syn_mcp_v1_syntheticsecret https://example.org/secret"
        let draft = try store.draft(proposal)
        proposal.affectedPlatforms.reverse()
        proposal.problem = "读取 视频失败 token=DIFFERENT"
        proposal.evidence = "another observation"
        let duplicate = try store.draft(proposal)
        XCTAssertEqual(draft, duplicate)
        proposal.expectedBehavior = "另一个需求"
        XCTAssertNotEqual(try store.draft(proposal).id, draft.id)
        let root = directory.appendingPathComponent("autonomy/dev-drafts/\(identity.uuidString)")
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        for file in files {
            let raw = try String(contentsOf: file, encoding: .utf8)
            for marker in ["fixture", "TEST_PRIVATE", "DIFFERENT", "syntheticsecret", "example.org"] {
                XCTAssertFalse(raw.contains(marker), marker)
            }
        }
    }

    func testNoVerifiedIntakeLeavesLocalDraftWithoutDiscoveryOrApproval() async throws {
        let draft = try store.draft(issue)
        let manager = try await manager(connected: false)
        let noApproval = DesktopAutonomyAuthorization(current: { true }, approve: { _ in XCTFail(); return true })
        for destination in [nil, inbox] {
            let result = try await store.submit(draft.id, inbox: destination, manager: manager, authorization: noApproval)
            XCTAssertEqual(result, .draftOnly)
        }
        XCTAssertEqual(try store.draft(issue), draft)
        XCTAssertTrue(transport.tools.isEmpty)
    }

    func testApprovalDenialWrongIntegrationAndWrongThreadNeverSend() async throws {
        let draft = try store.draft(issue)
        let manager = try await manager()
        let refused = try await store.submit(draft.id, inbox: inbox, manager: manager,
            authorization: .init(current: { true }, approve: { _ in false }))
        XCTAssertEqual(refused, .denied)
        XCTAssertTrue(transport.tools.isEmpty)
        transport.integration = "unbound"
        let unbound = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(unbound, .draftOnly)
        transport.integration = inbox.integrationID
        transport.project = "wrong"
        let wrong = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(wrong, .draftOnly)
        XCTAssertEqual(try store.draft(issue), draft)
        XCTAssertFalse(transport.tools.contains("synara_send_message"))
    }

    func testApprovedSubmissionNeedsMatchingReadbackAndNeverSendsLocalEvidence() async throws {
        let draft = try store.draft(issue)
        let manager = try await manager()
        let auth = DesktopAutonomyAuthorization(current: { true }, approve: { approval in
            XCTAssertTrue(approval.arguments.contains("intake"))
            XCTAssertFalse(approval.arguments.contains("PRIVATE-EVIDENCE"))
            return true
        })
        let outcome = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: auth)
        XCTAssertEqual(outcome, .delivered(messageID: transport.external, threadStatus: "working"))
        XCTAssertEqual(transport.tools, ["synara_overview", "synara_read_task", "synara_send_message", "synara_read_task"])
        XCTAssertFalse(try XCTUnwrap(transport.message).contains("PRIVATE-EVIDENCE"))
        let record = try store.draft(issue)
        XCTAssertEqual(record.externalID, transport.external)
        XCTAssertEqual(record.threadStatus, "working")
        let duplicate = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(outcome, duplicate)
        XCTAssertEqual(transport.tools.count, 4)
    }

    func testUnconfirmedReceiptOnlyReconcilesEvenAfterRestart() async throws {
        let draft = try store.draft(issue)
        let manager = try await manager()
        transport.wrongID = true
        let result = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(result, .unknown)
        XCTAssertNil(try store.draft(issue).threadStatus)
        transport.wrongID = false
        let verified = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(verified, .delivered(messageID: transport.external, threadStatus: "working"))
        XCTAssertEqual(transport.tools.filter { $0 == "synara_send_message" }.count, 1)
    }

    func testMissingSendAcknowledgementCannotUseCopiedMarkerAsProofOrRetry() async throws {
        let draft = try store.draft(issue)
        let manager = try await manager()
        transport.dropAck = true
        let initial = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(initial, .unknown)
        XCTAssertNotNil(transport.message)
        transport.dropAck = false
        let restored = try await store.submit(draft.id, inbox: inbox, manager: manager, authorization: allow)
        XCTAssertEqual(restored, .unknown)
        XCTAssertEqual(transport.tools.filter { $0 == "synara_send_message" }.count, 1)
        XCTAssertNil(try store.draft(issue).externalID)
    }

    @MainActor private final class Fixture: IOSMcpHTTPTransport {
        var tools: [String] = []
        var integration = "integration"
        var project = "project"
        var message: String?
        var wrongID = false
        var dropAck = false
        let external = "external:fixture:message"
        func sendJSONRPCNotification(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            IOSMcpHTTPResponse(status: 202)
        }
        func sendJSONRPC(_ payload: [String: Any], to config: IOSMcpServerConfig) async throws -> IOSMcpHTTPResponse {
            let params = payload["params"] as? [String: Any]
            let result: [String: Any]
            switch payload["method"] as? String {
            case "initialize":
                result = ["protocolVersion": params?["protocolVersion"] ?? "2025-11-25",
                          "capabilities": [:], "serverInfo": ["name": "Fixture", "version": "1"]]
            case "tools/list":
                result = ["tools": ["synara_overview", "synara_read_task", "synara_send_message"].map {
                    ["name": $0, "inputSchema": ["type": "object"]] as [String: Any]
                }]
            case "tools/call":
                let tool = try XCTUnwrap(params?["name"] as? String)
                tools.append(tool)
                let args = try XCTUnwrap(params?["arguments"] as? [String: Any])
                let response: [String: Any]
                switch tool {
                case "synara_overview":
                    response = ["integration": ["integrationId": integration, "capabilities": ["tasks:read", "tasks:message"]],
                                "projects": [["projectId": "project"]]]
                case "synara_read_task":
                    let messages: [[String: Any]] = message.map {
                        [["messageId": wrongID ? "external:other:message" : external, "role": "user",
                          "text": $0, "truncated": false]]
                    } ?? []
                    response = ["threadId": "intake", "projectId": project, "archived": false, "envMode": "local",
                                "status": "working", "updatedAt": "2027-01-01T12:00:00Z", "messages": messages]
                case "synara_send_message":
                    message = try XCTUnwrap(args["message"] as? String)
                    XCTAssertEqual(args["threadId"] as? String, "intake")
                    response = dropAck ? [:] : ["threadId": "intake", "messageId": external]
                default: throw IOSMcpClientError.invalidResponse
                }
                let text = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
                result = ["content": [["type": "text", "text": text]]]
            default: throw IOSMcpClientError.invalidResponse
            }
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": try XCTUnwrap(payload["id"]), "result": result])
            return IOSMcpHTTPResponse(status: 200, body: data)
        }
    }
}

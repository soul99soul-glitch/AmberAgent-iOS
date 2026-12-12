import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ChatConcurrentApprovalTests: IOSChatKernelRunHostTestCase {
    func testReverseOrderWorkspaceApprovalOnlyWritesSelectedFileAndRestoresOtherCard() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let executor = IOSLocalToolExecutor(
            permissionStore: IOSPermissionStore(userDefaults: defaults),
            documentStore: DocumentAccessStore(),
            workspaceStore: IOSWorkspaceStore(baseDirectory: directory)
        )
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
                                  sharedSettings: IOSSharedSettingsStore(userDefaults: defaults))
        let run = model.currentRun
        let cards = run.state.approvalCards

        func prepare(_ name: String) -> (IOSChatForegroundHarness, ChatKernelRunHost) {
            let harness = makeHarness(exposedToolNames: ["workspace_file_write"], localToolExecutor: executor)
            harness.bindings.approvalCards = cards
            // The provider may legitimately reuse the same tool call ID in separate runs.
            let provider = HostScriptedProvider(rounds: [
                toolRound("call-1", "workspace_file_write",
                          #"{"path":"/workspace/\#(name).md","content":"\#(name)"}"#),
                textRound("完成")
            ])
            let host = makeHost(harness: harness, provider: provider)
            let slot = ChatAsyncTaskSlot(
                slotId: name, conversationId: nil, inputDigest: name, anchorUserMessageId: nil,
                phoneControlUserInitiated: false, providerSetting: harness.providerSetting,
                params: harness.params, toolExposureBridge: harness.toolExposureBridge,
                recipeCatalogSnapshot: nil, baselineMessages: harness.messages
            )
            slot.host = host
            run.registerSlot(slot)
            return (harness, host)
        }
        let (a, first) = prepare("A")
        let (b, second) = prepare("B")
        defer { first.cancel(); second.cancel() }

        func pause(_ host: ChatKernelRunHost, _ harness: IOSChatForegroundHarness, _ name: String) async throws -> ChatApprovalCards.Card {
            host.start(providerSetting: harness.providerSetting, params: harness.params,
                       inputDigest: name, conversationId: nil, uploadMessages: harness.messages,
                       toolExposureBridge: harness.toolExposureBridge, runId: name)
            let published = await waitForCondition { cards.visible(.workspace)?.runId == name }
            XCTAssertTrue(published)
            return try XCTUnwrap(cards.visible(.workspace))
        }

        let cardB = try await pause(second, b, "B")
        let cardA = try await pause(first, a, "A")
        XCTAssertTrue(run.host === second)
        let wrongRequest = ChatApprovalCards.Card(runId: "A", prompt: .workspace(
            WorkspaceToolApprovalRequest(id: "earlier-call", toolName: "workspace_file_write",
                                         action: "write", target: "A", isWrite: true, reason: "")
        ))
        XCTAssertFalse(first.resolveComposerApproval(wrongRequest, allow: true))
        XCTAssertFalse(second.resolveComposerApproval(cardA, allow: true))
        XCTAssertFalse(model.resolveComposerApproval(cardB, allow: true))
        XCTAssertTrue(model.resolveComposerApproval(cardA, allow: true))
        XCTAssertFalse(model.resolveComposerApproval(cardA, allow: true))
        let finished = await waitForHostIdle(first)
        XCTAssertTrue(finished)
        XCTAssertTrue(second.hasPendingToolApproval)
        XCTAssertTrue(cards.visible(.workspace) === cardB)
        let files = directory.appendingPathComponent("AmberWorkspace/files")
        XCTAssertEqual(try String(contentsOf: files.appendingPathComponent("A.md"), encoding: .utf8), "A")
        XCTAssertTrue(model.resolveComposerApproval(cardB, allow: false))
        let denied = await waitForHostIdle(second)
        XCTAssertTrue(denied)
        XCTAssertNil(cards.visible(.workspace))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.appendingPathComponent("B.md").path))
    }

    func testOnlyOwnerCanClearEachApprovalAndUnrelatedTerminalLeavesItVisible() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
                                  sharedSettings: IOSSharedSettingsStore(userDefaults: defaults))
        let state = model.currentRun.state
        let first = ChatKernelProjection(bindings: model.makeGenerationBindings(state: state))
        let second = ChatKernelProjection(bindings: model.makeGenerationBindings(state: state))
        let prompts: [ChatToolApprovalPrompt] = [
            .memory(MemoryToolApprovalRequest(id: "m", action: "write", scope: nil, kind: nil,
                                             contentPreview: nil, targetId: nil, expectedUpdatedAt: nil, reason: "")),
            .search(SearchToolApprovalRequest(id: "s", toolName: "search_web", target: "A",
                                             providerName: "", providerType: "", reason: "")),
            .workspace(WorkspaceToolApprovalRequest(id: "w", toolName: "workspace_file_write",
                                                   action: "write", target: "A", isWrite: true, reason: "")),
            .council(CouncilToolApprovalRequest(id: "c", objectivePreview: "A", maxSeats: nil, reason: ""))
        ]
        for prompt in prompts {
            let category = ChatRunApprovalSession.category(of: prompt)
            first.publishApproval(prompt, runId: "A")
            second.clearAllApprovals()
            let card = try XCTUnwrap(state.approvalCards.visible(category))
            XCTAssertEqual(card.runId, "A")
            XCTAssertTrue(model.hasPendingUserGate)
            second.publishApproval(prompt, runId: "B")
            first.clearAllApprovals()
            XCTAssertEqual(state.approvalCards.visible(category)?.runId, "B")
            XCTAssertTrue(model.hasPendingUserGate)
            second.clearAllApprovals()
            XCTAssertNil(state.approvalCards.visible(category))
            XCTAssertFalse(model.hasPendingUserGate)
        }
    }
}

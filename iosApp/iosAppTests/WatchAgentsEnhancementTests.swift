import XCTest
@testable import iosApp

private final class WatchAgentsTestTransport: WatchConnectivityTransporting {
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = true
    var isReachable = true
    var sentActions: [WatchTaskActionRequest] = []

    func activate() {}
    func updateApplicationContext(_ context: [String: Any]) throws {}
    func transferUserInfo(_ userInfo: [String: Any]) -> String { "transfer" }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        guard let data = message[WatchConnectivityPayloadKey.action] as? Data,
              let request = try? WatchTaskCodec.decodeAction(data) else { return }
        sentActions.append(request)
    }
}

@MainActor
private final class WatchAgentsFakeRemoteGateway: WatchRemoteExecutionRouting {
    var projection = WatchRemoteExecutionProjection.unpaired
    var submittedQuestions: [(text: String, requestId: String, origin: WatchExecutionOrigin)] = []
    var remoteReplies: [(origin: WatchExecutionOrigin, workItemId: String?, conversationId: String?, text: String, requestId: String)] = []
    var resolvedApprovals: [(origin: WatchExecutionOrigin, sessionKey: String, toolCallId: String, allow: Bool)] = []
    var askUserReplies: [(origin: WatchExecutionOrigin, workItemId: String?, conversationId: String?, text: String, requestId: String)] = []

    func currentProjection() -> WatchRemoteExecutionProjection {
        projection
    }

    func submitQuestion(
        text: String,
        requestId: String,
        origin: WatchExecutionOrigin
    ) async -> WatchRemoteDispatchOutcome {
        submittedQuestions.append((text, requestId, origin))
        return WatchRemoteDispatchOutcome(
            accepted: true,
            message: "已发送到云端",
            runId: "remote:\(origin.rawValue):new",
            conversationId: nil
        )
    }

    func replyToRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> WatchRemoteDispatchOutcome {
        remoteReplies.append((origin, workItemId, conversationId, text, requestId))
        return WatchRemoteDispatchOutcome(
            accepted: true,
            message: origin == .mac ? "已发送到 Mac" : "已发送到云端",
            runId: "remote:\(origin.rawValue):\(workItemId ?? requestId)",
            conversationId: conversationId
        )
    }

    func resolveApproval(
        origin: WatchExecutionOrigin,
        sessionKey: String,
        toolCallId: String,
        allow: Bool
    ) async -> (accepted: Bool, message: String) {
        resolvedApprovals.append((origin, sessionKey, toolCallId, allow))
        return (true, allow ? "已允许" : "已拒绝")
    }

    func submitAskUserReply(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> (accepted: Bool, message: String) {
        askUserReplies.append((origin, workItemId, conversationId, text, requestId))
        return (true, "已提交回答")
    }

    func cancelRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        requestId: String?
    ) async -> (accepted: Bool, message: String) {
        (true, "已取消")
    }

    func openRemoteDeepLink(
        workItemId: String?,
        origin: WatchExecutionOrigin
    ) -> IOSAppDeepLink.Destination {
        if let workItemId, !workItemId.isEmpty, origin == .cloud {
            return .cloudTask(workItemId: workItemId)
        }
        return .gatewayTasks(origin == .mac ? .mac : .cloud)
    }
}

@MainActor
final class WatchAgentsEnhancementTests: XCTestCase {

    // MARK: - 1. Multi-Agent Overview Aggregation & L3 Redline Stripping

    func testAgentOverviewAggregatesLocalAndRemotePrioritizesWaitingAndStripsL3Payload() {
        let now = Date()
        let searchPrompt = ChatToolApprovalPrompt.search(
            SearchToolApprovalRequest(
                id: "search-1",
                toolName: "search_web",
                target: "watchOS SwiftUI",
                providerName: "Bing",
                providerType: "bing",
                reason: "需要确认"
            )
        )
        let localDecision = WatchTaskSnapshotBuilder.decision(from: searchPrompt, languageCode: "zh-Hans")
        let localSnapshot = WatchTaskSnapshotBuilder.make(
            runId: "local-run-1",
            conversationId: "conv-research",
            presentation: .waitingForUser(kind: .workflow),
            decision: localDecision,
            languageCode: "zh-Hans",
            now: now.addingTimeInterval(-60),
            origin: .local
        )

        let l3MacTask = WatchRemoteTaskProjection(
            runId: "remote:mac:approval:l3-call",
            origin: .mac,
            hostName: "Studio Mac",
            workItemId: "wi-mac-l3",
            sessionKey: "amber:mac-1",
            conversationId: nil,
            phase: "waitingForUser",
            headline: "清理脚本",
            detail: "高危审批",
            summary: nil,
            updatedAt: now.addingTimeInterval(-10),
            isLive: true,
            needsAttention: true,
            canCancel: false,
            decision: WatchRemotePendingDecision(
                id: "mac::amber:mac-1::l3-call",
                origin: .mac,
                hostName: "Studio Mac",
                kind: .approval(sessionKey: "amber:mac-1", toolCallId: "l3-call", tool: "shell_run"),
                title: "shell_run",
                body: "rm -rf ~/secret-token-file",
                riskLevel: .high,
                localApprovalOnly: true,
                workItemId: "wi-mac-l3",
                conversationId: nil
            )
        )

        let workingCloudTask = WatchRemoteTaskProjection(
            runId: "remote:cloud:wi-cloud-1",
            origin: .cloud,
            hostName: "Amber Cloud",
            workItemId: "wi-cloud-1",
            sessionKey: nil,
            conversationId: "conv-cloud-1",
            phase: "running",
            headline: "调研竞品",
            detail: "正在检索资料",
            summary: nil,
            updatedAt: now.addingTimeInterval(-30),
            isLive: true,
            needsAttention: false,
            canCancel: true,
            decision: nil
        )

        let recentConversations = [
            WatchRecentConversation(
                id: "conv-research",
                title: "Research",
                preview: "旧预览不应重复出现",
                updatedAt: now.addingTimeInterval(-120)
            ),
            WatchRecentConversation(
                id: "conv-idle",
                title: "周末计划",
                preview: "告诉我主题或问题，我来整理。",
                updatedAt: now.addingTimeInterval(-600)
            )
        ]

        let agents = WatchTaskSnapshotBuilder.buildAgentSummaries(
            localSnapshot: localSnapshot,
            localApprovalPrompt: searchPrompt,
            localTitle: "Research",
            remoteTasks: [l3MacTask, workingCloudTask],
            recentConversations: recentConversations,
            assistantName: "Amber",
            languageCode: "zh-Hans"
        )

        XCTAssertEqual(agents.count, 4, "Active local conversation must not duplicate idle entry")
        // Waiting agents come first (newest first), then working, then idle.
        XCTAssertEqual(agents.map(\.status), [.waiting, .waiting, .working, .idle])
        XCTAssertEqual(agents[0].id, "remote:mac:approval:l3-call")
        XCTAssertEqual(agents[1].id, "local:conv-research")
        XCTAssertEqual(agents[2].id, "remote:cloud:wi-cloud-1")
        XCTAssertEqual(agents[3].id, "local:conv-idle")

        // L3 approval payload must NEVER be projected onto the Watch agent summary.
        let l3Agent = agents[0]
        XCTAssertNil(l3Agent.decision)
        XCTAssertTrue(l3Agent.needsPhoneHandoff)
        XCTAssertFalse(l3Agent.supportsReply)
        XCTAssertFalse(l3Agent.excerpt.contains("rm -rf"))
        XCTAssertFalse(l3Agent.excerpt.contains("secret-token-file"))

        // Readable low-risk local search approval stays approvable on Watch.
        let localAgent = agents[1]
        XCTAssertEqual(localAgent.decision?.canApproveOnWatch, true)
        XCTAssertFalse(localAgent.needsPhoneHandoff)
    }

    // MARK: - 2. Readable-In-Full Approval Gate

    func testReadableInFullApprovalGateBlocksLongTruncatedAndEllipsisRemoteApprovals() async {
        let shortBody = "读取 notes/plan.md"
        XCTAssertTrue(WatchTaskSnapshotBuilder.isReadableInFullOnWatch(shortBody))
        XCTAssertFalse(WatchTaskSnapshotBuilder.isReadableInFullOnWatch(""))
        XCTAssertFalse(WatchTaskSnapshotBuilder.isReadableInFullOnWatch("读取 notes/plan.md…"))
        XCTAssertFalse(WatchTaskSnapshotBuilder.isReadableInFullOnWatch("读取 notes/plan.md..."))
        XCTAssertFalse(
            WatchTaskSnapshotBuilder.isReadableInFullOnWatch(
                String(repeating: "长", count: WatchTaskSnapshotBuilder.maxWatchReadableApprovalLength + 1)
            )
        )

        let truncatedRemote = WatchRemotePendingDecision(
            id: "cloud::s1::c-trunc",
            origin: .cloud,
            hostName: "Amber Cloud",
            kind: .approval(sessionKey: "s1", toolCallId: "c-trunc", tool: "workspace_read"),
            title: "workspace_read",
            body: "读取很长的文档列表：a.md, b.md…",
            riskLevel: .low,
            localApprovalOnly: false,
            workItemId: "wi-trunc",
            conversationId: nil,
            isBodyComplete: false
        )
        XCTAssertFalse(WatchTaskSnapshotBuilder.allowsRemoteApprovalOnWatch(truncatedRemote))
        let built = WatchTaskSnapshotBuilder.remoteDecision(from: truncatedRemote, languageCode: "zh-Hans")
        XCTAssertFalse(built.canApproveOnWatch)
        XCTAssertFalse(built.options.contains(where: { $0.style == .approve }))
        XCTAssertEqual(built.options.first(where: { $0.style == .openOnPhone })?.title, "去 iPhone 处理")

        // Coordinator must also reject forged approve at the execution boundary.
        let bridge = WatchConnectivityBridge(actionTimeoutNanoseconds: 1_000_000_000)
        bridge.configure(transport: WatchAgentsTestTransport())
        let remote = WatchAgentsFakeRemoteGateway()
        let task = WatchRemoteTaskProjection(
            runId: "remote:cloud:approval:c-trunc",
            origin: .cloud,
            hostName: "Amber Cloud",
            workItemId: "wi-trunc",
            sessionKey: "s1",
            conversationId: nil,
            phase: "waitingForUser",
            headline: "读取文档",
            detail: "等你确认",
            summary: nil,
            updatedAt: Date(),
            isLive: true,
            needsAttention: true,
            canCancel: false,
            decision: truncatedRemote
        )
        remote.projection = WatchRemoteExecutionProjection(
            isPaired: true,
            isOnline: true,
            remoteOrigin: .cloud,
            remoteHostName: "Amber Cloud",
            selectedExecutionTarget: .cloud,
            primaryTask: task,
            tasks: [task]
        )
        let coordinator = makeCoordinator(bridge: bridge, remoteGateway: remote)
        coordinator.handleRemoteStateChanged()
        try? await Task.sleep(nanoseconds: 30_000_000)

        let forgedApprove = await coordinator.handleWatchAction(WatchTaskActionRequest(
            requestId: UUID().uuidString,
            runId: task.runId,
            conversationId: nil,
            decisionId: truncatedRemote.id,
            action: .approve,
            optionId: "approve",
            text: nil,
            createdAt: Date()
        ))
        XCTAssertFalse(forgedApprove.accepted)
        XCTAssertTrue(remote.resolvedApprovals.isEmpty, "Unreadable approval must never reach remote gateway")
    }

    // MARK: - 3. Dictated Reply Routed Back To Exact Agent Session / WorkItem

    func testWatchAgentDictatedReplyRoutesBackToSpecificRemoteWorkItemAndVoiceDecision() async {
        let transport = WatchAgentsTestTransport()
        let bridge = WatchConnectivityBridge(actionTimeoutNanoseconds: 1_000_000_000)
        bridge.configure(transport: transport)

        let cloudAgent = WatchAgentSummary(
            id: "remote:cloud:wi-42",
            name: "市场调研",
            origin: .cloud,
            status: .working,
            updatedAt: Date(),
            excerpt: "正在整理竞品对比",
            runId: "remote:cloud:wi-42",
            conversationId: "conv-cloud-42",
            workItemId: "wi-42",
            decision: nil,
            canReply: true
        )
        let askUserDecision = WatchDecision(
            id: "ask-7",
            type: .voiceReply,
            title: "需要你的回答",
            body: "要优先看国内还是海外竞品？",
            options: [
                WatchDecisionOption(id: "dictate", title: "语音回答", style: .dictate),
                WatchDecisionOption(id: "open-phone", title: "在 iPhone 回答", style: .openOnPhone)
            ],
            riskLevel: .low,
            allowsVoice: true,
            origin: .mac
        )
        let waitingMacAgent = WatchAgentSummary(
            id: "remote:mac:board-7",
            name: "Mac 助手",
            origin: .mac,
            status: .waiting,
            updatedAt: Date(),
            excerpt: askUserDecision.body,
            runId: "remote:mac:board-7",
            conversationId: "conv-mac-7",
            workItemId: "wi-mac-7",
            decision: askUserDecision,
            canReply: true
        )

        var ready = WatchTaskSnapshot.idle
        ready.library = WatchLibrarySnapshot(
            assistantName: "Amber",
            isConfigured: true,
            quickActions: [],
            recent: [],
            updatedAt: Date(),
            preferredExecutionTarget: .local,
            remoteTargetOrigin: .cloud,
            remoteTargetName: "Amber Cloud",
            remoteTargetOnline: true,
            agents: [waitingMacAgent, cloudAgent]
        )
        bridge.publish(ready)

        let store = makeLocalStore()
        store.updateSettings { $0.directSendAfterDictation = true }
        let model = WatchTaskViewModel(bridge: bridge, store: store)
        model.start()
        bridge.onSnapshotUpdated?(bridge.latestSnapshot)

        // Dictate a reply directly to the Cloud agent work item.
        model.replyToAgent(cloudAgent)
        model.handleComposerTextChange(key: "agent:\(cloudAgent.id)", newText: "重点补充价格对比")
        XCTAssertEqual(transport.sentActions.count, 1)
        let cloudRequest = try! XCTUnwrap(transport.sentActions.first)
        XCTAssertEqual(cloudRequest.action, .ask)
        XCTAssertEqual(cloudRequest.targetOrigin, .cloud)
        XCTAssertEqual(cloudRequest.workItemId, "wi-42")
        XCTAssertEqual(cloudRequest.conversationId, "conv-cloud-42")
        XCTAssertEqual(cloudRequest.text, "重点补充价格对比")

        // Verify coordinator delivers the reply to the exact remote workItemId.
        let remote = WatchAgentsFakeRemoteGateway()
        remote.projection = WatchRemoteExecutionProjection(
            isPaired: true,
            isOnline: true,
            remoteOrigin: .cloud,
            remoteHostName: "Amber Cloud",
            selectedExecutionTarget: .local
        )
        let coordinator = makeCoordinator(bridge: bridge, remoteGateway: remote)
        let result = await coordinator.handleWatchAction(cloudRequest)
        XCTAssertTrue(result.accepted)
        XCTAssertEqual(remote.remoteReplies.count, 1)
        XCTAssertEqual(remote.remoteReplies.first?.origin, .cloud)
        XCTAssertEqual(remote.remoteReplies.first?.workItemId, "wi-42")
        XCTAssertEqual(remote.remoteReplies.first?.conversationId, "conv-cloud-42")
        XCTAssertTrue(remote.submittedQuestions.isEmpty)

        // Reset sending state and dictate an answer to the waiting voice-reply agent.
        bridge.onActionResult?(result)
        model.replyToAgent(waitingMacAgent)
        model.handleComposerTextChange(key: "agent:\(waitingMacAgent.id)", newText: "先看国内")
        XCTAssertEqual(transport.sentActions.count, 2)
        let answerRequest = transport.sentActions[1]
        XCTAssertEqual(answerRequest.action, .answer)
        XCTAssertEqual(answerRequest.runId, "remote:mac:board-7")
        XCTAssertEqual(answerRequest.decisionId, "ask-7")
        XCTAssertEqual(answerRequest.text, "先看国内")
    }

    // MARK: - 4. Secondary Waiting Agent Approval & Deep Link Handoff

    func testSecondaryWaitingAgentApprovalAndPhoneHandoffWorkThroughHandleWatchAction() async {
        let bridge = WatchConnectivityBridge(actionTimeoutNanoseconds: 1_000_000_000)
        bridge.configure(transport: WatchAgentsTestTransport())
        let remote = WatchAgentsFakeRemoteGateway()
        let now = Date()

        let macL3Task = WatchRemoteTaskProjection(
            runId: "remote:mac:approval:c-l3",
            origin: .mac,
            hostName: "Studio Mac",
            workItemId: "wi-mac-l3",
            sessionKey: "amber:mac",
            conversationId: nil,
            phase: "waitingForUser",
            headline: "高危终端命令",
            detail: "高危审批",
            summary: nil,
            updatedAt: now,
            isLive: true,
            needsAttention: true,
            canCancel: false,
            decision: WatchRemotePendingDecision(
                id: "mac::amber:mac::c-l3",
                origin: .mac,
                hostName: "Studio Mac",
                kind: .approval(sessionKey: "amber:mac", toolCallId: "c-l3", tool: "shell_run"),
                title: "shell_run",
                body: "sudo reboot",
                riskLevel: .high,
                localApprovalOnly: true,
                workItemId: "wi-mac-l3",
                conversationId: nil
            )
        )
        let cloudL1Task = WatchRemoteTaskProjection(
            runId: "remote:cloud:approval:c-l1",
            origin: .cloud,
            hostName: "Amber Cloud",
            workItemId: "wi-cloud-l1",
            sessionKey: "amber:cloud",
            conversationId: "conv-cloud",
            phase: "waitingForUser",
            headline: "读取周报",
            detail: "等你确认",
            summary: nil,
            updatedAt: now.addingTimeInterval(-30),
            isLive: true,
            needsAttention: true,
            canCancel: false,
            decision: WatchRemotePendingDecision(
                id: "cloud::amber:cloud::c-l1",
                origin: .cloud,
                hostName: "Amber Cloud",
                kind: .approval(sessionKey: "amber:cloud", toolCallId: "c-l1", tool: "workspace_read"),
                title: "workspace_read",
                body: "读取 notes/weekly.md",
                riskLevel: .low,
                localApprovalOnly: false,
                workItemId: "wi-cloud-l1",
                conversationId: "conv-cloud"
            )
        )

        remote.projection = WatchRemoteExecutionProjection(
            isPaired: true,
            isOnline: true,
            remoteOrigin: .mac,
            remoteHostName: "Studio Mac",
            selectedExecutionTarget: .mac,
            primaryTask: macL3Task,
            tasks: [macL3Task, cloudL1Task]
        )

        let deepLinkInbox = IOSDeepLinkInbox()
        var deliveredURLs: [URL] = []
        deepLinkInbox.installHandler { deliveredURLs.append($0) }
        let coordinator = WatchTaskCoordinator(
            bridge: bridge,
            companionService: makeCompanionService(),
            deepLinkInbox: deepLinkInbox,
            remoteGateway: remote
        )
        coordinator.handleRemoteStateChanged()
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Primary snapshot is Mac L3, yet approving the secondary Cloud L1 task succeeds cleanly.
        XCTAssertEqual(coordinator.currentSnapshot().runId, macL3Task.runId)
        let approveCloud = await coordinator.handleWatchAction(WatchTaskActionRequest(
            requestId: UUID().uuidString,
            runId: cloudL1Task.runId,
            conversationId: cloudL1Task.conversationId,
            decisionId: cloudL1Task.decision?.id,
            action: .approve,
            optionId: "approve",
            text: nil,
            createdAt: Date(),
            targetOrigin: .cloud,
            workItemId: cloudL1Task.workItemId
        ))
        XCTAssertTrue(approveCloud.accepted)
        XCTAssertEqual(remote.resolvedApprovals.count, 1)
        XCTAssertEqual(remote.resolvedApprovals.first?.origin, .cloud)
        XCTAssertEqual(remote.resolvedApprovals.first?.toolCallId, "c-l1")

        // Opening the L3 Mac agent on iPhone routes to the Mac tasks deep link.
        let openMac = await coordinator.handleWatchAction(WatchTaskActionRequest(
            requestId: UUID().uuidString,
            runId: macL3Task.runId,
            conversationId: nil,
            decisionId: nil,
            action: .openOnPhone,
            optionId: nil,
            text: nil,
            createdAt: Date(),
            targetOrigin: .mac,
            workItemId: macL3Task.workItemId
        ))
        XCTAssertTrue(openMac.accepted)
        XCTAssertEqual(
            deliveredURLs.last.flatMap { IOSAppDeepLink.parse($0) },
            .gatewayTasks(.mac)
        )
    }

    // MARK: - 5. Privacy-Safe Widget Cache Strips Agents

    func testWidgetCacheStripsAgentsFromSnapshot() {
        let suite = "WatchAgentsWidgetPrivacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        var snapshot = WatchTaskSnapshot.idle
        snapshot.runId = "run-privacy"
        snapshot.phase = "running"
        snapshot.updatedAt = Date()
        snapshot.library = WatchLibrarySnapshot(
            assistantName: "Amber",
            isConfigured: true,
            quickActions: [],
            recent: [],
            updatedAt: Date(),
            agents: [
                WatchAgentSummary(
                    id: "local:secret",
                    name: "机密对话",
                    origin: .local,
                    status: .working,
                    updatedAt: Date(),
                    excerpt: "不应出现在表盘缓存"
                )
            ]
        )

        XCTAssertTrue(WatchWidgetCache.save(snapshot, defaults: defaults))
        let loaded = WatchWidgetCache.load(defaults: defaults)
        XCTAssertNotNil(loaded)
        XCTAssertNil(loaded?.library)
    }

    // MARK: - Helpers

    private func makeCompanionService() -> IOSWatchCompanionService {
        let suite = "WatchAgentsEnhancementTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return IOSWatchCompanionService(baseDirectory: root, defaults: defaults)
    }

    private func makeLocalStore() -> WatchLocalStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-agents-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return WatchLocalStore(fileURL: url)
    }

    private func makeCoordinator(
        bridge: WatchConnectivityBridge,
        remoteGateway: WatchRemoteExecutionRouting
    ) -> WatchTaskCoordinator {
        WatchTaskCoordinator(
            bridge: bridge,
            companionService: makeCompanionService(),
            remoteGateway: remoteGateway
        )
    }
}

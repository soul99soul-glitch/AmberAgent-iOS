import Foundation

extension Notification.Name {
    static let amberWatchRemoteStateDidChange = Notification.Name("app.amber.ios.watch.remoteStateDidChange")
}

/// Decoupled, read-only decision projection coming from a paired Cloud or Mac host.
/// Designed so future multi-slot (Cloud + Mac simultaneous) stores can feed the same type.
struct WatchRemotePendingDecision: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case approval(sessionKey: String, toolCallId: String, tool: String)
        case askUser(options: [String])
    }

    var id: String
    var origin: WatchExecutionOrigin
    var hostName: String
    var kind: Kind
    var title: String
    var body: String
    var riskLevel: WatchRiskLevel
    var localApprovalOnly: Bool
    var workItemId: String?
    var conversationId: String?
    /// False when the underlying request body was truncated or cannot be read completely on Watch.
    var isBodyComplete: Bool = true
}

/// Decoupled, read-only task projection coming from a paired Cloud or Mac host.
struct WatchRemoteTaskProjection: Equatable, Sendable {
    var runId: String
    var origin: WatchExecutionOrigin
    var hostName: String
    var workItemId: String?
    var sessionKey: String?
    var conversationId: String?
    var phase: String
    var headline: String
    var detail: String?
    var summary: String?
    var updatedAt: Date
    var isLive: Bool
    var needsAttention: Bool
    var canCancel: Bool
    var decision: WatchRemotePendingDecision?
}

/// Read-only multi-device projection consumed by `WatchTaskCoordinator`.
struct WatchRemoteExecutionProjection: Equatable, Sendable {
    var isPaired: Bool = false
    var isOnline: Bool = false
    var remoteOrigin: WatchExecutionOrigin? = nil
    var remoteHostName: String? = nil
    /// The execution target currently selected by the user on iPhone (`本机` / `云端` / `Mac`).
    var selectedExecutionTarget: WatchExecutionOrigin = .local
    /// Highest-priority remote task (pending decision > active running > recent terminal).
    var primaryTask: WatchRemoteTaskProjection? = nil
    /// All active, waiting, and recent remote tasks across paired Cloud/Mac slots.
    var tasks: [WatchRemoteTaskProjection] = []
    /// Recent completed/failed Cloud or Mac task summaries for the Watch activity feed.
    var recentActivities: [WatchRecentActivity] = []

    var allTasks: [WatchRemoteTaskProjection] {
        if !tasks.isEmpty { return tasks }
        return primaryTask.map { [$0] } ?? []
    }

    static let unpaired = WatchRemoteExecutionProjection()
}

struct WatchRemoteDispatchOutcome: Equatable, Sendable {
    var accepted: Bool
    var message: String
    var runId: String?
    var conversationId: String?
    var deliveryUnknown: Bool = false
}

/// Narrow projection & routing boundary between `WatchTaskCoordinator` and `MacGatewayStore`.
/// Keeping this protocol separate lets Scheme 2 (Cloud + Mac dual-slot) plug in cleanly.
@MainActor
protocol WatchRemoteExecutionRouting: AnyObject {
    func currentProjection() -> WatchRemoteExecutionProjection
    func submitQuestion(
        text: String,
        requestId: String,
        origin: WatchExecutionOrigin
    ) async -> WatchRemoteDispatchOutcome
    func replyToRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> WatchRemoteDispatchOutcome
    func resolveApproval(
        origin: WatchExecutionOrigin,
        sessionKey: String,
        toolCallId: String,
        allow: Bool
    ) async -> (accepted: Bool, message: String)
    func submitAskUserReply(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> (accepted: Bool, message: String)
    func cancelRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        requestId: String?
    ) async -> (accepted: Bool, message: String)
    func openRemoteDeepLink(
        workItemId: String?,
        origin: WatchExecutionOrigin
    ) -> IOSAppDeepLink.Destination
}

extension WatchRemoteExecutionRouting {
    func replyToRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> WatchRemoteDispatchOutcome {
        if let workItemId, !workItemId.isEmpty {
            let outcome = await submitAskUserReply(
                origin: origin,
                workItemId: workItemId,
                conversationId: conversationId,
                text: text,
                requestId: requestId
            )
            return WatchRemoteDispatchOutcome(
                accepted: outcome.accepted,
                message: outcome.message,
                runId: outcome.accepted ? "remote:\(origin.rawValue):\(workItemId)" : nil,
                conversationId: conversationId,
                deliveryUnknown: false
            )
        }
        return await submitQuestion(text: text, requestId: requestId, origin: origin)
    }
}

/// Dual-slot adapter backed by `MacGatewayStore` (Cloud slot + independent Mac slot).
@MainActor
final class MacGatewayWatchExecutionAdapter: WatchRemoteExecutionRouting {
    private let store: MacGatewayStore

    init(store: MacGatewayStore = .shared) {
        self.store = store
    }

    @MainActor
    private struct PairedSlot {
        let origin: WatchExecutionOrigin
        let slot: MacGatewayStore
        let connection: MacGatewayConnection

        var hostName: String {
            let trimmed = connection.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? origin.defaultTitle : trimmed
        }

        var isOnline: Bool {
            slot.isReachable == true
        }
    }

    private var pairedSlots: [PairedSlot] {
        var result: [PairedSlot] = []
        if let cloudConnection = store.connection {
            result.append(PairedSlot(origin: .cloud, slot: store, connection: cloudConnection))
        }
        if let macSlot = store.macSlot, let macConnection = macSlot.connection {
            result.append(PairedSlot(origin: .mac, slot: macSlot, connection: macConnection))
        }
        return result
    }

    private func pairedSlot(for origin: WatchExecutionOrigin) -> PairedSlot? {
        pairedSlots.first { $0.origin == origin }
    }

    func currentProjection() -> WatchRemoteExecutionProjection {
        let slots = pairedSlots
        guard !slots.isEmpty else {
            return .unpaired
        }
        let onlineSlots = slots.filter(\.isOnline)
        let allTasks = collectRemoteTasks(from: onlineSlots)
        let primaryTask = allTasks.first(where: \.isLive)
        let activities = buildRecentActivities(from: slots)

        let selectedTarget: WatchExecutionOrigin = if store.isCloudMainDialogueSelected && store.hasCloudConnection {
            .cloud
        } else {
            switch store.effectiveComposerTarget {
            case .cloud: .cloud
            case .mac: .mac
            case .local: .local
            }
        }
        let preferredSlot = pairedSlot(for: selectedTarget)
            ?? primaryTask.flatMap { pairedSlot(for: $0.origin) }
            ?? onlineSlots.first
            ?? slots[0]

        return WatchRemoteExecutionProjection(
            isPaired: true,
            isOnline: preferredSlot.isOnline,
            remoteOrigin: preferredSlot.origin,
            remoteHostName: preferredSlot.hostName,
            selectedExecutionTarget: selectedTarget,
            primaryTask: primaryTask,
            tasks: allTasks,
            recentActivities: activities
        )
    }

    func submitQuestion(
        text: String,
        requestId: String,
        origin: WatchExecutionOrigin
    ) async -> WatchRemoteDispatchOutcome {
        guard let targetSlot = pairedSlot(for: origin)?.slot else {
            return WatchRemoteDispatchOutcome(
                accepted: false,
                message: "所属终端未配对，请在 iPhone 多终端设置中核对",
                runId: nil,
                conversationId: nil
            )
        }
        let normalizedRequestId = requestId.lowercased()
        let result = await targetSlot.sendCloudDialogueMessage(
            text: text,
            requestId: normalizedRequestId
        )
        switch result {
        case .success(let receipt):
            let primaryId = receipt.workItemIds.first ?? receipt.requestId
            return WatchRemoteDispatchOutcome(
                accepted: true,
                message: origin == .mac ? "已发送到 Mac" : "已发送到云端",
                runId: "remote:\(origin.rawValue):\(primaryId)",
                conversationId: receipt.conversationId ?? targetSlot.cloudDialogueConversationId,
                deliveryUnknown: false
            )
        case .failure(let error):
            let isDeterministic = MacGatewayStore.isDeterministicNonExecutionError(error)
            let friendly = targetSlot.cloudDialogueFriendlyErrorMessage(for: error)
            return WatchRemoteDispatchOutcome(
                accepted: false,
                message: friendly.isEmpty ? "远端发送失败，请稍后重试" : friendly,
                runId: nil,
                conversationId: targetSlot.cloudDialogueConversationId,
                deliveryUnknown: !isDeterministic
            )
        }
    }

    func replyToRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> WatchRemoteDispatchOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return WatchRemoteDispatchOutcome(
                accepted: false,
                message: "请输入问题",
                runId: nil,
                conversationId: conversationId
            )
        }
        guard let targetSlot = pairedSlot(for: origin)?.slot else {
            return WatchRemoteDispatchOutcome(
                accepted: false,
                message: "所属终端未配对，请在 iPhone 多终端设置中核对",
                runId: nil,
                conversationId: nil
            )
        }
        let normalizedRequestId = requestId.lowercased()
        let result: Result<MacGatewayCloudDialogueReceipt, Error>
        if let workItemId, !workItemId.isEmpty {
            result = await targetSlot.sendCloudWorkItemInput(
                workItemId: workItemId,
                text: trimmed,
                requestId: normalizedRequestId,
                conversationId: conversationId
            )
        } else {
            result = await targetSlot.sendCloudDialogueMessage(
                text: trimmed,
                requestId: normalizedRequestId,
                conversationId: conversationId
            )
        }
        switch result {
        case .success(let receipt):
            let primaryId = receipt.workItemIds.first ?? workItemId ?? receipt.requestId
            return WatchRemoteDispatchOutcome(
                accepted: true,
                message: origin == .mac ? "已发送到 Mac" : "已发送到云端",
                runId: "remote:\(origin.rawValue):\(primaryId)",
                conversationId: receipt.conversationId ?? conversationId ?? targetSlot.cloudDialogueConversationId,
                deliveryUnknown: false
            )
        case .failure(let error):
            let isDeterministic = MacGatewayStore.isDeterministicNonExecutionError(error)
            let friendly = targetSlot.cloudDialogueFriendlyErrorMessage(for: error)
            return WatchRemoteDispatchOutcome(
                accepted: false,
                message: friendly.isEmpty ? "远端发送失败，请稍后重试" : friendly,
                runId: nil,
                conversationId: conversationId ?? targetSlot.cloudDialogueConversationId,
                deliveryUnknown: !isDeterministic
            )
        }
    }

    func resolveApproval(
        origin: WatchExecutionOrigin,
        sessionKey: String,
        toolCallId: String,
        allow: Bool
    ) async -> (accepted: Bool, message: String) {
        guard let targetSlot = pairedSlot(for: origin)?.slot,
              let card = targetSlot.activeMacApprovalCardItems().first(where: {
                  $0.sessionKey == sessionKey && $0.toolCallId == toolCallId
              }) else {
            return (false, "这个确认步骤已失效")
        }

        // L3 redline enforcement at execution boundary: high-risk / local-only
        // approvals can NEVER be approved remotely from Watch.
        if allow {
            let isL3 = card.riskTier == .l3
                || card.requiresLocalApproval
                || card.highRisk
                || targetSlot.requiresLocalApprovalOnly(sessionKey: sessionKey, toolCallId: toolCallId)
                || targetSlot.isKnownHighRiskApproval(sessionKey: sessionKey, toolCallId: toolCallId)
            if isL3 {
                return (false, "高危操作请在 iPhone 或 Mac 上核对批准")
            }
            let rawBody = Self.rawApprovalBody(summary: card.summary, preview: card.effectivePreviewText)
            guard WatchTaskSnapshotBuilder.isReadableInFullOnWatch(rawBody) else {
                return (false, "请求无法在手表完整阅读，请去 iPhone 处理")
            }
        }

        // Use `.notification` trust context so L1/L2 decisions work from Watch
        // without requiring iPhone foreground biometrics, while L3 fails closed.
        let ok = await targetSlot.decide(
            sessionKey: sessionKey,
            toolCallId: toolCallId,
            allow: allow,
            source: .notification,
            role: targetSlot.endpointRole
        )
        if ok {
            return (true, allow ? "已允许" : "已拒绝")
        }
        return (false, targetSlot.notice?.text ?? "操作未能完成，请在 iPhone 查看")
    }

    func submitAskUserReply(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        conversationId: String?,
        text: String,
        requestId: String
    ) async -> (accepted: Bool, message: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, "回答不能为空")
        }
        guard let targetSlot = pairedSlot(for: origin)?.slot else { return (false, "所属终端已取消配对") }
        let normalizedRequestId = requestId.lowercased()
        let result: Result<MacGatewayCloudDialogueReceipt, Error>
        if let workItemId, !workItemId.isEmpty {
            result = await targetSlot.sendCloudWorkItemInput(
                workItemId: workItemId,
                text: trimmed,
                requestId: normalizedRequestId,
                conversationId: conversationId
            )
        } else {
            result = await targetSlot.sendCloudDialogueMessage(
                text: trimmed,
                requestId: normalizedRequestId,
                conversationId: conversationId
            )
        }
        switch result {
        case .success:
            return (true, "已提交回答")
        case .failure(let error):
            return (false, targetSlot.cloudDialogueFriendlyErrorMessage(for: error))
        }
    }

    func cancelRemoteTask(
        origin: WatchExecutionOrigin,
        workItemId: String?,
        requestId: String?
    ) async -> (accepted: Bool, message: String) {
        guard let targetSlot = pairedSlot(for: origin)?.slot else { return (false, "所属终端已取消配对") }
        if let workItemId, !workItemId.isEmpty {
            if targetSlot.cloudDialogueProgressByWorkItem[workItemId] != nil {
                switch await targetSlot.stopCloudWorkItem(workItemId: workItemId) {
                case .success: return (true, "已请求停止")
                case .failure(let error): return (false, targetSlot.cloudDialogueFriendlyErrorMessage(for: error))
                }
            }
            if targetSlot.cloudTasks.contains(where: { $0.workItemId == workItemId && $0.canCancel }) {
                let cancelled = await targetSlot.cancelCloudTask(workItemId: workItemId)
                return cancelled ? (true, "已取消") : (false, "取消未获确认，请在 iPhone 查看")
            }
        }
        if let requestId, !requestId.isEmpty {
            let cancelled = await targetSlot.cancelPendingMacSubmission(requestId: requestId, workItemId: workItemId)
            return cancelled ? (true, "已取消") : (false, "当前任务无法从手表取消")
        }
        return (false, "当前任务不支持从手表取消")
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

    // MARK: - Projection builders

    private static func rawApprovalBody(summary: String, preview: String?) -> String {
        let parts = [
            summary.trimmingCharacters(in: .whitespacesAndNewlines),
            preview?.trimmingCharacters(in: .whitespacesAndNewlines)
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: "\n")
    }

    private func collectRemoteTasks(from onlineSlots: [PairedSlot]) -> [WatchRemoteTaskProjection] {
        guard !onlineSlots.isEmpty else { return [] }
        var tasks: [WatchRemoteTaskProjection] = []
        var seenRunIds = Set<String>()
        var seenWorkItems = Set<String>()

        func appendIfUnique(_ task: WatchRemoteTaskProjection) {
            guard seenRunIds.insert(task.runId).inserted else { return }
            if let workItemId = task.workItemId, !workItemId.isEmpty {
                let key = "\(task.origin.rawValue):\(workItemId)"
                guard seenWorkItems.insert(key).inserted else { return }
            }
            tasks.append(task)
        }

        // 1. Highest priority across all paired slots: pending approvals (L1/L2/L3).
        for entry in onlineSlots {
            for card in entry.slot.activeMacApprovalCardItems() {
                let isL3 = card.riskTier == .l3 || card.requiresLocalApproval || card.highRisk
                    || entry.slot.isKnownHighRiskApproval(sessionKey: card.sessionKey, toolCallId: card.toolCallId)
                let watchRisk: WatchRiskLevel = switch card.riskTier {
                case .l1: card.highRisk ? .high : .low
                case .l2: card.highRisk ? .high : .medium
                case .l3: .high
                }
                let rawBody = Self.rawApprovalBody(summary: card.summary, preview: card.effectivePreviewText)
                let isBodyComplete = WatchTaskSnapshotBuilder.isReadableInFullOnWatch(rawBody)
                let decisionBody = isBodyComplete
                    ? rawBody
                    : (WatchTaskText.clipped(rawBody, maxLength: WatchTaskSnapshotBuilder.maxWatchReadableApprovalLength) ?? card.tool)
                let decision = WatchRemotePendingDecision(
                    id: card.id,
                    origin: entry.origin,
                    hostName: entry.hostName,
                    kind: .approval(sessionKey: card.sessionKey, toolCallId: card.toolCallId, tool: card.tool),
                    title: card.tool,
                    body: decisionBody,
                    riskLevel: watchRisk,
                    localApprovalOnly: isL3,
                    workItemId: card.workItemId,
                    conversationId: card.conversationId,
                    isBodyComplete: isBodyComplete
                )
                let updatedAt = entry.slot.boardItems.first(where: {
                    $0.approval?.sessionKey == card.sessionKey && $0.approval?.toolCallId == card.toolCallId
                })?.updatedAt ?? Date()
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):approval:\(card.toolCallId)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: card.workItemId,
                    sessionKey: card.sessionKey,
                    conversationId: card.conversationId,
                    phase: "waitingForUser",
                    headline: WatchTaskText.singleLine(card.summary, maxLength: 60) ?? card.tool,
                    detail: isL3 ? "高危审批 · 需在主机核对" : "等你确认 · \(card.tool)",
                    summary: nil,
                    updatedAt: updatedAt,
                    isLive: true,
                    needsAttention: true,
                    canCancel: false,
                    decision: decision
                ))
            }
        }

        // 2. Waiting-for-reply items on board (e.g. ask_user / session waiting for user reply).
        for entry in onlineSlots {
            for waitingBoardItem in entry.slot.needsYouItems where waitingBoardItem.waitingForReply {
                let decision = WatchRemotePendingDecision(
                    id: "remote-reply:\(waitingBoardItem.id)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    kind: .askUser(options: []),
                    title: "需要你的回复",
                    body: WatchTaskText.clipped("\(waitingBoardItem.title)\n\(waitingBoardItem.detail)", maxLength: 240)
                        ?? waitingBoardItem.title,
                    riskLevel: .low,
                    localApprovalOnly: false,
                    workItemId: nil,
                    conversationId: waitingBoardItem.conversationId
                )
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):\(waitingBoardItem.id)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: nil,
                    sessionKey: waitingBoardItem.sessionKey,
                    conversationId: waitingBoardItem.conversationId,
                    phase: "waitingForUser",
                    headline: waitingBoardItem.title,
                    detail: waitingBoardItem.detail,
                    summary: nil,
                    updatedAt: waitingBoardItem.updatedAt,
                    isLive: true,
                    needsAttention: true,
                    canCancel: false,
                    decision: decision
                ))
            }
        }

        // 3. Live Cloud/Mac Dialogue work items.
        for entry in onlineSlots {
            for liveProgress in entry.slot.liveCloudDialogueProgressItems {
                let latestEvent = entry.slot.cloudDialogueEvents.last(where: { $0.workItemId == liveProgress.workItemId })
                let updatedAt = latestEvent.flatMap { entry.slot.cloudDialogueFirstSeenAtByEventId[$0.id] } ?? Date()
                let latestExcerpt = latestEvent.flatMap { event -> String? in
                    let text = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : WatchTaskText.clipped(text, maxLength: 160)
                }
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):\(liveProgress.workItemId)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: liveProgress.workItemId,
                    sessionKey: nil,
                    conversationId: liveProgress.conversationId,
                    phase: liveProgress.needsOutcomeUnknownAction ? "waitingForUser" : "running",
                    headline: WatchTaskText.singleLine(liveProgress.topicId, maxLength: 60)
                        ?? (entry.origin == .mac ? "Mac 任务" : "云端任务"),
                    detail: liveProgress.displaySingleLine,
                    summary: latestExcerpt,
                    updatedAt: updatedAt,
                    isLive: true,
                    needsAttention: liveProgress.needsOutcomeUnknownAction,
                    canCancel: liveProgress.isLive && !liveProgress.isStopRequested && !liveProgress.needsOutcomeUnknownAction,
                    decision: nil
                ))
            }
        }

        // 4. Active native Cloud/Mac tasks (`/v2/work-items`).
        for entry in onlineSlots {
            for activeCloudTask in entry.slot.cloudTasks where activeCloudTask.workItemId != nil && !activeCloudTask.isTerminal {
                let item = activeCloudTask.effectiveWorkItem
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):\(activeCloudTask.workItemId ?? activeCloudTask.requestId)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: activeCloudTask.workItemId,
                    sessionKey: nil,
                    conversationId: item?.conversationId,
                    phase: item?.state == .waiting ? "waitingForUser" : "running",
                    headline: activeCloudTask.displayTitle,
                    detail: activeCloudTask.summaryLine,
                    summary: nil,
                    updatedAt: activeCloudTask.updatedAt,
                    isLive: true,
                    needsAttention: item?.state == .waiting,
                    canCancel: activeCloudTask.canCancel,
                    decision: nil
                ))
            }
        }

        // 5. Running board items.
        for entry in onlineSlots {
            for runningBoard in entry.slot.boardItems where runningBoard.column == .running {
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):\(runningBoard.id)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: nil,
                    sessionKey: runningBoard.sessionKey,
                    conversationId: runningBoard.conversationId,
                    phase: "running",
                    headline: runningBoard.title,
                    detail: runningBoard.detail,
                    summary: nil,
                    updatedAt: runningBoard.updatedAt,
                    isLive: true,
                    needsAttention: false,
                    canCancel: false,
                    decision: nil
                ))
            }
        }

        // 6. Recent idle/terminal remote tasks so paired Cloud/Mac agents remain visible and replyable.
        for entry in onlineSlots {
            var idleAddedForSlot = 0
            for record in entry.slot.cloudTasks where record.isTerminal {
                guard let item = record.effectiveWorkItem else { continue }
                let phase = item.state == .failed ? "failed" : "completed"
                let excerpt = record.detail?.resultMarkdown ?? record.detail?.failure ?? item.progress ?? item.state.displayTitle
                let beforeCount = tasks.count
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):task:\(item.id)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: item.id,
                    sessionKey: nil,
                    conversationId: item.conversationId,
                    phase: phase,
                    headline: WatchTaskText.singleLine(record.displayTitle, maxLength: 60) ?? entry.hostName,
                    detail: nil,
                    summary: WatchTaskText.clipped(excerpt, maxLength: 160),
                    updatedAt: item.updatedAtDate,
                    isLive: false,
                    needsAttention: false,
                    canCancel: false,
                    decision: nil
                ))
                if tasks.count > beforeCount {
                    idleAddedForSlot += 1
                    if idleAddedForSlot >= 2 { break }
                }
            }
            if idleAddedForSlot == 0,
               let latestReply = entry.slot.cloudDialogueEvents.last(where: {
                   ($0.kind == .taskResult || $0.kind == .assistantReply)
                       && !$0.isUpfrontAcknowledgement
                       && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
               }) {
                let phase = latestReply.outcome == .failed ? "failed" : "completed"
                appendIfUnique(WatchRemoteTaskProjection(
                    runId: "remote:\(entry.origin.rawValue):dialogue:\(latestReply.id)",
                    origin: entry.origin,
                    hostName: entry.hostName,
                    workItemId: latestReply.workItemId,
                    sessionKey: nil,
                    conversationId: latestReply.conversationId ?? entry.slot.cloudDialogueConversationId,
                    phase: phase,
                    headline: entry.hostName,
                    detail: nil,
                    summary: WatchTaskText.clipped(latestReply.text, maxLength: 160),
                    updatedAt: entry.slot.cloudDialogueFirstSeenAtByEventId[latestReply.id] ?? Date(),
                    isLive: false,
                    needsAttention: false,
                    canCancel: false,
                    decision: nil
                ))
            }
        }

        return Array(tasks.prefix(8))
    }

    private func buildRecentActivities(from slots: [PairedSlot]) -> [WatchRecentActivity] {
        var activities: [WatchRecentActivity] = []
        var seen = Set<String>()

        for entry in slots {
            let origin = entry.origin
            let targetSlot = entry.slot

            for record in targetSlot.cloudTasks where record.isTerminal {
                guard let item = record.effectiveWorkItem else { continue }
                let id = "remote:\(origin.rawValue):task:\(item.id)"
                guard seen.insert(id).inserted else { continue }
                let phase: String = switch item.state {
                case .completed: "completed"
                case .failed: "failed"
                case .cancelled: "cancelled"
                default: "completed"
                }
                let rawSummary = record.detail?.resultMarkdown
                    ?? record.detail?.failure
                    ?? item.progress
                    ?? item.state.displayTitle
                activities.append(WatchRecentActivity(
                    id: id,
                    runId: id,
                    conversationId: item.conversationId,
                    kind: "workflow",
                    phase: phase,
                    title: WatchTaskText.singleLine(record.displayTitle, maxLength: 80) ?? (origin == .mac ? "Mac 任务" : "云端任务"),
                    resultTitle: nil,
                    summary: WatchTaskText.clipped(rawSummary, maxLength: 280) ?? item.state.displayTitle,
                    updatedAt: item.updatedAtDate,
                    origin: origin
                ))
            }

            var dialogueCountForSlot = 0
            for event in targetSlot.cloudDialogueEvents.reversed()
            where (event.kind == .taskResult || event.kind == .assistantReply) && !event.isUpfrontAcknowledgement {
                let trimmed = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let id = "remote:\(origin.rawValue):event:\(event.id)"
                guard seen.insert(id).inserted else { continue }
                let phase = event.outcome == .failed ? "failed" : event.outcome == .cancelled ? "cancelled" : "completed"
                let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                activities.append(WatchRecentActivity(
                    id: id,
                    runId: id,
                    conversationId: event.conversationId,
                    kind: event.kind == .taskResult ? "workflow" : "response",
                    phase: phase,
                    title: WatchTaskText.singleLine(firstLine, maxLength: 60) ?? (origin == .mac ? "Mac 回复" : "云端回复"),
                    resultTitle: nil,
                    summary: WatchTaskText.clipped(trimmed, maxLength: 280) ?? "",
                    updatedAt: targetSlot.cloudDialogueFirstSeenAtByEventId[event.id] ?? Date(),
                    origin: origin
                ))
                dialogueCountForSlot += 1
                if dialogueCountForSlot >= 8 { break }
            }

            for item in targetSlot.boardItems where item.column == .done {
                let id = "remote:\(origin.rawValue):board:\(item.id)"
                guard seen.insert(id).inserted else { continue }
                activities.append(WatchRecentActivity(
                    id: id,
                    runId: id,
                    conversationId: item.conversationId,
                    kind: "workflow",
                    phase: item.failed ? "failed" : "completed",
                    title: WatchTaskText.singleLine(item.title, maxLength: 80) ?? item.title,
                    resultTitle: nil,
                    summary: WatchTaskText.clipped(item.detail, maxLength: 280) ?? "",
                    updatedAt: item.updatedAt,
                    origin: origin
                ))
            }
        }

        return Array(activities.sorted {
            if $0.updatedAt == $1.updatedAt { return $0.id < $1.id }
            return $0.updatedAt > $1.updatedAt
        }.prefix(8))
    }
}

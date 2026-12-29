import Foundation
import os
import SwiftUI

// MARK: - Stage 2-B Unified Timeline Mac Delegation & Approval Projections

enum MacDelegationAttributionBadge: String, Equatable, Sendable {
    case running
    case awaitingMacApproval
    case completed
    case outcomeUnknown
    case failed
    case cancelled

    case followup
    case retried
    case trackingEnded

    var label: LocalizedStringKey {
        switch self {
        case .followup: return "Mac 任务补充"
        case .retried: return "已发起重试"
        case .trackingEnded: return "已取消回执跟踪"
        case .running:
            return "Mac 执行中"
        case .awaitingMacApproval:
            return "等待 Mac 确认"
        case .completed:
            return "Mac 已完成"
        case .outcomeUnknown:
            return "结果待确认"
        case .failed:
            return "Mac 执行失败"
        case .cancelled:
            return "Mac 已取消"
        }
    }

    func label(for role: MacGatewayEndpointRole) -> String {
        switch role {
        case .cloud:
            switch self {
            case .followup: return IOSAppLocalization.string("云端任务补充", defaultValue: "云端任务补充")
            case .retried: return IOSAppLocalization.string("已发起重试", defaultValue: "已发起重试")
            case .trackingEnded: return IOSAppLocalization.string("已取消回执跟踪", defaultValue: "已取消回执跟踪")
            case .running: return IOSAppLocalization.string("云端执行中", defaultValue: "云端执行中")
            case .awaitingMacApproval: return IOSAppLocalization.string("等待云端确认", defaultValue: "等待云端确认")
            case .completed: return IOSAppLocalization.string("云端已完成", defaultValue: "云端已完成")
            case .outcomeUnknown: return IOSAppLocalization.string("结果待确认", defaultValue: "结果待确认")
            case .failed: return IOSAppLocalization.string("云端执行失败", defaultValue: "云端执行失败")
            case .cancelled: return IOSAppLocalization.string("云端已取消", defaultValue: "云端已取消")
            }
        case .mac:
            switch self {
            case .followup: return IOSAppLocalization.string("Mac 任务补充", defaultValue: "Mac 任务补充")
            case .retried: return IOSAppLocalization.string("已发起重试", defaultValue: "已发起重试")
            case .trackingEnded: return IOSAppLocalization.string("已取消回执跟踪", defaultValue: "已取消回执跟踪")
            case .running: return IOSAppLocalization.string("Mac 执行中", defaultValue: "Mac 执行中")
            case .awaitingMacApproval: return IOSAppLocalization.string("等待 Mac 确认", defaultValue: "等待 Mac 确认")
            case .completed: return IOSAppLocalization.string("Mac 已完成", defaultValue: "Mac 已完成")
            case .outcomeUnknown: return IOSAppLocalization.string("结果待确认", defaultValue: "结果待确认")
            case .failed: return IOSAppLocalization.string("Mac 执行失败", defaultValue: "Mac 执行失败")
            case .cancelled: return IOSAppLocalization.string("Mac 已取消", defaultValue: "Mac 已取消")
            }
        }
    }
}

enum MacApprovalRiskTier: String, Equatable, Sendable {
    case l1 = "L1"
    case l2 = "L2"
    case l3 = "L3"

    var badgeText: String {
        switch self {
        case .l1: return IOSAppLocalization.string("L1 只读确认", defaultValue: "L1 只读确认")
        case .l2: return IOSAppLocalization.string("L2 变更审批", defaultValue: "L2 变更审批")
        case .l3: return IOSAppLocalization.string("L3 高危审批", defaultValue: "L3 高危审批")
        }
    }

    static func resolve(rawLevel: String?, highRisk: Bool, requiresLocalApproval: Bool) -> MacApprovalRiskTier {
        if requiresLocalApproval { return .l3 }
        if let normalized = rawLevel?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            if normalized.contains("L3") || normalized == "3" || normalized == "HIGH" { return .l3 }
            if normalized.contains("L2") || normalized == "2" || normalized == "MEDIUM" { return .l2 }
            if normalized.contains("L1") || normalized == "1" || normalized == "LOW" { return .l1 }
        }
        return highRisk ? .l3 : .l2
    }
}

/// Unified read-only approval card payload consumed by the half-sheet Diff approval sheet,
/// the unified chat timeline, and the Mac task board.
struct MacGatewayApprovalCardItem: Identifiable, Equatable, Sendable {
    var id: String { "\(endpointRole.rawValue)::\(sessionKey)::\(toolCallId)" }
    var endpointRole: MacGatewayEndpointRole = .cloud
    var sessionKey: String
    var toolCallId: String
    var tool: String
    var summary: String
    var detail: String?
    var diffPreview: String?
    var targetDeviceName: String
    var highRisk: Bool
    var requiresLocalApproval: Bool
    var riskTier: MacApprovalRiskTier
    var workItemId: String?
    var conversationId: String?

    var effectivePreviewText: String? {
        if let diff = diffPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !diff.isEmpty {
            return diff
        }
        if let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            return detail
        }
        return nil
    }

    init(
        sessionKey: String,
        toolCallId: String,
        tool: String,
        summary: String,
        detail: String? = nil,
        diffPreview: String? = nil,
        targetDeviceName: String,
        highRisk: Bool = true,
        requiresLocalApproval: Bool = false,
        riskLevel: String? = nil,
        workItemId: String? = nil,
        conversationId: String? = nil,
        endpointRole: MacGatewayEndpointRole = .cloud
    ) {
        self.endpointRole = endpointRole
        self.sessionKey = sessionKey
        self.toolCallId = toolCallId
        self.tool = tool
        self.summary = summary
        self.detail = detail
        self.diffPreview = diffPreview
        self.targetDeviceName = targetDeviceName
        self.highRisk = highRisk
        self.requiresLocalApproval = requiresLocalApproval
        self.riskTier = MacApprovalRiskTier.resolve(
            rawLevel: riskLevel,
            highRisk: highRisk,
            requiresLocalApproval: requiresLocalApproval
        )
        // Stage 2-A identifies worker approvals as amber:wi:<work item>:<approval UUID>.
        let prefix = "amber:wi:"
        let workerKey = sessionKey.dropFirst(prefix.count)
        if let workItemId, !workItemId.isEmpty {
            self.workItemId = workItemId
        } else if sessionKey.hasPrefix(prefix), let separator = workerKey.lastIndex(of: ":"),
                  separator != workerKey.startIndex,
                  UUID(uuidString: String(workerKey[workerKey.index(after: separator)...])) != nil {
            self.workItemId = String(workerKey[..<separator])
        }
        self.conversationId = conversationId
    }

    init(
        approval: MacGatewayBoardItem.Approval,
        title: String?,
        fallbackDeviceName: String,
        endpointRole: MacGatewayEndpointRole = .cloud
    ) {
        let resolvedSummary = approval.summary?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? approval.tool
        self.init(
            sessionKey: approval.sessionKey,
            toolCallId: approval.toolCallId,
            tool: approval.tool,
            summary: resolvedSummary,
            detail: approval.detail,
            diffPreview: approval.diffPreview,
            targetDeviceName: approval.targetDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? fallbackDeviceName,
            highRisk: approval.highRisk,
            requiresLocalApproval: approval.requiresLocalApproval,
            riskLevel: approval.riskLevel,
            workItemId: approval.workItemId,
            conversationId: approval.conversationId,
            endpointRole: endpointRole
        )
    }
}

/// Equatable lightweight projection of a remote-delegated run displayed inside the unified chat timeline.
struct MacDelegatedTimelineRun: Identifiable, Equatable, Sendable {
    var id: String
    var endpointRole: MacGatewayEndpointRole = .mac
    var endpointName: String? = nil
    var requestId: String?
    var workItemId: String?
    var conversationId: String?
    var promptText: String
    var badge: MacDelegationAttributionBadge
    var statusLine: String
    var resultText: String?
    var sourceAnnotations: [String]
    var isReceiptUnconfirmed: Bool
    var isOutcomeUnknown: Bool
    var pendingApproval: MacGatewayApprovalCardItem?
    var lastError: String?
    var isBusy: Bool
    var canFollowup: Bool
    var canStop: Bool
    var sortSeq: Int64
    var timelineDate: Date? = nil

    var canDismissCard: Bool {
        guard !isBusy, !isReceiptUnconfirmed, !isOutcomeUnknown, pendingApproval == nil else {
            return false
        }
        switch badge {
        case .failed, .completed, .cancelled, .retried, .trackingEnded:
            return true
        case .running, .followup, .awaitingMacApproval, .outcomeUnknown:
            return false
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension MacGatewayStore {
    /// Returns the latest live, stoppable workItemId delegated from `conversationId` on this endpoint slot.
    func latestStoppableUnifiedWorkItemId(for conversationId: String?) -> String? {
        guard let targetConversationId = Self.nonEmptyTrimmed(conversationId) else { return nil }
        let inactive = dialogueInactivity()
        return cloudDialogueProgressByWorkItem.values
            .filter { progress in
                guard progress.isLive,
                      !progress.isStopRequested,
                      !progress.needsOutcomeUnknownAction,
                      !progress.workItemId.hasPrefix("topic:"),
                      let progressConvId = Self.nonEmptyTrimmed(progress.conversationId) else {
                    return false
                }
                return progressConvId.caseInsensitiveCompare(targetConversationId) == .orderedSame
                    && cloudDialogueWorkItemAcceptsInput(progress.workItemId, excluding: inactive.work)
            }
            .max(by: { $0.lastEventSeq < $1.lastEventSeq })?
            .workItemId
    }

    func hasInFlightStopWorkItemRequest(forConversationId conversationId: String) -> Bool {
        cloudDialogueSubmissions.contains {
            $0.kind == .stopWorkItem && busyCloudDialogueRequestIds.contains($0.requestId)
                && ($0.conversationId ?? cloudMainConversationScope).caseInsensitiveCompare(conversationId) == .orderedSame
        }
    }

    /// Explicit single-owner delegation to the paired Mac from the unified main timeline.
    /// Always sends `X-Amber-Dialogue-Version: 1` with a stable `conversationId`.
    /// On weak network or missing receipt, preserves the pending submission for explicit recheck/cancel
    /// and NEVER silently falls back to local execution.
    @discardableResult
    func delegateToMacInUnifiedTimeline(
        text: String,
        conversationId: String,
        requestId: String = UUID().uuidString.lowercased(),
        targetWorkItemId: String? = nil,
        attachments: [MacGatewayDialogueAttachmentInput]? = nil
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        let normalizedConversationId = Self.nonEmptyTrimmed(conversationId)
        guard let normalizedConversationId else {
            return .failure(MacGatewayError.server(localized("缺少稳定的会话标识，无法派发给 Mac")))
        }
        markScopedConversationDelegated(normalizedConversationId)
        if let targetWorkItemId = Self.nonEmptyTrimmed(targetWorkItemId) {
            return await sendCloudWorkItemInput(
                workItemId: targetWorkItemId,
                text: text,
                requestId: requestId,
                conversationId: normalizedConversationId,
                isUnifiedDelegation: true,
                attachments: attachments
            )
        }
        return await sendCloudDialogueMessage(
            text: text,
            requestId: requestId,
            conversationId: normalizedConversationId,
            isUnifiedDelegation: true,
            attachments: attachments
        )
    }

    /// Explicit recovery action for a weak-network / receipt-missing Mac delegation:
    /// checks the server receipt, polls dialogue events, and if needed rechecks the work item.
    @discardableResult
    func recheckPendingMacSubmission(
        requestId: String?,
        workItemId: String?
    ) async -> Result<Void, Error> {
        var lastError: Error?
        if let requestId = Self.nonEmptyTrimmed(requestId) {
            if case .failure(let error) = await refreshCloudDialogueReceipt(requestId: requestId) {
                if case MacGatewayError.unauthorized = error { return .failure(error) }
                lastError = error
            }
        }
        if case .failure(let error) = await pollCloudDialogueEvents(reconcileSubmissions: false) {
            if case MacGatewayError.unauthorized = error { return .failure(error) }
            lastError = error
        }
        if let workItemId = Self.nonEmptyTrimmed(workItemId),
           cloudDialogueProgressByWorkItem[workItemId]?.needsOutcomeUnknownAction == true {
            if case .failure(let error) = await recheckOutcomeUnknownCloudWorkItem(workItemId: workItemId) {
                if case MacGatewayError.unauthorized = error { return .failure(error) }
                lastError = error
            }
        }
        if let lastError,
           let requestId = Self.nonEmptyTrimmed(requestId),
           cloudDialogueSubmissions.first(where: { $0.requestId == requestId })?.isAwaitingReceiptConfirmation == true {
            return .failure(lastError)
        }
        if let requestId, cloudDialogueReceipts[requestId] != nil {
            startCloudDialoguePollingIfNeeded()
        }
        return .success(())
    }

    /// Explicit cancel action for a Mac delegation (running work item or unconfirmed weak-network submission).
    /// Never silently falls back to local execution.
    @discardableResult
    func cancelPendingMacSubmission(
        requestId: String?,
        workItemId: String?
    ) async -> Bool {
        guard let requestId, var submission = cloudDialogueSubmissions.first(where: { $0.requestId == requestId }) else {
            return false
        }
        if submission.isAbandoned { return true }
        guard !busyCloudDialogueRequestIds.contains(requestId) else { return false }

        if submission.kind == .mainMessage {
            if submission.isAwaitingReceiptConfirmation {
                // A lost response can conceal a running task. Resolve its id before sending stop.
                let lookup = await refreshCloudDialogueReceipt(requestId: requestId)
                if case .failure(let error) = lookup, !Self.isReceiptNotFoundError(error) {
                    return false
                }
                guard let current = cloudDialogueSubmissions.first(where: { $0.requestId == requestId }) else { return false }
                submission = current
            }
            let targets = Set((submission.receipt?.workItemIds ?? []) + [workItemId].compactMap { $0 })
            for target in targets {
                if cloudDialogueProgressByWorkItem[target]?.isLive == false { continue }
                let stop = cloudDialogueSubmissions.first { $0.kind == .stopWorkItem && $0.workItemId == target }
                if stop?.receipt != nil { continue }
                let stopId = stop?.requestId ?? UUID().uuidString.lowercased()
                guard !busyCloudDialogueRequestIds.contains(stopId),
                      case .success = await stopCloudWorkItem(workItemId: target, requestId: stopId,
                                                             conversationId: submission.conversationId) else { return false }
            }
            if !targets.isEmpty { return true }
        }
        // Without an execution id (or for a follow-up) cancel only local receipt tracking.
        guard let index = cloudDialogueSubmissions.firstIndex(where: { $0.requestId == requestId }) else { return false }
        guard let connection else { return false }
        return stageDialogueIntent(requestID: requestId, connection: connection) {
            cloudDialogueSubmissions[index].isAbandoned = true
            cloudDialogueSubmissions[index].updatedAt = Date()
        } == nil
    }

    /// Routes an explicit unified-timeline delegation to either the `.cloud` or `.mac` paired slot.
    @discardableResult
    func delegateInUnifiedTimeline(
        to role: MacGatewayEndpointRole,
        text: String,
        conversationId: String,
        requestId: String = UUID().uuidString.lowercased(),
        targetWorkItemId: String? = nil,
        attachments: [MacGatewayDialogueAttachmentInput]? = nil
    ) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        await slot(for: role).delegateToMacInUnifiedTimeline(
            text: text,
            conversationId: conversationId,
            requestId: requestId,
            targetWorkItemId: targetWorkItemId,
            attachments: attachments
        )
    }

    /// Aggregates active approval cards across both paired Cloud and Mac slots.
    func allActiveApprovalCardItems(for conversationId: String? = nil) -> [MacGatewayApprovalCardItem] {
        var merged = activeMacApprovalCardItems(for: conversationId)
        if let macSlot, macSlot.connection != nil {
            merged.append(contentsOf: macSlot.activeMacApprovalCardItems(for: conversationId))
        }
        return merged
    }

    /// Dismisses a terminal run on its owning endpoint. A concrete work item is
    /// independent of other work items dispatched by the same request.
    /// Non-terminal, busy, receipt-unconfirmed, outcome-unknown, or approval-waiting runs are never dismissed.
    @discardableResult
    func dismissUnifiedDelegatedRun(_ run: MacDelegatedTimelineRun) -> Bool {
        guard run.canDismissCard else { return false }
        let targetSlot = slot(for: run.endpointRole)
        if targetSlot !== self {
            return targetSlot.dismissUnifiedDelegatedRun(run)
        }
        // The displayed timeout may predate a new server update.
        if run.badge == .trackingEnded, let conversationId = run.conversationId,
           let current = unifiedMacDelegatedRuns(for: conversationId, includeDismissed: true).first(where: { $0.id == run.id }),
           !current.canDismissCard { return false }
        var keys = [run.id]
        if let workKey = singleWorkKey(forSubmissionCard: run) { keys.append(workKey) }
        recordDismissedUnifiedRunKeys(keys)
        if connection != nil {
            persistCloudDialogueState()
        }
        return true
    }

    /// Returns whether a terminal unified-timeline run has been explicitly dismissed on its owning slot.
    /// Active, non-terminal, or approval-waiting runs always return `false`.
    func isUnifiedDelegatedRunDismissed(_ run: MacDelegatedTimelineRun) -> Bool {
        guard run.canDismissCard else { return false }
        let targetSlot = slot(for: run.endpointRole)
        if targetSlot !== self {
            return targetSlot.isUnifiedDelegatedRunDismissed(run)
        }
        let dismissed = dismissedUnifiedMacRunIds
        guard !dismissed.isEmpty else { return false }
        if dismissed.contains(run.id) { return true }
        if let workKey = singleWorkKey(forSubmissionCard: run), dismissed.contains(workKey) { return true }
        // A terminal card may have been closed before its main request had a work item.
        if let workItemId = run.workItemId,
           run.id == Self.dismissedWorkRunKey(role: endpointRole, workItemId: workItemId),
           let requestId = run.requestId {
            return dismissed.contains(Self.dismissedSubmissionRunKey(role: endpointRole, requestId: requestId))
        }
        return false
    }

    private func singleWorkKey(forSubmissionCard run: MacDelegatedTimelineRun) -> String? {
        guard let requestId = run.requestId,
              run.id == Self.dismissedSubmissionRunKey(role: endpointRole, requestId: requestId),
              let workItemId = run.workItemId,
              let submission = cloudDialogueSubmissions.first(where: { $0.requestId == requestId }),
              submission.kind == .mainMessage,
              (submission.receipt?.workItemIds.count ?? 0) <= 1 else { return nil }
        return Self.dismissedWorkRunKey(role: endpointRole, workItemId: workItemId)
    }

    private func recordDismissedUnifiedRunKeys(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        var combined = dismissedUnifiedMacRunIdOrder.filter { dismissedUnifiedMacRunIds.contains($0) }
        let inOrder = Set(combined)
        combined.append(contentsOf: dismissedUnifiedMacRunIds.subtracting(inOrder).sorted())
        for key in keys {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            combined.removeAll { $0 == trimmed }
            combined.append(trimmed)
        }
        let bounded = Self.boundedDismissedUnifiedRunIds(
            combined,
            submissions: cloudDialogueSubmissions,
            progressByWorkItem: cloudDialogueProgressByWorkItem,
            events: cloudDialogueEvents
        )
        dismissedUnifiedMacRunIdOrder = bounded
        let nextSet = Set(bounded)
        if nextSet != dismissedUnifiedMacRunIds {
            dismissedUnifiedMacRunIds = nextSet
        }
    }

    func migrateDismissedUnifiedRunKey(fromWorkItemId oldWorkItemId: String, toWorkItemId newWorkItemId: String) {
        let oldKey = Self.dismissedWorkRunKey(role: endpointRole, workItemId: oldWorkItemId)
        guard dismissedUnifiedMacRunIds.contains(oldKey) else { return }
        let newKey = Self.dismissedWorkRunKey(role: endpointRole, workItemId: newWorkItemId)
        dismissedUnifiedMacRunIdOrder.removeAll { $0 == oldKey }
        if dismissedUnifiedMacRunIds.contains(oldKey) {
            dismissedUnifiedMacRunIds.remove(oldKey)
        }
        recordDismissedUnifiedRunKeys([newKey])
    }

    /// Aggregates unified-timeline delegated runs across both paired Cloud and Mac slots,
    /// preserving each card's true endpoint attribution (`.cloud` vs `.mac`).
    func allUnifiedDelegatedRuns(
        for conversationId: String?,
        approvals suppliedApprovals: [MacGatewayApprovalCardItem]? = nil,
        includeDismissed: Bool = false
    ) -> [MacDelegatedTimelineRun] {
        let allApprovals = suppliedApprovals ?? allActiveApprovalCardItems(for: conversationId)
        let cloudApprovals = allApprovals.filter { $0.endpointRole == .cloud }
        var runs = unifiedMacDelegatedRuns(
            for: conversationId,
            approvals: cloudApprovals,
            includeDismissed: includeDismissed
        )
        if let macSlot, macSlot.connection != nil {
            let macApprovals = allApprovals.filter { $0.endpointRole == .mac }
            runs.append(contentsOf: macSlot.unifiedMacDelegatedRuns(
                for: conversationId,
                approvals: macApprovals,
                includeDismissed: includeDismissed
            ))
        }
        return runs.sorted { lhs, rhs in
            if lhs.sortSeq != rhs.sortSeq { return lhs.sortSeq < rhs.sortSeq }
            return lhs.id < rhs.id
        }
    }

    /// Aggregates active approval cards across the slot's board and status sessions,
    /// honoring both declared `requiresLocalApproval` and prior HTTP `403` rejections.
    func activeMacApprovalCardItems(for conversationId: String? = nil) -> [MacGatewayApprovalCardItem] {
        let deviceName = connection?.name ?? endpointRole.displayName
        var items: [MacGatewayApprovalCardItem] = []
        var seenApprovalIds = Set<String>()

        for boardItem in boardItems {
            guard let approval = boardItem.approval else { continue }
            var card = MacGatewayApprovalCardItem(
                approval: approval,
                title: boardItem.title,
                fallbackDeviceName: deviceName,
                endpointRole: endpointRole
            )
            guard seenApprovalIds.insert(card.id).inserted else { continue }
            card.conversationId = card.conversationId ?? boardItem.conversationId
            if requiresLocalApprovalOnly(sessionKey: card.sessionKey, toolCallId: card.toolCallId) {
                card.requiresLocalApproval = true
                card.riskTier = .l3
            }
            items.append(card)
        }

        for session in status?.sessions ?? [] {
            guard session.agent == "amber", let pending = session.pendingApproval else { continue }
            let requiresLocal = pending.requiresLocalApproval || wasRejectedAsLocalOnly(sessionKey: session.key, toolCallId: pending.toolCallId)
            let card = MacGatewayApprovalCardItem(
                sessionKey: session.key,
                toolCallId: pending.toolCallId,
                tool: pending.tool,
                summary: pending.summary?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? session.displayTitle,
                detail: pending.detail,
                diffPreview: pending.diffPreview,
                targetDeviceName: pending.targetDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? deviceName,
                highRisk: pending.highRisk,
                requiresLocalApproval: requiresLocal,
                riskLevel: pending.riskLevel,
                workItemId: pending.workItemId,
                conversationId: pending.conversationId ?? session.conversationId,
                endpointRole: endpointRole
            )
            if seenApprovalIds.insert(card.id).inserted { items.append(card) }
        }

        guard let targetConversationId = Self.nonEmptyTrimmed(conversationId) else {
            return items
        }
        return items.filter { card in
            let ownerId = card.workItemId.flatMap { self.conversationId(forWorkItemId: $0) } ?? card.conversationId
            guard let cardConvId = Self.nonEmptyTrimmed(ownerId) else { return true }
            return cardConvId.caseInsensitiveCompare(targetConversationId) == .orderedSame
        }
    }

    private func delegatedTurnDate(submission: MacGatewayCloudDialoguePersistedSubmission?,
                                   event: MacGatewayCloudDialogueEvent?, taskDate: Date? = nil) -> Date? {
        if let created = submission?.createdAt { return created }
        if let ms = event?.createdAtMs, ms > 0 { return Date(timeIntervalSince1970: Double(ms) / 1_000) }
        let observed = event.flatMap { event -> Date? in
            guard let through = cloudDialogueInitialHistoryThroughSeq, event.seq > through else { return nil }
            return cloudDialogueFirstSeenAtByEventId[event.id]
        }
        return [taskDate, observed, event?.timelineDate, submission?.updatedAt].compactMap { $0 }.min()
    }

    /// Equatable projection of Mac-delegated runs belonging to the given unified conversation timeline.
    /// Includes localized status text. The dock observes this projection outside view evaluation.
    func unifiedMacDelegatedRuns(
        for conversationId: String?,
        approvals suppliedApprovals: [MacGatewayApprovalCardItem]? = nil,
        includeDismissed: Bool = false
    ) -> [MacDelegatedTimelineRun] {
        _ = dismissedUnifiedMacRunIds
        guard let targetConversationId = Self.nonEmptyTrimmed(conversationId) else { return [] }
        let approvals = suppliedApprovals ?? activeMacApprovalCardItems(for: targetConversationId)
        let inactive = dialogueInactivity()
        var runs: [MacDelegatedTimelineRun] = []
        var coveredWorkItemIds = Set<String>()
        var coveredRequestIds = Set<String>()

        // An empty protocol receipt can settle a turn, but must not replace its visible reply.
        func preferredReply(matching matches: (MacGatewayCloudDialogueEvent) -> Bool) -> MacGatewayCloudDialogueEvent? {
            var latestEmpty: MacGatewayCloudDialogueEvent?
            for event in cloudDialogueEvents.reversed() where matches(event) {
                if !event.isEmptyAssistantReply { return event }
                if latestEmpty == nil { latestEmpty = event }
            }
            return latestEmpty
        }

        let matchingProgresses = cloudDialogueProgressByWorkItem.values.filter { progress in
            guard let progressConvId = Self.nonEmptyTrimmed(progress.conversationId) else { return false }
            return progressConvId.caseInsensitiveCompare(targetConversationId) == .orderedSame
        }

        for progress in matchingProgresses {
            coveredWorkItemIds.insert(progress.workItemId)
            let isInactiveWork = inactive.work.contains(progress.workItemId)
            let relatedSubmission = cloudDialogueSubmissions.first { submission in
                submission.kind == .mainMessage && (
                    submission.workItemId == progress.workItemId ||
                    submission.receipt?.workItemIds.contains(progress.workItemId) == true ||
                    ((!isInactiveWork || inactive.requests.contains(submission.requestId)) &&
                        submission.receipt?.topicId == progress.topicId && submission.receipt?.workItemIds.isEmpty == true)
                )
            }
            if let relatedSubmission { coveredRequestIds.insert(relatedSubmission.requestId) }
            let initialUserEvent = cloudDialogueEvents.first { event in
                event.kind == .userMessage && (
                    event.workItemId == progress.workItemId ||
                    (!isInactiveWork && event.workItemId == nil && !progress.topicId.isEmpty && event.topicId == progress.topicId) ||
                    (!isInactiveWork && relatedSubmission != nil && event.causedByRequestId == relatedSubmission?.requestId)
                )
            }
            let relatedUserEvent = cloudDialogueEvents.last { event in
                (event.kind == .userMessage || event.kind == .followup) && (
                    event.workItemId == progress.workItemId ||
                    (!isInactiveWork && event.workItemId == nil && !progress.topicId.isEmpty && event.topicId == progress.topicId)
                )
            }
            let relatedResultEvent = preferredReply { event in
                (event.kind == .taskResult || (event.kind == .assistantReply && !event.isUpfrontAcknowledgement)) && (
                    event.workItemId == progress.workItemId ||
                    (!isInactiveWork && event.workItemId == nil && !progress.topicId.isEmpty && event.topicId == progress.topicId)
                )
            }
            let matchedApproval = approvals.first { $0.workItemId == progress.workItemId }
            let expired = matchedApproval == nil && progress.isLive && isInactiveWork

            let promptText = Self.nonEmptyTrimmed(relatedSubmission?.text)
                ?? Self.nonEmptyTrimmed(relatedUserEvent?.text)
                ?? localized("已交给 \(endpointRole.displayName) 执行")
            let sources = MacGatewayCloudDialogueEvent.mergedSourceAnnotations(
                sourceRefs: progress.displaySourceAnnotations,
                sourcePaths: relatedResultEvent?.displaySourceAnnotations
            )
            let badge: MacDelegationAttributionBadge
            if matchedApproval != nil || progress.outcome == .blocked {
                badge = .awaitingMacApproval
            } else if progress.needsOutcomeUnknownAction {
                badge = .outcomeUnknown
            } else if progress.outcomeUnknownResolution == .retried {
                badge = .retried
            } else if progress.outcomeUnknownResolution == .abandoned || expired {
                badge = .trackingEnded
            } else if progress.outcome == .cancelled {
                badge = .cancelled
            } else if progress.outcome == .failed {
                badge = .failed
            } else if progress.outcome == .completed {
                badge = .completed
            } else {
                badge = .running
            }

            let resultText: String? = {
                guard let event = relatedResultEvent, event.outcomeUnknown != true, !event.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return cloudDialogueDisplayText(for: event)
            }()

            // A terminal receipt can outlive both sides of its turn in the bounded ledger.
            if relatedSubmission == nil, relatedUserEvent == nil, resultText == nil,
               (progress.outcome?.isTerminal == true || inactive.orphans.contains(progress.workItemId)), progress.outcome != .blocked,
               matchedApproval == nil, !progress.needsOutcomeUnknownAction, sources.isEmpty {
                continue
            }

            let isBusy = relatedSubmission.map { busyCloudDialogueRequestIds.contains($0.requestId) } ?? false
            let resolvedRequestId = relatedSubmission?.requestId
                ?? Self.nonEmptyTrimmed(relatedResultEvent?.causedByRequestId)
                ?? (relatedUserEvent?.kind == .userMessage ? Self.nonEmptyTrimmed(relatedUserEvent?.causedByRequestId) : nil)
            let firstEvent = initialUserEvent ?? cloudDialogueEvents.first { $0.workItemId == progress.workItemId }
            let taskDate = cloudTasks.first { $0.workItemId == progress.workItemId }?.createdAt
            let timelineDate = delegatedTurnDate(submission: relatedSubmission, event: firstEvent, taskDate: taskDate) ?? progress.lastStreamActivityAt
            runs.append(
                MacDelegatedTimelineRun(
                    id: "\(endpointRole.rawValue)-work:\(progress.workItemId)",
                    endpointRole: endpointRole,
                    endpointName: connection?.name,
                    requestId: resolvedRequestId,
                    workItemId: progress.workItemId,
                    conversationId: targetConversationId,
                    promptText: promptText,
                    badge: badge,
                    statusLine: expired ? localized("长时间未收到进展，已停止跟踪") : progress.displaySingleLine,
                    resultText: resultText,
                    sourceAnnotations: sources,
                    isReceiptUnconfirmed: false,
                    isOutcomeUnknown: progress.needsOutcomeUnknownAction,
                    pendingApproval: matchedApproval,
                    lastError: relatedSubmission?.lastError,
                    isBusy: isBusy,
                    canFollowup: !expired && progress.isLive && !progress.isStopRequested && !progress.needsOutcomeUnknownAction && !progress.workItemId.hasPrefix("topic:"),
                    canStop: !expired && progress.isLive && !progress.isStopRequested && !progress.needsOutcomeUnknownAction && !progress.workItemId.hasPrefix("topic:"),
                    sortSeq: initialUserEvent?.seq ?? max(progress.lastEventSeq, relatedResultEvent?.seq ?? 0),
                    timelineDate: timelineDate
                )
            )
        }

        // Also surface pending / weak-network / receipt-missing submissions bound to this conversation.
        let matchingSubmissions = cloudDialogueSubmissions.filter { submission in
            guard submission.kind != .stopWorkItem, !coveredRequestIds.contains(submission.requestId),
                  let subConvId = Self.nonEmptyTrimmed(submission.conversationId),
                  subConvId.caseInsensitiveCompare(targetConversationId) == .orderedSame else {
                return false
            }
            if submission.kind == .followupInput {
                return submission.isUnifiedDelegation
            }
            let linkedWorkIds = (submission.receipt?.workItemIds ?? []) + (submission.workItemId.map { [$0] } ?? [])
            return !linkedWorkIds.contains(where: { coveredWorkItemIds.contains($0) })
        }

        for (index, submission) in matchingSubmissions.enumerated() {
            let workItemId = submission.workItemId ?? submission.receipt?.workItemIds.first
            let matchedApproval = endpointRole == .cloud
                ? workItemId.flatMap { id in approvals.first { $0.workItemId == id } } : nil
            let isBusy = busyCloudDialogueRequestIds.contains(submission.requestId)
            let isUnconfirmed = submission.isAwaitingReceiptConfirmation && !isBusy
            let matchedUserEvent = cloudDialogueEvents.first { event in
                event.kind == .userMessage && (
                    (submission.receipt?.eventId != nil && event.id == submission.receipt?.eventId) ||
                    event.causedByRequestId == submission.requestId
                )
            }
            let directReply = submission.receipt.flatMap { receipt -> MacGatewayCloudDialogueEvent? in
                guard submission.kind == .mainMessage, receipt.workItemIds.isEmpty else { return nil }
                return preferredReply { event in
                    event.kind == .assistantReply && !event.isUpfrontAcknowledgement && event.workItemId == nil
                        && event.topicId == receipt.topicId
                        && (event.causedByRequestId == nil || event.causedByRequestId == submission.requestId)
                        && (event.causedByInputId == nil || event.causedByInputId == receipt.eventId)
                }
            }
            let badge: MacDelegationAttributionBadge
            let statusLine: String
            if submission.isAbandoned {
                badge = .trackingEnded
                statusLine = localized("已停止跟踪回执，\(endpointRole.displayName) 执行结果未确认")
            } else if let directReply {
                badge = directReply.outcome == .failed ? .failed : .completed
                statusLine = Self.nonEmptyTrimmed(directReply.text) ?? (directReply.outcome ?? .completed).displayTitle
            } else if submission.isOutcomeUnknown {
                badge = .outcomeUnknown
                statusLine = localized("结果待确认")
            } else if submission.isConfirmedNotExecuted {
                badge = .failed
                statusLine = submission.lastError ?? localized("\(endpointRole.displayName) 未接收请求（未回退本机）")
            } else if submission.kind == .followupInput, let followup = cloudDialogueFollowups.first(where: { $0.requestId == submission.requestId }) {
                badge = .followup
                statusLine = followup.deliveryStatus(isSending: isBusy)
            } else if let matchedApproval {
                badge = .awaitingMacApproval
                statusLine = matchedApproval.summary
            } else if inactive.requests.contains(submission.requestId) {
                badge = .trackingEnded
                statusLine = localized("长时间未收到进展，已停止跟踪")
            } else if isUnconfirmed {
                badge = .running
                statusLine = submission.lastError ?? localized("弱网待确认回执 · 不会静默回退本机")
            } else {
                badge = .running
                statusLine = submission.receipt == nil
                    ? localized("正在派发给 \(endpointRole.displayName)…")
                    : localized("\(endpointRole.displayName) 已接收，等待进展")
            }

            runs.append(
                MacDelegatedTimelineRun(
                    id: "\(endpointRole.rawValue)-sub:\(submission.requestId)",
                    endpointRole: endpointRole,
                    endpointName: connection?.name,
                    requestId: submission.requestId,
                    workItemId: workItemId,
                    conversationId: targetConversationId,
                    promptText: Self.nonEmptyTrimmed(submission.text) ?? localized("已交给 \(endpointRole.displayName) 执行"),
                    badge: badge,
                    statusLine: statusLine,
                    resultText: directReply?.text,
                    sourceAnnotations: directReply?.displaySourceAnnotations ?? [],
                    isReceiptUnconfirmed: !submission.isAbandoned && (isUnconfirmed || (submission.isOutcomeUnknown && workItemId == nil)),
                    isOutcomeUnknown: submission.isOutcomeUnknown,
                    pendingApproval: matchedApproval,
                    lastError: submission.lastError,
                    isBusy: isBusy,
                    canFollowup: badge != .trackingEnded && submission.kind == .mainMessage && workItemId != nil && !submission.isAbandoned && !submission.isConfirmedNotExecuted,
                    canStop: badge != .trackingEnded && submission.kind == .mainMessage && !submission.isAbandoned && !submission.isConfirmedNotExecuted,
                    // `cloudDialogueSubmissions` stores newest-first (`insert(..., at: 0)`). Prefer real server seq
                    // so completed direct replies stay aligned with workItem events; reverse index for inflight items.
                    sortSeq: matchedUserEvent?.seq ?? directReply?.seq ?? Int64(1_000_000 + (matchingSubmissions.count - 1 - index)),
                    timelineDate: delegatedTurnDate(submission: submission, event: matchedUserEvent)
                )
            )
        }

        let visibleRuns = includeDismissed ? runs : runs.filter { !isUnifiedDelegatedRunDismissed($0) }
        return visibleRuns.sorted { lhs, rhs in
            if lhs.sortSeq != rhs.sortSeq { return lhs.sortSeq < rhs.sortSeq }
            return lhs.id < rhs.id
        }
    }
}

// Conversation-scoped event reads never feed the shared timeline, Watch bridge, or suggestion generator.
struct MacGatewayDialogueReadScope: Hashable {
    let gatewayId: String
    let conversationId: String
    let deviceId: String
    let clientID: ObjectIdentifier

    @MainActor init?(store: MacGatewayStore, conversationId: String?) {
        guard store.endpointRole == .cloud, let connection = store.connection, let client = store.client,
              let conversationId, !conversationId.isEmpty else { return nil }
        self.conversationId = conversationId
        gatewayId = connection.gatewayId
        deviceId = connection.deviceId
        clientID = ObjectIdentifier(client)
    }
}

struct ScopedCloudReplyDraft: Equatable {
    let scope: MacGatewayDialogueReadScope
    let reply: MacGatewayCloudDialogueReplyTo

    @MainActor
    func send(text: String, requestId: String, store: MacGatewayStore, conversationId: String?,
              target: MacGatewayEndpointRole?,
              attachments: [MacGatewayDialogueAttachmentInput]? = nil) async -> Result<MacGatewayCloudDialogueReceipt, Error> {
        guard target == .cloud, scope == MacGatewayDialogueReadScope(store: store, conversationId: conversationId),
              store.cloudDialogueFeatureSupport.replyRef else {
            return .failure(MacGatewayError.server(macGatewayL("请在原会话使用原云端配对发送，或取消引用")))
        }
        var reference = reply
        reference.preview = ""
        return await store.sendCloudDialogueMessage(text: text, requestId: requestId,
            conversationId: scope.conversationId, isUnifiedDelegation: true, replyTo: reference, attachments: attachments)
    }
}

@MainActor
final class WeakScopedDialogueHistoryBox {
    weak var history: ScopedCloudDialogueHistory?
    init(_ history: ScopedCloudDialogueHistory) {
        self.history = history
    }
}

extension MacGatewayStore {
    private static func normalizedScopedConversationKey(_ conversationId: String?) -> String? {
        guard let trimmed = nonEmptyTrimmed(conversationId) else { return nil }
        return trimmed.lowercased()
    }

    func markScopedConversationDelegated(_ conversationId: String?) {
        guard let key = Self.normalizedScopedConversationKey(conversationId),
              !scopedDelegatedConversationIds.contains(key) else { return }
        scopedDelegatedConversationIds.insert(key)
    }

    func rebuildScopedDelegatedConversationIds() {
        var ids = Set<String>()
        for submission in cloudDialogueSubmissions {
            if let key = Self.normalizedScopedConversationKey(submission.conversationId) {
                ids.insert(key)
            }
        }
        for progress in cloudDialogueProgressByWorkItem.values {
            if let key = Self.normalizedScopedConversationKey(progress.conversationId) {
                ids.insert(key)
            }
        }
        for event in cloudDialogueEvents {
            if let key = Self.normalizedScopedConversationKey(event.conversationId) {
                ids.insert(key)
            }
        }
        let merged = scopedDelegatedConversationIds.union(ids)
        if merged != scopedDelegatedConversationIds {
            scopedDelegatedConversationIds = merged
        }
    }

    /// Returns `true` only when `conversationId` has cloud main dialogue context, active cloud target
    /// selection, or prior/active cloud delegation activity. Pure local conversations return `false`
    /// so `ScopedCloudDialoguePolling` performs zero background HTTP polls.
    func hasScopedCloudDialogueActivity(for conversationId: String) -> Bool {
        guard endpointRole == .cloud, connection != nil else { return false }
        if isCloudMainDialogueSelected || effectiveComposerTarget == .cloud {
            return true
        }
        guard let key = Self.normalizedScopedConversationKey(conversationId) else { return false }
        if key == cloudMainConversationScope.lowercased() {
            return true
        }
        if scopedDelegatedConversationIds.contains(key) {
            return true
        }
        return cloudDialogueSubmissions.contains { Self.normalizedScopedConversationKey($0.conversationId) == key }
            || cloudDialogueProgressByWorkItem.values.contains { Self.normalizedScopedConversationKey($0.conversationId) == key }
            || cloudDialogueEvents.contains { Self.normalizedScopedConversationKey($0.conversationId) == key }
    }

    func registerScopedDialogueHistory(_ history: ScopedCloudDialogueHistory) {
        let id = ObjectIdentifier(history)
        scopedDialogueHistories[id] = WeakScopedDialogueHistoryBox(history)
    }

    func unregisterScopedDialogueHistory(_ history: ScopedCloudDialogueHistory) {
        scopedDialogueHistories.removeValue(forKey: ObjectIdentifier(history))
    }

    func routeStreamedScopedDialogueEvent(_ event: MacGatewayCloudDialogueEvent) {
        RingReadout.shared.receive(event, on: self)
        var staleKeys: [ObjectIdentifier] = []
        for (key, box) in scopedDialogueHistories {
            guard let history = box.history else {
                staleKeys.append(key)
                continue
            }
            history.ingestStreamedEvent(event, store: self)
        }
        for key in staleKeys {
            scopedDialogueHistories.removeValue(forKey: key)
        }
    }
}

@MainActor @Observable
final class ScopedCloudDialogueHistory {
    private var scope: MacGatewayDialogueReadScope?
    private var reactions = MacGatewayReactionFoldingLedger()
    private(set) var features = MacGatewayDialogueFeatureSupport()
    private var events: [MacGatewayCloudDialogueEvent] = []
    private var liveArrivalDates: [MacGatewayMessageOriginRef: Date] = [:]
    @ObservationIgnored private var caughtUp = false
    @ObservationIgnored private var lastStreamedSeq: Int64 = 0
    private(set) var gapRevision = 0

    @ObservationIgnored private(set) var cursor: Int64 = 0

    func timelineDate(for event: MacGatewayCloudDialogueEvent) -> Date? {
        event.timelineDate ?? liveArrivalDates[event.timelineOrigin]
    }

    func rows(in expected: MacGatewayDialogueReadScope?) -> [MacGatewayCloudDialogueEvent] {
        expected != nil && scope == expected ? events : []
    }

    func replyDraft(for event: MacGatewayCloudDialogueEvent, in expected: MacGatewayDialogueReadScope?) -> ScopedCloudReplyDraft? {
        guard let expected, scope == expected, features.replyRef, event.supportsMessageInteraction,
              let source = events.first(where: { $0.timelineOrigin == event.timelineOrigin }),
              source.conversationId == expected.conversationId, source.timelineOrigin.isValid,
              !source.timelineOrigin.isLocalLedger else { return nil }
        let ref = source.timelineOrigin
        return ScopedCloudReplyDraft(scope: expected, reply: .init(conversationId: ref.conversationId,
            originLedgerId: ref.originLedgerId, eventId: ref.eventId, role: source.role,
            preview: MacGatewayCloudDialogueReplyTo.sanitizedPreview(from: source.text)))
    }

    func mainTimeline(publicEvents: [MacGatewayCloudDialogueEvent], scope: MacGatewayDialogueReadScope?) -> [MacGatewayCloudDialogueEvent] {
        let scoped = rows(in: scope)
        guard !scoped.isEmpty else { return publicEvents }
        return (publicEvents + scoped.filter { !$0.isEmptyAssistantReply }).sorted { lhs, rhs in
            lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.timelineOrigin.canonicalKey < rhs.timelineOrigin.canonicalKey
        }
    }

    func reactions(for event: MacGatewayCloudDialogueEvent) -> [String: MacGatewayMessageReactionState] {
        reactions.reactions(for: event.timelineOrigin)
    }

    func toggleReaction(_ emoji: String, for event: MacGatewayCloudDialogueEvent, store: MacGatewayStore) async throws {
        let expected = scope
        guard let expected, expected == MacGatewayDialogueReadScope(store: store, conversationId: event.conversationId) else { throw CancellationError() }
        let target = event.timelineOrigin
        let actor = MacGatewayMessageReactionConstants.actorUser
        let value = reactions.reactions(for: target)[actor]?.emoji == emoji ? nil : emoji
        let baseSeq = reactions.currentSeq(for: target, actor: actor)
        let result = try await store.setScopedCloudMessageReaction(for: event, emoji: value, baseSeq: baseSeq).get()
        guard scope == expected, result.resolvedTarget == target else { throw CancellationError() }
        reactions.apply(reactionEventId: result.reactionEventId, target: target, actor: result.actor, emoji: result.emoji,
                        seq: result.seq, updatedAtMs: result.updatedAtMs, sourceLedgerId: target.originLedgerId,
                        allowEqualSeq: result.conflict || result.replayed || result.unchanged)
        if result.conflict { throw MacGatewayError.conflict(macGatewayL("另一台设备已更改回应，已显示最新状态。")) }
    }

    func matches(scope expected: MacGatewayDialogueReadScope?) -> Bool {
        scope == expected
    }

    func reset(to scope: MacGatewayDialogueReadScope?) {
        self.scope = scope
        cursor = 0
        caughtUp = false
        lastStreamedSeq = 0
        liveArrivalDates = [:]
        reactions = MacGatewayReactionFoldingLedger()
        features = MacGatewayDialogueFeatureSupport()
        if !events.isEmpty { events = [] }
    }

    @discardableResult
    func readPage(store: MacGatewayStore, scope expected: MacGatewayDialogueReadScope) async throws -> Bool {
        guard scope == expected, let client = store.client, ObjectIdentifier(client) == expected.clientID else {
            throw CancellationError()
        }
        let (page, support) = try await client.dialogueEventsWithFeatures(after: cursor, conversationId: expected.conversationId)
        try Task.checkCancellation()
        guard store.client === client, scope == expected else { throw CancellationError() }
        if support != features { features = support }
        if store.cloudDialogueFeatureSupport != support { store.cloudDialogueFeatureSupport = support }
        let previous = cursor
        let observedAt = Date()
        var updated = events
        var updatedReactions = reactions
        var seen = Set(events.map(\.timelineOrigin))
        for event in store.removeLegacyNotes(from: page.items) where event.conversationId == expected.conversationId {
            guard !event.privateAudienceOnly || event.audienceOwnerId == expected.deviceId else { continue }
            if event.kind == .messageReaction, let target = event.resolvedReactionTarget(),
               target.conversationId == expected.conversationId, let actor = event.actor {
                updatedReactions.apply(reactionEventId: event.id, target: target, actor: actor, emoji: event.emoji,
                                seq: event.seq, updatedAtMs: event.updatedAtMs ?? 0,
                                sourceLedgerId: event.originLedgerId ?? event.ledgerId ?? target.originLedgerId)
                continue
            }
            guard event.requiresConversationScope else { continue }
            switch event.kind {
            case .userMessage, .followup, .assistantReply, .taskResult, .proactiveMessage:
                if seen.insert(event.timelineOrigin).inserted {
                    // A cold history page can arrive after a new local send.
                    // Only events observed after catch-up get a live arrival time.
                    if caughtUp, event.timelineDate == nil {
                        liveArrivalDates[event.timelineOrigin] = observedAt
                    }
                    if caughtUp, event.kind == .proactiveMessage, store.cloudCompletionFeedback.isForegroundVisible {
                        store.cloudDialogueEntranceEventIds.insert(event.id)
                    }
                    updated.append(MacGatewayStore.cloudDialogueDisplayEvent(event))
                    RingReadout.shared.receive(event, on: store)
                    store.finishScopedDialogueTurn(event, conversationId: expected.conversationId)
                }
            default: continue
            }
        }
        if updatedReactions != reactions { reactions = updatedReactions }
        if updated.count != events.count { publishRows(updated) }
        if !page.items.isEmpty {
            cursor = max(cursor, max(page.nextCursor, page.items.map(\.seq).max() ?? 0))
        }
        let hasNextPage = cursor > previous && page.items.count == 100
        if !hasNextPage { caughtUp = true }
        return hasNextPage
    }

    /// Direct SSE `dialogue.event` ingestion so connected clients receive scoped conversation events
    /// immediately without running a 1s/5s periodic HTTP polling loop.
    func ingestStreamedEvent(_ event: MacGatewayCloudDialogueEvent, store: MacGatewayStore) {
        guard let expected = scope, let client = store.client,
              expected.clientID == ObjectIdentifier(client),
              event.conversationId?.caseInsensitiveCompare(expected.conversationId) == .orderedSame else {
            return
        }
        guard !event.privateAudienceOnly || event.audienceOwnerId == expected.deviceId else { return }
        let seen = max(cursor, lastStreamedSeq)
        if caughtUp, event.seq > seen, event.seq - seen > 1 { gapRevision &+= 1 }
        lastStreamedSeq = max(lastStreamedSeq, event.seq)
        guard let event = store.removeLegacyNotes(from: [event]).first else { return }
        if event.kind == .messageReaction, let target = event.resolvedReactionTarget(),
           target.conversationId.caseInsensitiveCompare(expected.conversationId) == .orderedSame,
           let actor = event.actor {
            var updatedReactions = reactions
            updatedReactions.apply(
                reactionEventId: event.id,
                target: target,
                actor: actor,
                emoji: event.emoji,
                seq: event.seq,
                updatedAtMs: event.updatedAtMs ?? 0,
                sourceLedgerId: event.originLedgerId ?? event.ledgerId ?? target.originLedgerId
            )
            if updatedReactions != reactions { reactions = updatedReactions }
            return
        }
        guard event.requiresConversationScope else { return }
        switch event.kind {
        case .userMessage, .followup, .assistantReply, .taskResult, .proactiveMessage:
            let origin = event.timelineOrigin
            guard !events.contains(where: { $0.timelineOrigin == origin }) else { return }
            if event.timelineDate == nil {
                liveArrivalDates[origin] = Date()
            }
            if event.kind == .proactiveMessage, store.cloudCompletionFeedback.isForegroundVisible {
                store.cloudDialogueEntranceEventIds.insert(event.id)
            }
            var updated = events
            updated.append(MacGatewayStore.cloudDialogueDisplayEvent(event))
            // Only an HTTP page proves that all preceding scoped events have been read.
            publishRows(updated)
            store.finishScopedDialogueTurn(event, conversationId: expected.conversationId)
        default:
            break
        }
    }

    private func publishRows(_ rows: [MacGatewayCloudDialogueEvent]) {
        let sorted = rows.sorted { lhs, rhs in
            lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.timelineOrigin.canonicalKey < rhs.timelineOrigin.canonicalKey
        }
        events = Array(sorted.suffix(MacGatewayStore.maxRetainedCloudDialogueEvents))
        if rows.count > events.count {
            let retained = Set(events.map(\.timelineOrigin))
            liveArrivalDates = liveArrivalDates.filter { retained.contains($0.key) }
        }
    }
}

struct ScopedCloudDialoguePolling: ViewModifier {
    let store: MacGatewayStore
    let scope: MacGatewayDialogueReadScope?
    let history: ScopedCloudDialogueHistory
    @Environment(\.scenePhase) private var scenePhase

    private struct PollTaskKey: Equatable {
        let scope: MacGatewayDialogueReadScope?
        let isEligible: Bool
        let isSSEConnected: Bool
        let sseReconnectRevision: Int
        let gapRevision: Int
    }

    static func shouldRunPeriodicFallbackPolling(
        isEligible: Bool,
        isSSEConnected: Bool
    ) -> Bool {
        isEligible && !isSSEConnected
    }

    func body(content: Content) -> some View {
        let active = scenePhase == .active ? scope : nil
        let isEligible = active.map { store.hasScopedCloudDialogueActivity(for: $0.conversationId) } ?? false
        let isSSEConnected = store.isCrossDeviceEventStreamConnected
        let taskKey = PollTaskKey(
            scope: active,
            isEligible: isEligible,
            isSSEConnected: isSSEConnected,
            sseReconnectRevision: store.crossDeviceEventStreamReconnectRevision,
            gapRevision: history.gapRevision
        )
        content
            .onAppear { updateScopedSubscription(active) }
            .onChange(of: active) { _, scope in updateScopedSubscription(scope) }
            .onDisappear { store.unregisterScopedDialogueHistory(history) }
            .task(id: taskKey) {
                guard !Task.isCancelled else { return }
                if !history.matches(scope: active) { history.reset(to: active) }
                guard taskKey.isEligible, let active, let client = store.client else { return }

                // Perform one catch-up alignment (on enter, foreground return, or SSE reconnect).
                do {
                    while !Task.isCancelled, try await history.readPage(store: store, scope: active) {}
                } catch {
                    guard !Task.isCancelled, store.client === client else { return }
                    if store.forgetIfRevoked(error, for: client) { return }
                    if case MacGatewayError.forbidden = error { history.reset(to: active) }
                }

                // When SSE is connected, scoped events arrive via `dialogue.event` direct routing —
                // do not run a 1s/5s periodic HTTP polling loop.
                guard Self.shouldRunPeriodicFallbackPolling(
                    isEligible: taskKey.isEligible,
                    isSSEConnected: store.isCrossDeviceEventStreamConnected
                ) else {
                    return
                }

                while !Task.isCancelled, !store.isCrossDeviceEventStreamConnected {
                    let interval = store.hasActiveCloudDialogueWork ? store.currentCloudDialoguePollInterval()
                        : store.cloudDialoguePollStepDurations.last ?? .seconds(5)
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard !Task.isCancelled,
                          store.client === client,
                          !store.isCrossDeviceEventStreamConnected else { return }
                    do {
                        while !Task.isCancelled, try await history.readPage(store: store, scope: active) {}
                    } catch {
                        guard !Task.isCancelled, store.client === client else { return }
                        if store.forgetIfRevoked(error, for: client) { return }
                        if case MacGatewayError.forbidden = error { history.reset(to: active) }
                    }
                }
            }
    }

    private func updateScopedSubscription(_ active: MacGatewayDialogueReadScope?) {
        if !history.matches(scope: active) { history.reset(to: active) }
        if active != nil {
            store.registerScopedDialogueHistory(history)
        } else {
            store.unregisterScopedDialogueHistory(history)
        }
    }
}

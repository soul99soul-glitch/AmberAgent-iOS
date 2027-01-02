import Foundation
@preconcurrency import GatewayCore

/// Amber schedules, runs and approvals shared by the Mac board and paired devices.
@MainActor enum DesktopBoard {
    /// What the board knows about a scheduled run that is in flight right now.
    struct LiveRun: Equatable {
        var taskID: UUID
        /// Gateway session key, when the gateway saw the run start; needed to answer an approval from the phone.
        var sessionKey: String?
        var approval: DesktopToolApproval?
        var conversationID: UUID?
    }

    static let doneWindow: TimeInterval = 7 * 24 * 3600
    static let orphanWindow: TimeInterval = 24 * 3600
    static let runsPerTask = 3

    static func build(tasks: [DesktopScheduledTask], live: [LiveRun], paused: Bool,
                      sessions: [SessionRecord], now: Date,
                      backgroundRuns: [DesktopAgentTask] = [],
                      watches: [DesktopTaskWatch] = [],
                      decisions: [DesktopWorkDecisionReminder] = [],
                      waitingRunIDs: Set<UUID> = [],
                      includePrivateDetails: Bool = false) -> [AmberControl.BoardItem] {
        var items: [AmberControl.BoardItem] = []
        let liveByTask = Dictionary(live.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })

        for task in tasks {
            if let run = liveByTask[task.id] {
                let approval = run.approval.map { approval -> AmberControl.BoardItem.Approval in
                    let meta = approval.metadata
                    return AmberControl.BoardItem.Approval(
                        sessionKey: run.sessionKey ?? "",
                        toolCallId: approval.id,
                        tool: approval.name,
                        detail: approval.hostSummary ?? DesktopGatewayReporter.excerpt(approval.arguments),
                        highRisk: meta.riskLevel == .l3,
                        riskLevel: meta.riskLevel.rawValue,
                        targetDevice: meta.targetDevice,
                        targetSummary: meta.targetSummary,
                        diffPreview: meta.diffPreview,
                        requiresLocalApproval: meta.requiresLocalApproval
                    )
                }
                items.append(.init(id: "run:\(task.id.uuidString)", kind: .run, column: approval == nil ? .running : .needsYou,
                    title: task.name, detail: approval.map { "等你确认 · " + DesktopHumanStatusPhrase.stepTitle($0.tool) } ?? "运行中",
                    updatedAt: task.lastRun?.startedAt ?? now, scheduleId: task.id.uuidString,
                    conversationId: run.conversationID?.uuidString,
                    // An approval without a gateway session can only be answered on the Mac.
                    approval: approval.flatMap { $0.sessionKey.isEmpty ? nil : $0 }))
            } else if task.enabled {
                let next = paused ? nil : task.nextRunAt
                items.append(.init(id: "schedule:\(task.id.uuidString)", kind: .schedule, column: .scheduled, title: task.name,
                    detail: DesktopScheduleText.rule(task) + (paused ? " · 已暂停" : ""),
                    updatedAt: next ?? task.createdAt, scheduleId: task.id.uuidString, nextRunAt: next))
            }
            for run in task.recentRuns.filter({ $0.status == .completed || $0.status == .failed })
                .filter({ now.timeIntervalSince($0.finishedAt ?? $0.startedAt) < doneWindow }).prefix(runsPerTask) {
                let failed = run.status == .failed
                items.append(.init(id: "done:\(run.id.uuidString)", kind: .run, column: .done, title: task.name,
                    detail: run.summary ?? (failed ? (run.error ?? "未完成") : "已完成"),
                    updatedAt: run.finishedAt ?? run.startedAt, scheduleId: task.id.uuidString,
                    conversationId: run.conversationID?.uuidString, failed: failed))
            }
        }

        // Ordinary Amber runs already come from the scheduler. Only delegated work needs a registry row.
        for rec in sessions where rec.agent == .amber && rec.workItemId != nil {
            let column: AmberControl.BoardItem.Column
            switch rec.state {
            case .waiting:
                guard rec.process != nil || now.timeIntervalSince(rec.updatedAt) < orphanWindow else { continue }
                column = .needsYou
            case .running, .stalled:
                guard rec.process != nil || now.timeIntervalSince(rec.updatedAt) < orphanWindow else { continue }
                column = .running
            case .completed, .stopped:
                guard now.timeIntervalSince(rec.updatedAt) < doneWindow else { continue }
                column = .done
            }
            var approval: AmberControl.BoardItem.Approval?
            if rec.state == .waiting, rec.waitReason == .permission,
               let tool = rec.waitingTool, let call = rec.waitingToolCallId {
                approval = .init(sessionKey: rec.key, toolCallId: call, tool: tool, detail: rec.waitingDetail,
                                 highRisk: rec.waitingHighRisk ?? true, riskLevel: rec.waitingRiskLevel,
                                 targetDevice: rec.waitingTargetDevice, targetSummary: rec.waitingTargetSummary,
                                 diffPreview: rec.waitingDiffPreview, requiresLocalApproval: rec.waitingRequiresLocalApproval)
                approval?.conversationId = rec.remoteConversationId
                approval?.workItemId = rec.workItemId
            }
            items.append(.init(id: "session:\(rec.key)", kind: .run, column: column,
                               title: rec.summary ?? Registry.subject(for: rec),
                               detail: rec.state.label(rec.waitReason, abnormal: rec.abnormal), updatedAt: rec.updatedAt,
                               conversationId: rec.conversationId, failed: rec.abnormal, approval: approval))
        }

        // Active Mac watches & independent background work.
        // Cross-device exports (`includePrivateDetails == false`) redact purely local titles, details, and origin conversation IDs,
        // and paused/interrupted tasks never report `.running` so they do not hold a sleep assertion.
        var includedWatchIDs = Set<UUID>()
        for watch in watches where !watch.phase.terminal {
            includedWatchIDs.insert(watch.id)
            let pendingDecision = decisions.first { ($0.taskID == watch.id || $0.workItemID == watch.binding.workItemID) && $0.isPending }
            let hasLocalApproval = waitingRunIDs.contains(watch.id)
            let needsUser = pendingDecision != nil || watch.phase == .permission || hasLocalApproval
            let column: AmberControl.BoardItem.Column = needsUser ? .needsYou : (watch.paused ? .scheduled : .running)
            let title: String
            let detail: String
            let conversationId: String?
            if includePrivateDetails {
                title = String(watch.binding.requirement.prefix(80))
                if hasLocalApproval {
                    detail = "等待审批 · " + (watch.detail.isEmpty ? watch.summary : watch.detail)
                } else if let pendingDecision {
                    detail = "等待拍板 · " + pendingDecision.question
                } else if watch.paused {
                    detail = "本机盯守已暂停"
                } else {
                    detail = watch.summary
                }
                conversationId = watch.originConversationID.uuidString
            } else {
                title = "Mac 后台盯守"
                if hasLocalApproval || watch.phase == .permission {
                    detail = "等待确认"
                } else if pendingDecision != nil {
                    detail = "等待拍板"
                } else if watch.paused {
                    detail = "已暂停"
                } else {
                    detail = "进行中"
                }
                conversationId = nil
            }
            items.append(.init(
                id: "watch:\(watch.id.uuidString)",
                kind: .run,
                column: column,
                title: title,
                detail: detail,
                updatedAt: watch.createdAt ?? now,
                conversationId: conversationId,
                waitingForReply: needsUser,
                failed: watch.phase == .failed
            ))
        }
        for run in backgroundRuns where run.background != nil && !includedWatchIDs.contains(run.id) {
            guard [.running, .waiting, .interrupted].contains(run.status) || run.background?.paused == true else { continue }
            let pendingDecision = decisions.first { $0.taskID == run.id && $0.isPending }
            let needsUser = run.approval != nil || pendingDecision != nil
            let isPausedOrInterrupted = run.background?.paused == true || run.status == .interrupted
            let column: AmberControl.BoardItem.Column = needsUser ? .needsYou : (isPausedOrInterrupted ? .scheduled : .running)
            let isCrossDeviceRun = run.route != nil || run.unattended == true
            let title: String
            let detail: String
            let conversationId: String?
            if includePrivateDetails || isCrossDeviceRun {
                title = run.title
                if let approval = run.approval {
                    detail = approval.question.map { "等待拍板 · \($0.question)" }
                        ?? ("等你确认 · " + DesktopHumanStatusPhrase.stepTitle(approval.name))
                } else if let pendingDecision {
                    detail = "等待拍板 · " + pendingDecision.question
                } else if run.background?.paused == true {
                    detail = "后台已暂停"
                } else if run.status == .interrupted {
                    detail = "后台已中断"
                } else {
                    detail = DesktopHumanStatusPhrase.taskLine(phase: "running", steps: DesktopTaskStep.project(run))
                }
                conversationId = includePrivateDetails
                    ? (run.background?.origin.uuidString ?? run.conversationID.uuidString)
                    : nil
            } else {
                title = "Mac 后台任务"
                if let approval = run.approval {
                    detail = approval.question != nil ? "等待拍板" : "等待确认"
                } else if pendingDecision != nil {
                    detail = "等待拍板"
                } else if run.background?.paused == true {
                    detail = "已暂停"
                } else if run.status == .interrupted {
                    detail = "已中断"
                } else {
                    detail = "进行中"
                }
                conversationId = nil
            }
            items.append(.init(
                id: "bg:\(run.id.uuidString)",
                kind: .run,
                column: column,
                title: title,
                detail: detail,
                updatedAt: run.updatedAt,
                conversationId: conversationId,
                waitingForReply: needsUser,
                failed: run.status == .failed
            ))
        }

        return items.sorted { a, b in
            let (ac, bc) = (columnOrder(a.column), columnOrder(b.column))
            if ac != bc { return ac < bc }
            // Scheduled: soonest first. Everything else: most recent first.
            if a.column == .scheduled {
                return (a.nextRunAt ?? .distantFuture).timeIntervalSince(b.nextRunAt ?? .distantFuture) < 0
            }
            return a.updatedAt.timeIntervalSince(b.updatedAt) > 0
        }
    }

    /// Resolves a local Mac approval strictly for the exact run/watch represented by `item`.
    /// Never falls back to an unrelated main-chat waiting approval sharing `originConversationID`.
    static func resolveLocalApproval(
        for item: AmberControl.BoardItem,
        records: [DesktopAgentTask]
    ) -> AmberControl.BoardItem.Approval? {
        guard item.kind == .run, item.column == .needsYou else { return nil }
        let waitingRun: DesktopAgentTask?
        if let targetID = exactRunID(forBoardItemID: item.id) {
            waitingRun = records.first { $0.id == targetID && $0.status == .waiting }
        } else if let conversationID = item.conversationId.flatMap(UUID.init(uuidString:)) {
            waitingRun = records.first { $0.conversationID == conversationID && $0.status == .waiting }
        } else {
            waitingRun = nil
        }
        guard let approval = waitingRun?.approval else { return nil }
        return .init(
            sessionKey: "",
            toolCallId: approval.id,
            tool: approval.name,
            detail: approval.hostSummary ?? DesktopGatewayReporter.excerpt(approval.arguments),
            highRisk: approval.metadata.riskLevel == .l3
        )
    }

    static func matchedWaitingRun(
        for item: AmberControl.BoardItem,
        approval: AmberControl.BoardItem.Approval,
        records: [DesktopAgentTask]
    ) -> DesktopAgentTask? {
        let matches: [DesktopAgentTask]
        if let targetID = exactRunID(forBoardItemID: item.id) {
            matches = records.filter {
                $0.id == targetID && $0.status == .waiting
                    && $0.approval?.id == approval.toolCallId
                    && $0.approval?.name == approval.tool
            }
        } else if let conversationID = item.conversationId.flatMap(UUID.init(uuidString:)) {
            matches = records.filter {
                $0.conversationID == conversationID && $0.status == .waiting
                    && $0.approval?.id == approval.toolCallId
                    && $0.approval?.name == approval.tool
            }
        } else {
            matches = []
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func exactRunID(forBoardItemID id: String) -> UUID? {
        if id.hasPrefix("bg:") {
            return UUID(uuidString: String(id.dropFirst(3)))
        }
        if id.hasPrefix("watch:") {
            return UUID(uuidString: String(id.dropFirst(6)))
        }
        return nil
    }

    private static func columnOrder(_ column: AmberControl.BoardItem.Column) -> Int {
        AmberControl.BoardItem.Column.allCases.firstIndex(of: column) ?? 0
    }
}

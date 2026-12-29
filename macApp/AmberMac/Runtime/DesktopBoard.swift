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
                      sessions: [SessionRecord], now: Date) -> [AmberControl.BoardItem] {
        var items: [AmberControl.BoardItem] = []
        let liveByTask = Dictionary(live.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })

        for task in tasks {
            if let run = liveByTask[task.id] {
                let approval = run.approval.map { approval -> AmberControl.BoardItem.Approval in
                    let meta = DesktopToolRegistry.approvalMetadata(for: approval.name, arguments: approval.arguments)
                    return AmberControl.BoardItem.Approval(
                        sessionKey: run.sessionKey ?? "",
                        toolCallId: approval.id,
                        tool: approval.name,
                        detail: DesktopGatewayReporter.excerpt(approval.arguments),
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

    private static func columnOrder(_ column: AmberControl.BoardItem.Column) -> Int {
        AmberControl.BoardItem.Column.allCases.firstIndex(of: column) ?? 0
    }
}

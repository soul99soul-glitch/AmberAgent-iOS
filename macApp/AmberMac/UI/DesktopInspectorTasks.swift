import SwiftUI

enum DesktopActivityModule: Int, Hashable {
    case todos, schedules, activity

    static func ranked(todos: Date?, schedules: Date?, activity: Date?) -> [Self] {
        let values: [(Self, Date?)] = [(.todos, todos), (.schedules, schedules), (.activity, activity)]
        return values.compactMap { module, date in date.map { (module, $0) } }
            .sorted { lhs, rhs in
                let delta = lhs.1.timeIntervalSince(rhs.1)
                return delta == 0 ? lhs.0.rawValue < rhs.0.rawValue : delta > 0
            }.map(\.0)
    }

    static func includes(_ task: DesktopAgentTask) -> Bool {
        task.status != .waiting && task.status != .running && !task.transactions.isEmpty
            && task.hasIndependentWork
    }
}

/// Right-hand Inspector detail panel placed directly above 「委派与来信」.
/// Projects all active continuous work items (watches, background tasks, active runs, and collaborations)
/// with full stage, progress, execution device, blocked reason, decision reminders, and stop semantics.
struct DesktopInspectorContinuousWorkSection: View {
    @Bindable var workspace: DesktopWorkspace
    let focus: () -> Void
    var onOpenCollaborations: () -> Void = {}

    var body: some View {
        let items = workspace.continuousWorkItems()
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accent)
                    Text("持续工作详情")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer(minLength: 4)
                    let waiting = items.filter(\.needsImmediateAttention).count
                    if waiting > 0 {
                        Text("待处理 \(waiting)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DesktopTheme.honeySoft, in: Capsule())
                    }
                    Text("\(items.count) 项")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .padding(.horizontal, 2)

                ForEach(items) { item in
                    DesktopInspectorContinuousWorkCard(
                        item: item,
                        workspace: workspace,
                        focus: focus,
                        onOpenCollaborations: onOpenCollaborations
                    )
                }
            }
            .accessibilityIdentifier("inspector-continuous-work-section")
        }
    }
}

struct DesktopInspectorContinuousWorkCard: View {
    let item: DesktopContinuousWorkItem
    let workspace: DesktopWorkspace
    let focus: () -> Void
    var onOpenCollaborations: () -> Void = {}

    @State private var adding = false
    @State private var addition = ""
    @State private var actionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Header: title + live duration
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(2)
                    HStack(spacing: 5) {
                        Text(item.stage)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(item.needsImmediateAttention ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 1.5)
                            .background(
                                item.needsImmediateAttention ? DesktopTheme.honeySoft : DesktopTheme.paperDeep,
                                in: Capsule()
                            )
                        if let label = item.progressLabel {
                            Text(label)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                }
                Spacer(minLength: 4)
                DesktopWorkElapsedClock(
                    startedAt: item.startedAt,
                    emphasized: item.needsImmediateAttention,
                    isPaused: item.isPaused || item.isInterrupted,
                    fontSize: 11
                )
            }

            // Execution device & task role
            HStack(spacing: 6) {
                Label(item.executionDevice, systemImage: item.kind == .watch ? "arrow.triangle.branch" : "desktopcomputer")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                if item.capabilities.stopsWatchOnly {
                    Text("· 仅盯守（原任务在来源端）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                }
            }

            // Latest valid progress
            VStack(alignment: .leading, spacing: 2) {
                Text("最新进展")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Text(item.latestProgress)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Blocked reason
            if let blocked = item.blockedReason, !blocked.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: item.isWaitingApproval ? "hand.raised.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(item.isWaitingApproval ? DesktopTheme.danger : DesktopTheme.accentInk)
                        .padding(.top, 1)
                    Text("阻塞原因：\(blocked)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(item.isWaitingApproval ? DesktopTheme.danger : DesktopTheme.accentInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (item.isWaitingApproval ? DesktopTheme.danger.opacity(0.08) : DesktopTheme.honeySoft),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
            }

            // Dynamic steps list (no fabricated percentages)
            if !item.steps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(item.steps.enumerated()), id: \.element.stepId) { index, step in
                        HStack(spacing: 6) {
                            Text("\(index + 1).").monospacedDigit()
                            Text(step.title).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: stepIcon(step.status))
                                .accessibilityLabel(step.status)
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            step.status == "running" || step.status == "waiting_approval"
                                ? DesktopTheme.accentInk
                                : DesktopTheme.inkTertiary
                        )
                    }
                }
                .padding(.top, 1)
            }

            // Watch acceptance details
            if let watch = item.watch {
                DisclosureGroup("验收条件") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("工作项：\(watch.binding.workItemID)")
                        Text("目标版本 \(watch.binding.targetVersion) · \(watch.binding.threadIDs.count) 个子任务")
                        Text("回归项：\(watch.binding.regression)")
                        Text("启动后观察 \(watch.binding.observationSeconds) 秒")
                        if let note = watch.supplement { Text("已补充：\(note)") }
                        Text("提示：「停止盯守」不会取消原任务；取消原任务请在 Synara 操作。")
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    .font(.system(size: 11.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
            }

            // Decision reminder card (or deferred reopen row)
            if let decision = item.decision {
                if decision.isPending {
                    DesktopWorkDecisionCard(reminder: decision, workspace: workspace, compact: true)
                } else if decision.isDeferred {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accentInk)
                        Text("已暂缓：\(decision.question)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("回答") { workspace.reopenWorkDecision(decision) }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            // Formal approval card (never replaced)
            if let record = item.formalApprovalTask, let approval = record.approval {
                DesktopToolApprovalCard(task: record, tasks: workspace.agentTasks, compact: true)
                    .id(DesktopCloudMacBridge.canonicalApprovalId(runID: record.id, toolCallId: approval.id))
            }

            if let actionError {
                Text(actionError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.danger)
            }

            // Action footer
            HStack(spacing: 12) {
                if item.capabilities.canTransferToBackground, let token = item.token,
                   let active = workspace.activeTasks[token], let call = workspace.transferableCall(active) {
                    Menu("更多") {
                        Button("转后台") {
                            Task {
                                do { try await workspace.detachToBackground(token, selectedCall: call) }
                                catch { actionError = error.localizedDescription }
                            }
                        }
                    }
                    .fixedSize()
                }

                if item.capabilities.canSupplement {
                    if item.kind == .foreground, let token = item.token {
                        Button(workspace.selectedSupplementRunID == token ? "取消补充" : "定向补充") {
                            guard let active = workspace.activeTasks[token] else { return }
                            guard workspace.isChatDestination(active.conversationID) else {
                                workspace.openConversationRecord(active.conversationID)
                                return
                            }
                            workspace.select(active.conversationID)
                            workspace.cloudDialoguePresented = false
                            workspace.toggleSupplementTarget(token)
                            focus()
                        }
                    } else {
                        Button("定向补充") { adding = true }
                            .popover(isPresented: $adding) {
                                HStack(spacing: 8) {
                                    TextField(item.capabilities.supplementPlaceholder, text: $addition)
                                    Button("发送") {
                                        let text = addition
                                        Task {
                                            do {
                                                try await workspace.supplementWorkItem(item, text: text)
                                                addition = ""
                                                adding = false
                                                actionError = nil
                                            } catch { actionError = error.localizedDescription }
                                        }
                                    }
                                    .disabled(addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                                .frame(width: 260)
                                .padding()
                            }
                    }
                }

                if item.capabilities.canPauseResume {
                    Button((item.isPaused || item.isInterrupted) ? "恢复" : "暂停") {
                        Task {
                            do {
                                try await workspace.togglePauseWorkItem(item)
                                actionError = nil
                            } catch { actionError = error.localizedDescription }
                        }
                    }
                }

                if item.capabilities.canOpenDetail {
                    Button("查看详情", action: onOpenCollaborations)
                }

                Spacer(minLength: 4)

                Button(item.capabilities.stopActionTitle) {
                    Task {
                        do {
                            try await workspace.stopWorkItem(item)
                            actionError = nil
                        } catch { actionError = error.localizedDescription }
                    }
                }
                .foregroundStyle(item.capabilities.stopsWatchOnly ? DesktopTheme.accentInk : DesktopTheme.danger)
                .help(item.capabilities.stopActionHelp)
            }
            .font(.system(size: 11.5, weight: .medium))
            .buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .padding(14)
        .desktopGlass(cornerRadius: 16, highlighted: item.needsImmediateAttention)
    }

    private func stepIcon(_ status: String) -> String {
        switch status {
        case "done": "checkmark.circle.fill"
        case "failed": "exclamationmark.circle"
        case "skipped": "forward.end"
        case "running": "circle.fill"
        case "waiting_approval": "clock.fill"
        default: "circle"
        }
    }
}

struct DesktopRunClock: View {
    let started: Date
    let waiting: Bool
    var badge = false

    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { tick in
            let seconds = max(0, Int(tick.date.timeIntervalSince(started)))
            Text((waiting ? "◷ " : "▸ ") + String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .font(.system(size: badge ? 9 : 11, weight: .medium).monospacedDigit())
                .foregroundStyle(waiting ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                .padding(.horizontal, badge ? 3 : 0)
                .background(badge ? DesktopTheme.honeySoft : .clear, in: Capsule())
                .fixedSize()
        }
    }
}

struct DesktopInspectorTaskRow: View {
    let item: DesktopInspectorRun
    let workspace: DesktopWorkspace
    let focus: () -> Void
    @State private var adding = false
    @State private var addition = ""

    var body: some View {
        let steps = item.record.map(DesktopTaskStep.project) ?? []
        if let watches = workspace.scheduler?.taskWatches,
           let watch = watches.watches.first(where: { $0.id == item.id }) {
            DesktopWatchTaskCard(watch: watch, service: watches, tasks: workspace.agentTasks)
        } else {
            runCard(steps: steps)
        }
    }

    private func runCard(steps: [DesktopTaskStep]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if item.inactiveLabel == nil { DesktopRunClock(started: item.started, waiting: item.waiting) }
            }
            Text(item.inactiveLabel ?? DesktopHumanStatusPhrase.taskLine(phase: item.waiting ? "waiting_approval" : "running", steps: steps))
                .foregroundStyle(item.waiting ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                .lineLimit(1)
            ForEach(Array(steps.enumerated()), id: \.element.stepId) { index, step in
                HStack(spacing: 6) {
                    Text("\(index + 1).").monospacedDigit()
                    Text(step.title).lineLimit(1)
                    Spacer()
                    Image(systemName: icon(step.status)).accessibilityLabel(step.status)
                }
                .foregroundStyle(step.status == "running" || step.status == "waiting_approval" ? DesktopTheme.accent : DesktopTheme.inkTertiary)
            }
            if let record = item.record, let approval = record.approval {
                DesktopToolApprovalCard(task: record, tasks: workspace.agentTasks, compact: true)
                    .id(DesktopCloudMacBridge.canonicalApprovalId(runID: record.id, toolCallId: approval.id))
            }
            HStack(spacing: 12) {
                if let token = item.token {
                    if let active = workspace.activeTasks[token], let call = workspace.transferableCall(active) {
                        Menu("更多") {
                            Button("转后台") {
                                Task {
                                    do { try await workspace.detachToBackground(token, selectedCall: call) }
                                    catch { workspace.errorMessage = error.localizedDescription }
                                }
                            }
                        }
                        .fixedSize()
                    }
                    Button(workspace.selectedSupplementRunID == token ? "取消补充" : "补充") {
                        guard let active = workspace.activeTasks[token] else { return }
                        guard workspace.isChatDestination(active.conversationID) else {
                            workspace.openConversationRecord(active.conversationID)
                            return
                        }
                        workspace.select(active.conversationID)
                        workspace.cloudDialoguePresented = false
                        workspace.toggleSupplementTarget(token)
                        focus()
                    }
                } else if let record = item.record, let work = record.background {
                    if work.tools && [.running, .waiting, .interrupted].contains(record.status) {
                        Button("补充") { adding = true }
                            .popover(isPresented: $adding) {
                                HStack {
                                    TextField("只补充给这项任务", text: $addition)
                                    Button("发送") { control(record.id, .supplement) }
                                        .disabled(addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }.frame(width: 240).padding()
                            }
                    }
                    if item.inactiveLabel != nil {
                        Button("恢复") { control(record.id, .resume) }
                    } else {
                        Button("暂停") { control(record.id, .pause) }
                    }
                } else if let work = item.workItem {
                    Button("补充") { adding = true }
                        .popover(isPresented: $adding) {
                            HStack {
                                TextField("补充说明", text: $addition)
                                Button("发送") {
                                    workspace.changeDialogueTask(work, followup: addition)
                                    addition = ""
                                    adding = false
                                }.disabled(addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }.frame(width: 240).padding()
                        }
                }
                Spacer()
                Button("停止") {
                    if let task = item.record, task.background != nil { control(task.id, .stop) }
                    else if let token = item.token { workspace.stopTask(token) }
                    else if let work = item.workItem { workspace.changeDialogueTask(work) }
                    else if let run = item.record { workspace.agentTasks.cancel(run.id) }
                }.foregroundStyle(DesktopTheme.danger)
            }.buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .padding(14)
        .desktopGlass(cornerRadius: 16)
    }

    private func control(_ id: UUID, _ action: DesktopTaskWatches.Control) {
        Task {
            do {
                try await workspace.controlBackground(id, action: action, text: addition)
                if action == .supplement { addition = ""; adding = false }
            } catch { workspace.errorMessage = error.localizedDescription }
        }
    }

    private func icon(_ status: String) -> String {
        switch status {
        case "done": "checkmark"
        case "failed": "exclamationmark.circle"
        case "skipped": "forward.end"
        case "running": "circle.fill"
        case "waiting_approval": "clock"
        default: "circle"
        }
    }
}

struct DesktopWatchTaskCard: View {
    let watch: DesktopTaskWatch
    let service: DesktopTaskWatches
    let tasks: DesktopAgentTasks
    @State private var adding = false
    @State private var note = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("后台盯守 · Synara", systemImage: "eye").foregroundStyle(DesktopTheme.inkSecondary)
            Text(watch.binding.requirement).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            Text(watch.summary).foregroundStyle(DesktopTheme.inkSecondary)
            DisclosureGroup("验收条件") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(watch.binding.workItemID)
                    Text("目标版本 \(watch.binding.targetVersion) · \(watch.binding.threadIDs.count) 个子任务")
                    Text(watch.binding.regression)
                    Text("启动后观察 \(watch.binding.observationSeconds) 秒")
                    if let note = watch.supplement { Text("后台补充 · \(note)") }
                    Text("取消原任务请在 Synara 操作。")
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let record = tasks.records.first(where: { $0.id == watch.id }), let approval = record.approval {
                DesktopToolApprovalCard(task: record, tasks: tasks, compact: true).id(approval.id)
            }
            if let error { Text(error).foregroundStyle(DesktopTheme.danger) }
            HStack {
                Button("补充") { adding = true }
                    .popover(isPresented: $adding) {
                        HStack {
                            TextField(watch.binding.mcpServerID == nil ? "仅补充到这项盯守" : "批准后发给原委托", text: $note)
                            Button("保存") { perform(.supplement) }.disabled(note.isEmpty)
                        }.frame(width: 260).padding()
                    }
                Button(watch.paused ? "恢复" : "暂停") { perform(watch.paused ? .resume : .pause) }
                Spacer()
                Button("停止盯守") { perform(.stop) }
                    .foregroundStyle(DesktopTheme.danger).help("停止跟进，保留原任务")
            }.buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .padding(14)
        .desktopGlass(cornerRadius: 16)
    }

    private func perform(_ action: DesktopTaskWatches.Control) {
        do {
            try service.control(action, id: watch.id, text: note)
            error = nil
            note = ""
            adding = false
        } catch { self.error = error.localizedDescription }
    }
}

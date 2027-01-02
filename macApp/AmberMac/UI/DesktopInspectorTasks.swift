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
/// Minimalist per-task cards showing stage, execution device, latest progress, and non-duplicate blocked reason,
/// with all controls tucked cleanly inside each card's 「…」 menu.
struct DesktopInspectorContinuousWorkSection: View {
    @Bindable var workspace: DesktopWorkspace
    let focus: () -> Void
    var onOpenCollaborations: (UUID?) -> Void = { _ in }

    var body: some View {
        let items = workspace.continuousWorkItems()
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("持续工作")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Spacer(minLength: 4)
                    Text("\(items.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .padding(.horizontal, 4)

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
    var onOpenCollaborations: (UUID?) -> Void = { _ in }

    @State private var supplementing = false
    @State private var addition = ""
    @State private var actionError: String?

    private var statusDotColor: Color {
        if item.isWaitingApproval { return DesktopTheme.danger }
        if item.isWaitingDecision { return DesktopTheme.accent }
        if item.isPaused || item.isInterrupted { return DesktopTheme.inkTertiary }
        return DesktopTheme.accent
    }

    private var metaLine: String {
        var parts = [item.stage]
        if let label = item.progressLabel, !label.isEmpty {
            parts.append(label)
        }
        parts.append(item.executionDevice)
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Row 1: status dot + title + elapsed time + 「…」 menu
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)

                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                DesktopWorkElapsedClock(
                    startedAt: item.startedAt,
                    emphasized: item.needsImmediateAttention,
                    isPaused: item.isPaused || item.isInterrupted,
                    pausedAt: item.updatedAt,
                    fontSize: 11
                )

                DesktopContinuousWorkActionMenu(
                    item: item,
                    workspace: workspace,
                    onStartSupplement: {
                        if item.kind == .foreground, let token = item.token, let active = workspace.activeTasks[token] {
                            guard workspace.isChatDestination(active.conversationID) else {
                                workspace.openConversationRecord(active.conversationID)
                                return
                            }
                            workspace.select(active.conversationID)
                            workspace.cloudDialoguePresented = false
                            workspace.toggleSupplementTarget(token)
                            focus()
                        } else {
                            supplementing.toggle()
                        }
                    },
                    onOpenCollaborations: onOpenCollaborations,
                    onError: { actionError = $0 }
                )
            }

            // Row 2: stage · (optional known count) · execution device
            Text(metaLine)
                .font(.system(size: 11.5))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .lineLimit(1)
                .truncationMode(.tail)

            // Row 3: concise latest valid progress
            Text(item.latestProgress)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            // Row 4: non-duplicate blocked reason (never repeats pending decision question)
            if let blocked = item.blockedReason, !blocked.isEmpty {
                Text(blocked)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(item.isWaitingApproval ? DesktopTheme.danger : DesktopTheme.accentInk)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Decision prompt (or compact pending-approval / deferred row)
            if let decision = item.decision {
                if decision.isPending {
                    Divider()
                        .padding(.vertical, 1)
                    DesktopWorkDecisionCard(reminder: decision, workspace: workspace, compact: true)
                        .id(decision.id)
                } else if decision.isPendingApproval {
                    HStack(spacing: 6) {
                        Text("待批准发送：\(decision.pendingAnswer ?? decision.question)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if decision.isDeferred {
                    HStack(spacing: 6) {
                        Text("已暂缓：\(decision.question)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("回答") { workspace.reopenWorkDecision(decision) }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .buttonStyle(.plain)
                    }
                }
            }

            // Formal approval card (never replaced)
            if let record = item.formalApprovalTask, let approval = record.approval {
                DesktopToolApprovalCard(task: record, tasks: workspace.agentTasks, compact: true)
                    .id(DesktopCloudMacBridge.canonicalApprovalId(runID: record.id, toolCallId: approval.id))
            }

            // Inline targeted supplement box (shown on demand from 「…」 menu)
            if supplementing && item.capabilities.canSupplement {
                HStack(spacing: 6) {
                    TextField(item.capabilities.supplementPlaceholder, text: $addition)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(DesktopTheme.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.75)
                        )
                        .onSubmit { submitSupplement() }
                    Button("发送") { submitSupplement() }
                        .font(.system(size: 11.5, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(DesktopTheme.accentInk)
                        .disabled(addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("取消") {
                        supplementing = false
                        addition = ""
                    }
                    .font(.system(size: 11.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(DesktopTheme.inkTertiary)
                }
            }

            if let actionError {
                Text(actionError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.danger)
            }
        }
        .padding(12)
        .desktopGlass(cornerRadius: 14, highlighted: item.needsImmediateAttention)
        .onChange(of: item.id) { _, _ in
            supplementing = false
            addition = ""
            actionError = nil
        }
    }

    private func submitSupplement() {
        let text = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task {
            do {
                try await workspace.supplementWorkItem(item, text: text)
                addition = ""
                supplementing = false
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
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

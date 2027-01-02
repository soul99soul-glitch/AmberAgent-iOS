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

struct DesktopInspectorRun: Identifiable {
    let id: UUID
    let title: String
    let started: Date
    let record: DesktopAgentTask?
    var token: UUID?
    var workItem: String?
    var waiting: Bool { record?.approval != nil }
    var inactiveLabel: String? {
        if record?.status == .interrupted { return "后台已中断" }
        if record?.background?.paused == true { return "后台已暂停" }
        return nil
    }

    static func ordered(_ items: [Self]) -> [Self] {
        items.sorted {
            if $0.waiting != $1.waiting { return $0.waiting }
            let delta = $0.started.timeIntervalSince($1.started)
            return delta == 0 ? $0.id.uuidString < $1.id.uuidString : delta < 0
        }
    }
}

extension DesktopWorkspace {
    var inspectorRuns: [DesktopInspectorRun] {
        var records = agentTasks.records.filter {
            $0.status == .running || $0.status == .waiting || ($0.status == .interrupted && $0.background != nil) || $0.background?.paused == true
        }
        var result = [DesktopInspectorRun]()
        for token in generatingTaskIDs {
            guard let active = activeTasks[token] else { continue }
            let match = records.firstIndex { $0.responseID == active.initialAssistantID }
            let run = match.map { records.remove(at: $0) }
            result.append(.init(id: token, title: active.title, started: active.startedAt, record: run, token: token))
        }
        for run in records {
            let work = dialogueWorkItemByConversation[run.conversationID]
            result.append(.init(id: run.id, title: run.title, started: run.createdAt, record: run, workItem: work))
        }
        return DesktopInspectorRun.ordered(result)
    }

    func changeDialogueTask(_ id: String, followup: String? = nil) {
        guard let macDialogue, !macDialogue.isStoppingOrTerminal(id) else { return }
        do {
            _ = try macDialogue.submit(deviceId: "local-mac", requestId: UUID().uuidString,
                text: followup ?? "", kind: followup == nil ? "stop" : "followup", workItemId: id)
        } catch { errorMessage = error.localizedDescription }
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

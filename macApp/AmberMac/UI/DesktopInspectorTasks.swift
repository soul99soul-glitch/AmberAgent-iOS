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
        var records = agentTasks.records.filter { $0.status == .running || $0.status == .waiting }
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                DesktopRunClock(started: item.started, waiting: item.waiting)
            }
            Text(DesktopHumanStatusPhrase.taskLine(phase: item.waiting ? "waiting_approval" : "running", steps: steps))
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
            HStack {
                if let token = item.token {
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
                    if let token = item.token { workspace.stopTask(token) }
                    else if let work = item.workItem { workspace.changeDialogueTask(work) }
                    else if let run = item.record { workspace.agentTasks.cancel(run.id) }
                }.foregroundStyle(DesktopTheme.danger)
            }.buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .padding(14)
        .desktopGlass(cornerRadius: 16)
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

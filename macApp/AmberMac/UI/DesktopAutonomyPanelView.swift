import SwiftUI

/// The host supplies current, authorized display data only. No model, timer,
/// settings store or workspace is started by opening this view.
struct AutonomyPanelSnapshot {
    struct Usage: Identifiable {
        let unit: String
        let suggested: Int
        let actual: Int?
        var userLock: Int?
        var id: String { unit }
        var exceeded: Bool { actual.map { $0 > suggested } ?? false }
    }

    struct Adjustment {
        enum Scope { case temporary, preference }
        let scope: Scope
        let reason: String
        /// Supplied only for an audit record the host can still reverse.
        var rollbackID: String?
    }

    struct Run: Identifiable {
        let id: String
        let date: Date
        let opportunity: String
        let result: String
        let source: String
        let usage: [Usage]
        var waitingSeconds: Int = 0
        var adjustment: Adjustment?
        var blocker: String?
        let nextStep: String
    }

    struct Habit: Identifiable {
        let id, scene, suggestion, status, source, resources: String
        let canUndo: Bool
    }

    struct Intent: Identifiable {
        let id: String
        let summary: String
        let status: String
    }

    enum Item: Equatable {
        case intent(String)
        case note(UUID)
    }

    var paused: Bool
    var runs: [Run] = []
    var intents: [Intent] = []
    var habits: [Habit] = []
    var notes: [DesktopAutonomyNotes.Note] = []
}

struct DesktopAutonomyPanelView: View {
    let snapshot: AutonomyPanelSnapshot
    let onPause: () -> Void
    let onClear: () -> Void
    let onForget: (AutonomyPanelSnapshot.Item) -> Void
    let onRollback: (String) -> Void
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(snapshot.paused ? "已暂停" : "自主运行", systemImage: snapshot.paused ? "pause.circle" : "sparkles")
                    Spacer()
                    if !snapshot.paused { Button("暂停", action: onPause) }
                    Button("清除…", role: .destructive) { confirmingClear = true }
                        .disabled(snapshot.intents.isEmpty && snapshot.notes.isEmpty)
                        .confirmationDialog("清除当前身份的意图和笔记？", isPresented: $confirmingClear) {
                            Button("清除意图和笔记", role: .destructive, action: onClear)
                        }
                }
            }
            Section("运行记录") {
                if snapshot.runs.isEmpty { empty }
                ForEach(snapshot.runs) { run in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(run.result).fontWeight(.medium)
                            Spacer()
                            Text(run.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        detail("缘由", run.opportunity)
                        detail("来源", run.source)
                        if run.usage.isEmpty { detail("花费", "未知") }
                        ForEach(run.usage) { value in
                            HStack(spacing: 10) {
                                Text(value.unit)
                                Text("建议 \(value.suggested)").foregroundStyle(.secondary)
                                Text("实际 \(value.actual?.formatted() ?? "未知")").fontWeight(value.exceeded ? .semibold : .regular)
                                if let cap = value.userLock {
                                    Label("已锁定 \(cap)", systemImage: "lock.fill").foregroundStyle(DesktopTheme.accent)
                                }
                            }.monospacedDigit()
                        }
                        detail("外部等待", "\(run.waitingSeconds) 秒（不计入运行）")
                        if let adjustment = run.adjustment {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(adjustment.scope == .temporary ? "仅本轮临时超出" : "改了以后的偏好")
                                        .font(.callout.weight(.medium))
                                    Text(adjustment.reason).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let id = adjustment.rollbackID {
                                    Button("回滚偏好") { onRollback(id) }.controlSize(.small)
                                }
                            }
                        }
                        if let blocker = run.blocker { detail("受阻", blocker) }
                        detail("下一步", run.nextStep)
                    }.padding(.vertical, 4)
                }
            }
            if !snapshot.habits.isEmpty {
                Section("习惯与试用") {
                    ForEach(snapshot.habits) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.scene).fontWeight(.medium)
                                Spacer()
                                if item.canUndo { Button("撤回建议") { onRollback(item.id) }.controlSize(.small) }
                            }
                            if !item.suggestion.isEmpty { Text(item.suggestion) }
                            if !item.resources.isEmpty { Text(item.resources) }
                            Text(item.status).font(.caption).foregroundStyle(.secondary)
                            Text(item.source).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("当前意图") {
                if snapshot.intents.isEmpty { empty }
                ForEach(snapshot.intents) { intent in
                    HStack {
                        Text(intent.summary)
                        Spacer()
                        Text(intent.status).font(.caption).foregroundStyle(.secondary)
                        forget(.intent(intent.id))
                    }
                }
            }
            Section("工作笔记") {
                if snapshot.notes.isEmpty { empty }
                ForEach(snapshot.notes) { note in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.summary).textSelection(.enabled)
                            Text(note.subtitle).font(.caption).foregroundStyle(.secondary)
                            Text("来源  \(note.sourceLabels)" + (note.expiresAt == .max ? "" : "  ·  \(Date(autonomyMillis: note.expiresAt).formatted()) 到期"))
                                .font(.caption).foregroundStyle(.secondary)
                            if let links = note.links, !links.isEmpty {
                                Text("网页参考  \(links.joined(separator: "、"))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Spacer()
                        forget(.note(note.id))
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private var empty: some View { Text("暂无").foregroundStyle(.secondary) }

    private func detail(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func forget(_ item: AutonomyPanelSnapshot.Item) -> some View {
        Button("忘掉", role: .destructive) { onForget(item) }.controlSize(.small)
    }
}

private extension DesktopAutonomyNotes.Note {
    var subtitle: String {
        let category = switch kind {
        case .observation: "观察"
        case .question: "疑问"
        case .idea: "想法"
        case .share: "想分享"
        }
        let status = switch state {
        case .privateNote: "仅记录"
        case .forLater: "仅供以后聊"
        case .sent: DesktopAutonomyContactGate.localReceipt
        case .declined: "不再提起"
        case .resolved: "已解决"
        }
        let degree = switch uncertainty {
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        }
        let scopeLabel = share == .account ? "共享" : "仅本机"
        let verifyLabel = verified == false ? "  ·  待核实" : ""
        return "\(scopeLabel)  ·  \(category)  ·  \(status)  ·  不确定性\(degree)\(verifyLabel)"
    }

    var sourceLabels: String {
        sources.map { source in
            let label = switch source.role {
            case .user: "用户原话"
            case .assistant: "助手回复"
            case .memory: "记忆"
            }
            return "\(label) #\(source.id.prefix(6))"
        }.joined(separator: "、")
    }
}

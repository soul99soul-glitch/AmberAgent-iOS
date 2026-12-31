import SwiftUI

struct DesktopAgentTasksView: View {
    @Bindable var workspace: DesktopWorkspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("任务工作台").font(DesktopTheme.serif(size: 22, weight: .semibold))
                    Text("查看工具调用、确认操作与执行结果。")
                        .font(.system(size: 13)).foregroundStyle(DesktopTheme.muted(colorScheme))
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error = workspace.agentTasks.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 13)).foregroundStyle(DesktopTheme.accent).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(workspace.agentTasks.records) { task in taskCard(task) }
                }
                .frame(maxWidth: .infinity)
            }
            .overlay {
                if workspace.agentTasks.records.isEmpty {
                    ContentUnavailableView("还没有工具任务", systemImage: "checklist", description: Text("在输入区开启工具并发送消息后，实际执行记录会显示在这里。"))
                }
            }
        }
        .padding(24)
        .frame(width: 740, height: 600)
        .background(DesktopTheme.background(colorScheme))
        .tint(DesktopTheme.accent)
    }

    private func taskCard(_ task: DesktopAgentTask) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    Label(task.status.title, systemImage: task.status.symbol)
                        .font(.system(size: 12)).foregroundStyle(task.status.color)
                }
                Spacer(minLength: 12)
                Button(workspace.summaries.contains(where: { $0.id == task.conversationID }) ? "查看记录" : "原会话已删除") {
                    workspace.openConversationRecord(task.conversationID); dismiss()
                }
                .disabled(!workspace.summaries.contains(where: { $0.id == task.conversationID }))
                if task.status == .running || task.status == .waiting {
                    Button("停止") { workspace.agentTasks.cancel(task.id) }
                }
            }
            Text(task.updatedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            if let error = task.error {
                Text(error).font(.system(size: 13)).foregroundStyle(DesktopTheme.inkTertiary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if task.approval != nil { DesktopToolApprovalCard(task: task, tasks: workspace.agentTasks) }
            if let result = task.resultText, !result.isEmpty {
                DisclosureGroup("任务结果") {
                    ScrollView {
                        Text(result).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 180).padding(.top, 8)
                }
            }
            if !task.transactions.isEmpty {
                DisclosureGroup("\(task.transactions.count) 次工具调用") {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(task.transactions, id: \.id) { transaction in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(transaction.name).font(.system(.callout, design: .monospaced).weight(.medium))
                                    Spacer()
                                    Text(transaction.stateTitle).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                                }
                                if let outcome = transaction.outcome { Text(outcome).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary) }
                                if let invocation = transaction.canonicalInvocation, !invocation.isEmpty {
                                    DisclosureGroup("调用详情") {
                                        ScrollView {
                                            Text(invocation).font(.system(size: 12, design: .monospaced))
                                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                        }.frame(maxHeight: 160).padding(.top, 5)
                                    }.font(.system(size: 12))
                                }
                                if let payload = transaction.resultPayload, !payload.isEmpty {
                                    DisclosureGroup("执行结果") {
                                        ScrollView {
                                            Text(payload).font(.system(size: 12, design: .monospaced))
                                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                        }.frame(maxHeight: 180).padding(.top, 5)
                                    }.font(.system(size: 12))
                                }
                            }
                            if transaction.id != task.transactions.last?.id { Divider() }
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .padding(16)
        .background(DesktopTheme.raised(colorScheme), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.border(colorScheme)))
    }
}

private extension DesktopToolTransaction {
    var stateTitle: String {
        switch state {
        case "prepared": "准备中"
        case "started": "执行中"
        case "waiting_user": "等待确认"
        case "finished": "已结束"
        case "outcome_unknown": "结果待核对"
        case "reconciled": "已核对"
        default: state
        }
    }
}

struct DesktopToolApprovalCard: View {
    let task: DesktopAgentTask
    let tasks: DesktopAgentTasks
    var compact = false
    @State private var detailsPresented = false
    @State private var appeared = false
    @State private var decided = false
    @State private var answer = ""

    var body: some View {
        if let approval = task.approval {
            VStack(alignment: .leading, spacing: 0) {
                if let question = approval.question {
                    Text(question.question).font(.system(size: 14, weight: .semibold))
                    ForEach(question.options ?? [], id: \.self) { option in
                        Button(option) { decide(true, answer: option) }.buttonStyle(.desktopActionPill)
                    }
                    HStack(spacing: 8) {
                        TextField("输入回答", text: $answer)
                        Button("回复") { decide(true, answer: answer) }
                            .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("跳过") { decide(false) }
                    }
                    .padding(.top, 8)
                    .disabled(decided)
                } else {
                    let humanTitle = approval.hostSummary ?? DesktopToolHumanDetailFormatter.humanTitle(for: approval.name, arguments: approval.arguments)
                    let humanReason = DesktopToolHumanDetailFormatter.sanitizeApprovalText(
                        approval.reason,
                        fallbackTitle: "请核对以下操作内容后允许或拒绝。"
                    )
                    let detailItems = DesktopToolHumanDetailFormatter.humanDetailItems(for: approval.name, arguments: approval.arguments)
                    HStack(spacing: 8) {
                        DesktopPulse()
                        Text(compact ? "待批准" : "等待你批准").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink)
                        if !compact {
                            Text(humanTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DesktopTheme.inkSecondary)
                                .lineLimit(1)
                        } else if approval.metadata.riskLevel == .l3 {
                            Text("高风险").font(.caption).foregroundStyle(DesktopTheme.danger)
                        }
                        Spacer(minLength: 8)
                        Button("查看详情") { detailsPresented = true }
                            .buttonStyle(.desktopActionPill)
                            .popover(isPresented: $detailsPresented) { details(approval) }
                    }
                    .padding(.bottom, 6)
                    if !compact {
                        Text(humanReason).font(.system(size: 13.5)).foregroundStyle(DesktopTheme.inkSecondary)
                            .lineSpacing(4).lineLimit(3)
                            .padding(.leading, 14)
                            .padding(.bottom, detailItems.isEmpty ? 4 : 10)
                    }
                    if !compact && !detailItems.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(detailItems.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(item.label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                        .frame(minWidth: 56, alignment: .leading)
                                    Text(item.value)
                                        .font(.system(size: 12))
                                        .foregroundStyle(DesktopTheme.ink)
                                        .lineLimit(3)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(DesktopTheme.paper, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline))
                        .padding(.leading, 14)
                    }
                    HStack(spacing: 8) {
                        if tasks.canExtendApproval(task), !DesktopToolRegistry.alwaysAsks(approval.name) {
                            Menu("仅这一次") {
                                Button("仅这一次") { decide(true) }
                                Button("本次会话 · \(DesktopTrustProfile.fullAutonomy.title)") { decide(true, scope: .conversation) }
                                Button("全局自动批准 · \(DesktopTrustProfile.fullAutonomy.title)") { decide(true, scope: .global) }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("选择批准范围后立即执行本次操作")
                        }
                        if !compact && approval.metadata.riskLevel == .l3 {
                            Text("高风险").font(.system(size: 11, weight: .medium)).foregroundStyle(DesktopTheme.danger)
                                .padding(.horizontal, 6).frame(height: 18)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DesktopTheme.danger.opacity(0.5)))
                        }
                        Spacer()
                        Button { decide(false) } label: {
                            Text("拒绝").font(.system(size: 13, weight: .medium)).padding(.horizontal, 14).frame(height: 30)
                                .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairlineStrong))
                        }
                        .buttonStyle(DesktopPressButtonStyle())
                        .keyboardShortcut(compact ? nil : KeyboardShortcut(.escape, modifiers: []))
                        Button { decide(true) } label: {
                            HStack(spacing: 8) {
                                Text("批准").font(.system(size: 13, weight: .medium))
                                if !compact { Text("⌘↩").font(.system(size: 12)).opacity(0.7) }
                            }
                            .foregroundStyle(DesktopTheme.paper)
                            .padding(.horizontal, 14).frame(height: 30)
                            .background(DesktopTheme.ink, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(DesktopPressButtonStyle())
                        .keyboardShortcut(compact ? nil : KeyboardShortcut(.return, modifiers: .command))
                    }
                    .padding(.top, compact ? 3 : 12)
                    .disabled(decided)
                }
            }
            .padding(compact ? 8 : 16)
            .background {
                RoundedRectangle(cornerRadius: 12).fill(DesktopTheme.card)
                    .overlay(RoundedRectangle(cornerRadius: 12).fill(RadialGradient(colors: [DesktopTheme.honey, DesktopTheme.honeySoft, .clear],
                        center: .topLeading, startRadius: 0, endRadius: 360)))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesktopTheme.honeyEdge))
                    .background(RoundedRectangle(cornerRadius: 12).inset(by: -4).fill(DesktopTheme.honeySoft))
                    .shadow(color: DesktopTheme.honey, radius: 16, y: 8)
            }
            .tint(DesktopTheme.accent)
            .scaleEffect(appeared ? 1 : 0.97)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 8)
            .onAppear { withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { appeared = true } }
            .onChange(of: approval.id) { _, _ in answer = ""; decided = false }
        }
    }

    private func decide(_ allow: Bool, answer: String? = nil, scope: DesktopApprovalScope = .once) {
        let cleaned = answer.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000)) }
        guard let call = task.approval?.id,
              let operation = tasks.decide(runID: task.id, toolID: call, allow: allow, answer: cleaned, scope: scope) else { return }
        decided = true
        Task {
            if !(await operation.value) { decided = false }
        }
    }

    private func details(_ approval: DesktopToolApproval) -> some View {
        let humanTitle = approval.hostSummary ?? DesktopToolHumanDetailFormatter.humanTitle(for: approval.name, arguments: approval.arguments)
        let humanReason = DesktopToolHumanDetailFormatter.sanitizeApprovalText(
            approval.reason,
            fallbackTitle: "请核对以下操作内容后允许或拒绝。"
        )
        let detailItems = DesktopToolHumanDetailFormatter.humanDetailItems(for: approval.name, arguments: approval.arguments)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(humanTitle).font(DesktopTheme.serif(size: 17, weight: .semibold)).lineLimit(1)
                Spacer()
                Button("完成") { detailsPresented = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(humanReason).font(.system(size: 13.5)).foregroundStyle(DesktopTheme.inkSecondary).lineSpacing(4)
                    if !detailItems.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(detailItems.enumerated()), id: \.offset) { _, item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                    Text(item.value)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(DesktopTheme.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20).frame(width: 480, height: 300)
    }
}

private extension DesktopAgentStatus {
    var title: String {
        switch self {
        case .running: "执行中"
        case .waiting: "等待确认"
        case .completed: "已完成"
        case .failed: "执行失败"
        case .cancelled: "已停止"
        case .interrupted: "已中断"
        case .outcomeUnknown: "需要核对结果"
        }
    }
    var symbol: String {
        switch self {
        case .running: "arrow.triangle.2.circlepath"
        case .waiting: "hand.raised"
        case .completed: "checkmark.circle"
        case .failed, .outcomeUnknown: "exclamationmark.circle"
        case .cancelled, .interrupted: "stop.circle"
        }
    }
    var color: Color {
        switch self {
        case .failed, .waiting, .outcomeUnknown: DesktopTheme.accent
        case .completed: DesktopTheme.inkTertiary
        default: DesktopTheme.inkTertiary
        }
    }
}

struct DesktopToolApprovalSettings: View {
    @Bindable var tasks: DesktopAgentTasks

    var body: some View {
        Group {
            Toggle("允许使用工具", isOn: $tasks.toolsEnabled).toggleStyle(.switch)
            Picker("工具审批", selection: $tasks.trustProfile) {
                ForEach(DesktopTrustProfile.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).disabled(!tasks.toolsEnabled)
            .help(tasks.trustProfile.shortDescription)
        }
    }
}


/// Historical messages are presented without a composer or a change of chat owner.
struct DesktopRecordDetail: View {
    let workspace: DesktopWorkspace
    let record: DesktopConversationSummary
    var resultMessageID: UUID? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: DesktopConversation?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(record.title).font(.headline).lineLimit(1)
                Spacer()
                if let directory = workspace.files.locations.existingDirectory(for: record.id),
                   FileManager.default.fileExists(atPath: directory.path) {
                    Button("在访达中打开文件夹") { NSWorkspace.shared.open(directory) }
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if failed {
                Text("暂时无法读取这条记录。")
            } else if let snapshot {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(snapshot.messages.filter { !$0.isHiddenFromTimeline && (resultMessageID == nil || resultMessageID == $0.id) }) { message in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(message.role == .user ? "请求" : "回复").font(.caption).foregroundStyle(.secondary)
                                if workspace.settings.intelligentUIEnabled, message.state == .complete, let surface = message.scheduledSurface {
                                    GenUINativeSurfaceView(surface: surface).environment(\.genUINativeActionsEnabled, false)
                                } else if resultMessageID != nil || message.hasScheduledCard {
                                    DesktopMarkdown(text: message.text, fontFamily: workspace.settings.messageFontFamily,
                                        fontSize: workspace.settings.messageFontSize, streaming: false, maxWidth: 510,
                                        messageID: message.id.uuidString, textPartIndex: 0, isMessageComplete: true)
                                        .environment(\.desktopIntelligentUIEnabled, false)
                                } else if !message.text.isEmpty { Text(verbatim: message.text).textSelection(.enabled) }
                                ForEach(message.tools) { tool in
                                    Label(DesktopToolHumanDetailFormatter.humanTitle(for: tool.name, arguments: tool.input),
                                          systemImage: "wrench.and.screwdriver").font(.callout)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else { ProgressView() }
            Spacer(minLength: 0)
        }
        .padding(20).frame(width: 560, height: 500)
        .task(id: record.id) {
            if workspace.conversations.contains(where: { $0.id == record.id }) {
                snapshot = try? await workspace.completeConversationSnapshot(for: record.id)
            } else {
                snapshot = try? await workspace.storage.load(record.id)
            }
            failed = snapshot == nil || (resultMessageID != nil && snapshot?.messages.contains(where: { $0.id == resultMessageID }) != true)
        }
    }
}

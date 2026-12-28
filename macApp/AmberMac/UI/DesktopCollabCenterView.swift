import SwiftUI

struct DesktopCollabPreferences: View {
    @AppStorage private var mode: DesktopCollabMode
    @AppStorage private var days: Int

    init(defaults: UserDefaults) {
        _mode = AppStorage(wrappedValue: .raw, DesktopCollabMode.key, store: defaults)
        _days = AppStorage(wrappedValue: 30, DesktopCollabMode.retentionKey, store: defaults)
    }

    var defaultSilent: Binding<Bool> {
        Binding(get: { mode == .silent }, set: { mode = $0 ? .silent : .raw })
    }

    var body: some View {
        Section("跨端协作") {
            Toggle("默认静默交付", isOn: defaultSilent)
                .toggleStyle(.switch)
                .help("开启后，结果留在「静默与来信」，不打断主对话。")
            Picker("本机已确认正文保留期", selection: $days) {
                ForEach([7, 30, 60], id: \.self) { Text("\($0) 天").tag($0) }
            }.help("待处理任务与仍在引用的附件会保留。")
        }
    }
}

struct DesktopCollabStep {
    enum State: String {
        case passed = "checkmark.circle.fill"
        case active = "circle.dotted"
        case approval = "exclamationmark.circle.fill"
        case failed = "xmark.circle.fill"
        case cancelled = "minus.circle.fill"

        static func terminal(_ phase: String) -> Self? {
            switch phase {
            case "failed", "error": .failed
            case "cancelled", "canceled": .cancelled
            case "completed", "done": .passed
            default: nil
            }
        }

        @MainActor var color: Color {
            switch self {
            case .passed: DesktopTheme.success
            case .active: DesktopTheme.accent
            case .approval: .orange
            case .failed: .red
            case .cancelled: .secondary
            }
        }
    }

    let text: String
    let state: State

    static func groups(_ branches: [DesktopCollabBranch], phase: String, approvalStatus: String?) -> [[Self]] {
        branches.map { branch in
            var steps = [Self]()
            for (index, event) in branch.timeline.enumerated() {
                let fields = event.objectValue
                let stage = (fields?["phase"]?.stringValue ?? fields?["status"]?.stringValue ?? "").lowercased()
                let text = fields?["statusLine"]?.displayText ?? event.displayText ?? title(stage)
                let last = index == branch.timeline.count - 1
                let state: State
                if let terminal = State.terminal(stage) {
                    state = terminal
                } else if last, let terminal = State.terminal(phase) {
                    state = terminal
                } else if stage == "waiting_approval" || (last && (phase == "waiting_approval" ||
                    (branch.approvalStatus ?? approvalStatus) == "pending")) {
                    state = .approval
                } else {
                    state = last ? .active : .passed
                }
                // A repeated line can carry a newer state, including the terminal outcome.
                if steps.last?.text == text { steps.removeLast() }
                steps.append(Self(text: text, state: state))
            }
            return steps
        }
    }

    private static func title(_ stage: String) -> String {
        switch stage {
        case "queued", "pending": "等待接手"
        case "running", "executing": "执行中"
        case "waiting_approval": "等待审批"
        case "completed", "done": "已完成"
        case "failed", "error": "执行失败"
        case "cancelled", "canceled": "已取消"
        case "skipped": "已跳过"
        default: "进度已更新"
        }
    }
}

struct DesktopCollabCenterView: View {
    @Bindable var workspace: DesktopWorkspace
    let jump: (DesktopTranscriptFocus) -> Void
    @State private var tasks: [DesktopCollabItem] = []
    private struct DetailKey: Equatable {
        let selection: String?
        let refreshed: Date
    }
    @State private var selection: String?
    @State private var detail: DesktopCollabItem?
    @State private var notice: String?
    @State private var loading = false
    @State private var refreshRevision = 0
    @State private var now = Date()

    private var store: DesktopCloudSelfStore? { workspace.cloudSelf }
    private var filter: DesktopCollabFilter { workspace.collabFilter }
    private var entries: [DesktopCollabEntry] {
        DesktopCollabEntry.merge(local: tasks, cloud: [],
            letters: workspace.externalLetters + workspace.archivedExternalLetters)
    }

    var body: some View {
        let all = entries
        let rows = all.filter { $0.belongs(to: filter) }
        let activeCount = all.count { $0.belongs(to: .active) }
        let unreadCount = all.count { $0.unread }
        let selected = rows.first { $0.id == selection } ?? rows.first
        VStack(spacing: 14) {
            HStack {
                Picker("跨端与来信", selection: $workspace.collabFilter) {
                    ForEach(DesktopCollabFilter.allCases, id: \.self) { facet in
                        let count = facet == .active ? activeCount : facet == .mail ? unreadCount : 0
                        Text(count > 0 ? "\(facet.rawValue) · \(count)" : facet.rawValue).tag(facet)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 460)
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { refreshRevision &+= 1 }
                    .labelStyle(.iconOnly).disabled(loading).help("刷新跨端记录")
            }
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if rows.isEmpty {
                if loading { ProgressView().frame(maxHeight: .infinity) }
                else {
                    ContentUnavailableView(filter == .active ? "暂无进行中或待处理的任务"
                        : filter == .mail ? "暂无静默交付或外部来信" : "暂无跨端记录",
                        systemImage: filter == .active ? "checkmark.circle" : "tray")
                }
            } else {
                HSplitView {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            if filter == .all {
                                ForEach(DesktopCollabDay.allCases, id: \.self) { day in
                                    let group = rows.filter { DesktopCollabDay($0.date, now: now) == day }
                                    if !group.isEmpty {
                                        Text(day.rawValue).font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 8)
                                        list(group, selected: selected?.id)
                                    }
                                }
                            } else { list(rows, selected: selected?.id) }
                        }.padding(.trailing, 12)
                    }.frame(minWidth: 198, idealWidth: 254, maxWidth: 330)
                    ScrollView {
                        Group {
                            switch selected {
                            case .letter(let letter): DesktopExternalLetterDetail(workspace: workspace, letter: letter)
                            case .task(let item):
                                if let detail, item.matches(detail) { taskDetail(detail) }
                                else { ProgressView() }
                            case nil: EmptyView()
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 16)
                    }.frame(minWidth: 240).id(selected?.id)
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: refreshRevision) { await refresh() }
        .onChange(of: filter) { selection = nil; notice = nil }
        .task(id: DetailKey(selection: selected?.id, refreshed: now)) {
            detail = nil
            if case .task(let item) = selected { await load(item) }
        }
    }

    private func list(_ rows: [DesktopCollabEntry], selected: String?) -> some View {
        ForEach(rows) { entry in
            let highlighted = selected == entry.id
            Button {
                selection = entry.id
                notice = nil
            } label: {
                DesktopCollabRow(entry: entry, store: store, now: now, showUnread: filter == .mail)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(highlighted ? DesktopTheme.honeySoft : .clear, in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
        }
    }

    private func taskDetail(_ item: DesktopCollabItem) -> some View {
        let branches = item.branches ?? []
        return VStack(alignment: .leading, spacing: 14) {
            if item.prunedAtMs != nil {
                Text("正文已过保留期").foregroundStyle(.secondary)
            } else {
                let requests = branches.compactMap { $0.request?.displayText }
                section("请求", requests.isEmpty ? item.requestPreview?.nonblank ?? "未保留请求内容" : requests.joined(separator: "\n"))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("进展").font(.headline)
                Text(item.subtitle(store)).foregroundStyle(.secondary)
                let groups = DesktopCollabStep.groups(branches, phase: item.phase, approvalStatus: item.approvalStatus)
                ForEach(Array(groups.enumerated()), id: \.offset) { index, steps in
                    if groups.count > 1, !steps.isEmpty {
                        Text("分支 \(index + 1)").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Label {
                            Text(verbatim: step.text).foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: step.state.rawValue).foregroundStyle(step.state.color)
                        }.font(.callout)
                    }
                }
                if let approval = item.approvalStatus ?? branches.compactMap(\.approvalStatus).first,
                   let label = ["pending": "等待审批", "approved": "已批准", "rejected": "已拒绝"][approval],
                   groups.last(where: { !$0.isEmpty })?.last?.text != label {
                    Text(label).font(.callout)
                }
            }
            if item.prunedAtMs == nil {
                ForEach(Array(branches.enumerated()), id: \.offset) { index, branch in
                    if let result = branch.result?.displayText {
                        section("结果", result)
                        quoteButton(result, item: item, index: index)
                    } else if let raw = branch.result, raw != .null, !raw.collabText.isEmpty {
                        DisclosureGroup("查看结果原文") {
                            Text(verbatim: raw.collabText).textSelection(.enabled)
                        }
                        quoteButton(raw.collabText, item: item, index: index)
                    }
                }
                if !branches.contains(where: { $0.result?.displayText != nil }), let preview = item.resultPreview?.nonblank {
                    section("结果", preview)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(item) }
                VStack(alignment: .leading) { actions(item) }
            }
            Divider()
            DisclosureGroup("记录信息") {
                VStack(alignment: .leading, spacing: 5) {
                    Text("交付方式 · \(item.deliveryMode.title)")
                    Text("交付编号 · \(item.deliveryId)")
                    Text("结果版本 · \(item.resultVersion)")
                    ForEach(Array(branches.enumerated()), id: \.offset) { _, branch in
                        if item.prunedAtMs == nil, let raw = branch.request, raw != .null, raw.displayText == nil {
                            Text(verbatim: raw.collabText)
                        }
                        if let id = branch.workItemId ?? branch.callId ?? branch.roundtripId { Text("任务编号 · \(id)") }
                        if let error = branch.errorCode { Text("错误代码 · \(error)") }
                        if let refs = branch.attachmentRefs, !refs.isEmpty { Text("附件 · " + refs.joined(separator: "、")) }
                    }
                }.font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 14))
    }

    private func quoteButton(_ result: String, item: DesktopCollabItem, index: Int) -> some View {
        Button("引用继续聊", systemImage: "quote.bubble") {
            if !workspace.quoteCollabResult(result, delivery: item.deliveryId, branch: index) {
                notice = "请先选择对话并处理已有引用。"
            }
        }
    }

    private func section(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            Text(verbatim: body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func actions(_ item: DesktopCollabItem) -> some View {
        if filter == .mail && item.isSilentResult {
            Button(item.unread ? "标为已读" : "标为未读") { change(item, unread: !item.unread) }
        }
        Button(item.isArchived ? "取消归档" : "归档") { change(item, archived: !item.isArchived) }
        Button("跳回原对话") {
            Task {
                guard let target = await workspace.collabTarget(item), detail?.matches(item) == true,
                      workspace.activeSurface == .personalTasks, workspace.taskSection == .crossDevice
                else { notice = "找不到原对话或原消息。"; return }
                jump(target)
            }
        }
        if item.summaryFailed == true && item.retryable == true {
            Button("重试汇总") {
                Task {
                    if await store?.retrySummary(item) == true { refreshRevision &+= 1 }
                    else { notice = "暂时无法汇总，请稍后再试。" }
                }
            }
        }
    }

    private func change(_ item: DesktopCollabItem, unread: Bool? = nil, archived: Bool? = nil) {
        Task {
            do {
                try await store?.changeCenterView(item, unread: unread, archived: archived)
                refreshRevision &+= 1
            } catch { notice = "未能保存，请稍后重试。" }
        }
    }

    private func load(_ item: DesktopCollabItem) async {
        let value = try? await store?.centerDetail(item)
        guard !Task.isCancelled else { return }
        var current = value ?? item
        current.requestPreview = current.requestPreview?.nonblank ?? item.requestPreview?.nonblank
        current.resultPreview = current.resultPreview?.nonblank ?? item.resultPreview?.nonblank
        detail = current
        if value == nil { notice = "暂时无法读取详情。" }
    }

    private func refresh() async {
        guard let store else { return }
        loading = true
        notice = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            try? await store.syncCollabCenter()
            try Task.checkCancellation()
            let items = try await store.centerItems()
            guard !Task.isCancelled else { return }
            tasks = items
            now = Date()
        } catch { if !Task.isCancelled { notice = "暂时无法刷新跨端记录。" } }
    }
}

@MainActor private extension DesktopCollabItem {
    func role(_ store: DesktopCloudSelfStore?) -> String {
        roleText(local: store?.connection?.deviceId) { id in
            store?.pairedDevicesCapabilities.first { $0.deviceId == id }?.deviceName
        }
    }

    func subtitle(_ store: DesktopCloudSelfStore?) -> String {
        role(store) + " · " + statusText + (isArchived ? " · 已归档" : "")
    }
}

private struct DesktopCollabRow: View {
    let entry: DesktopCollabEntry
    let store: DesktopCloudSelfStore?
    let now: Date
    let showUnread: Bool
    @State private var localPreview: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if showUnread && entry.unread {
                    Circle().fill(.red).frame(width: 6, height: 6).accessibilityLabel("未读")
                }
                switch entry {
                case .letter(let letter): Text(verbatim: letter.text)
                case .task(let item): Text(verbatim: item.preview ?? localPreview ?? item.role(store) + "的任务")
                }
            }.font(.headline).foregroundStyle(DesktopTheme.ink).lineLimit(2)
            HStack(spacing: 6) {
                switch entry {
                case .letter(let letter):
                    Text(letter.sender + (letter.archived ? " · 已归档" : letter.pending ? " · 待回复" : " · 来信"))
                case .task(let item): Text(item.subtitle(store))
                }
                Spacer(minLength: 0)
                Text(DesktopCollabDay.timestamp(entry.date, now: now)).fixedSize()
            }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .task(id: now) {
            localPreview = nil
            guard case .task(let item) = entry, item.preview == nil, item.prunedAtMs == nil,
                  let actor = store?.connection?.deviceId, let storage = store?.collabStorage,
                  let local = try? await storage.detail(actor, task: item.taskId, version: item.resultVersion),
                  !Task.isCancelled, item.matches(local) else { return }
            localPreview = local.preview
        }
    }
}

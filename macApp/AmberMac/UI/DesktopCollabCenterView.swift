import SwiftUI

struct DesktopCollabPreferences: View {
    @AppStorage private var mode: DesktopCollabMode
    @AppStorage private var days: Int

    init(defaults: UserDefaults) {
        _mode = AppStorage(wrappedValue: .raw, DesktopCollabMode.key, store: defaults)
        _days = AppStorage(wrappedValue: 30, DesktopCollabMode.retentionKey, store: defaults)
    }

    var body: some View {
        Section("跨端协作") {
            Picker("默认交付方式", selection: $mode) {
                ForEach(DesktopCollabMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }.help("仅对新任务生效。旧设备使用原文直达。")
            Picker("本机已确认正文保留期", selection: $days) {
                ForEach([7, 30, 60], id: \.self) { Text("\($0) 天").tag($0) }
            }.help("待处理任务与仍在引用的附件会保留。")
        }
    }
}

struct DesktopCollabCenterView: View {
    let workspace: DesktopWorkspace
    let jump: (DesktopTranscriptFocus) -> Void
    @State private var bucket = DesktopCollabBucket.inbox
    @State private var local: [DesktopCollabItem] = []
    @State private var remote: [DesktopCollabItem] = []
    @State private var selection: String?
    @State private var detail: DesktopCollabItem?
    @State private var notice: String?
    @State private var loading = false

    private var store: DesktopCloudSelfStore? { workspace.cloudSelf }
    private var entries: [DesktopCollabEntry] {
        DesktopCollabEntry.merge(local: local, cloud: remote,
            letters: workspace.externalLetters + workspace.archivedExternalLetters).filter { $0.buckets.contains(bucket) }
    }

    var body: some View {
        let rows = entries
        let selected = rows.first { $0.id == selection }
        VStack(spacing: 12) {
            HStack {
                Picker("视图", selection: $bucket) {
                    ForEach(DesktopCollabBucket.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
                Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .labelStyle(.iconOnly).disabled(loading)
            }
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if rows.isEmpty {
                if loading { ProgressView().frame(maxHeight: .infinity) }
                else { ContentUnavailableView("暂无\(bucket.title)记录", systemImage: "tray") }
            } else {
                HSplitView {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(rows) { entry in
                                let selected = selection == entry.id
                                Button { selection = entry.id } label: {
                                    row(entry)
                                        .foregroundStyle(DesktopTheme.ink)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12).padding(.vertical, 4)
                                        .background(selected ? DesktopTheme.paperDeep : .clear,
                                                    in: RoundedRectangle(cornerRadius: 10))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }.padding(.trailing, 12)
                    }.frame(minWidth: 156, idealWidth: 208, maxWidth: 280)
                    ScrollView {
                        Group {
                            switch selected {
                            case .letter(let letter): DesktopExternalLetterDetail(workspace: workspace, letter: letter)
                            case .task(let item):
                                if let detail, item.matches(detail) { taskDetail(detail) }
                                else { ProgressView() }
                            case nil: ContentUnavailableView("选择一条协作记录", systemImage: "tray")
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 16)
                    }.frame(minWidth: 240)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await refresh() }
        .onChange(of: bucket) { selection = entries.first?.id; notice = nil }
        .task(id: selected?.id) {
            notice = nil
            detail = nil
            if case .task(let item) = selected { await load(item) }
        }
    }

    private func name(_ id: String?) -> String {
        guard let id else { return "其他设备" }
        if id == store?.connection?.deviceId { return "本机" }
        if id == "cloud" { return "云端" }
        return store?.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName ?? id
    }

    private func status(_ item: DesktopCollabItem) -> String {
        if item.aliasConflict == true { return "待核对来源" }
        if item.state == "orphaned" { return "原会话不可用" }
        if item.summaryFailed == true { return "汇总失败" }
        if item.missingAttachment == true { return "附件待补齐" }
        if item.approvalStatus == "pending" { return "待审批" }
        if item.phase == "failed" { return "执行失败" }
        if item.phase == "cancelled" { return "已取消" }
        if item.buckets.contains(.running) { return "执行中" }
        return item.historyOnly == true ? "历史记录" : "已完成"
    }

    private func row(_ entry: DesktopCollabEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if entry.unread { Circle().fill(DesktopTheme.accent).frame(width: 6, height: 6).accessibilityLabel("未读") }
                switch entry {
                case .letter(let letter): Text(letter.sender)
                case .task(let item): Text(name(item.owner) + " → " + name(item.executor))
                }
            }.font(.headline).lineLimit(1)
            switch entry {
            case .letter(let letter): Text(verbatim: letter.text).lineLimit(2)
            case .task(let item): Text(status(item) + " · " + item.deliveryMode.title)
            }
            if let date = entry.date { Text(date, style: .relative).font(.caption).foregroundStyle(.secondary) }
        }.padding(.vertical, 6)
    }

    private func taskDetail(_ item: DesktopCollabItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(name(item.owner) + " → " + name(item.executor)).font(.title3.weight(.semibold))
            Text("\(status(item)) · \(item.deliveryMode.title) · 结果版本 \(item.resultVersion)")
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { actions(item) }
                VStack(alignment: .leading) { actions(item) }
            }
            if item.prunedAtMs != nil { Text("正文已过保留期").foregroundStyle(.secondary) }
            ForEach(Array((item.branches ?? []).enumerated()), id: \.offset) { index, branch in
                VStack(alignment: .leading, spacing: 10) {
                    if let id = branch.workItemId ?? branch.callId ?? branch.roundtripId {
                        Text("分支 · " + id).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let request = branch.request { section("原始请求", request.collabText) }
                    if !branch.timeline.isEmpty {
                        Text("进度").font(.headline)
                        ForEach(Array(branch.timeline.enumerated()), id: \.offset) { _, event in
                            Label(event.objectValue?["statusLine"]?.stringValue ?? event.objectValue?["phase"]?.stringValue
                                ?? event.collabText, systemImage: "circle.fill").font(.callout)
                        }
                    }
                    if let approval = branch.approvalStatus ?? item.approvalStatus {
                        section("审批", ["pending": "等待处理", "approved": "已批准", "rejected": "已拒绝"][approval] ?? approval)
                    }
                    if let error = branch.errorCode { section("未完成原因", error) }
                    if let result = branch.result, !result.collabText.isEmpty {
                        section("原始结果", result.collabText)
                        Button("引用结果继续讨论", systemImage: "quote.bubble") {
                            if !workspace.quoteCollabResult(result.collabText, delivery: item.deliveryId, branch: index) {
                                notice = "请先选择对话并处理已有引用。"
                            }
                        }
                    }
                    if let refs = branch.attachmentRefs, !refs.isEmpty { section("附件引用", refs.joined(separator: "\n")) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 14))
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
        Button(item.unread ? "标为已读" : "标为未读") { change(item, unread: !item.unread) }
        Button(bucket == .archive ? "取消归档" : "归档") { change(item, archived: bucket != .archive) }
        Button("回到原会话") {
            Task {
                guard let target = await workspace.collabTarget(item), detail?.matches(item) == true,
                      workspace.activeSurface == .externalInbox else { notice = "找不到原会话或原消息。"; return }
                jump(target)
            }
        }
        if item.summaryFailed == true && item.retryable == true {
            Button("重试汇总") {
                Task {
                    if await store?.retrySummary(item) == true { await refresh() }
                    else { notice = "暂时无法汇总，请稍后再试。" }
                }
            }
        }
    }

    private func change(_ item: DesktopCollabItem, unread: Bool? = nil, archived: Bool? = nil) {
        Task {
            do {
                try await store?.changeCenterView(item, unread: unread, archived: archived)
                await refresh()
            } catch { notice = "未能保存，请稍后重试。" }
        }
    }

    private func load(_ item: DesktopCollabItem) async {
        let value = try? await store?.centerDetail(item)
        guard !Task.isCancelled, selection == "task:" + item.taskId else { return }
        detail = value ?? item
        if value == nil { notice = "暂时无法读取详情。" }
    }

    private func refresh() async {
        guard let store, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            try? await store.syncCollabCenter()
            let items = try await store.centerItems()
            guard !Task.isCancelled else { return }
            local = items.local
            remote = items.remote
            if let selected = entries.first(where: { $0.id == selection }) {
                if case .task(let item) = selected { await load(item) }
            } else { selection = entries.first?.id }
        } catch { notice = "暂时无法刷新协作记录。" }
    }
}

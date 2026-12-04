import SwiftUI

struct WatchTaskRootView: View {
    @ObservedObject var model: WatchTaskViewModel
    @ObservedObject private var store: WatchLocalStore
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cancelRunId: String?
    @State private var confirmsClear = false
    @State private var discardedDraftKey: String?
    @StateObject private var speech = WatchSpeech()

    init(model: WatchTaskViewModel) {
        self.model = model
        _store = ObservedObject(wrappedValue: model.store)
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            VStack(spacing: 4) {
                HStack(spacing: 7) {
                    ZStack {
                        Capsule().frame(width: 5, height: 14).rotationEffect(.degrees(35)).offset(x: -3, y: -1)
                        Circle().frame(width: 8, height: 8).offset(x: 4, y: 3)
                    }
                    .frame(width: 16, height: 18)
                    .scaleEffect(0.9)
                    .foregroundStyle(model.accentPalette.accent.color)
                    .phaseAnimator(logoBreathes ? [1, 0.4] : [1]) { logo, opacity in
                        logo.opacity(opacity)
                    } animation: { _ in .easeInOut(duration: 1.2) }
                    .accessibilityHidden(true)
                    Text("Amber").font(.system(size: 18, weight: .medium))
                }
                .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38, alignment: .bottomLeading)
                .padding(.horizontal, 14)
                if store.settings.asksFirst { askButton.padding(.horizontal, 6) }
                page(spacing: 4) { home }.clipped()
                if !store.settings.asksFirst { askButton.padding(.horizontal, 9) }
            }
                .padding(.bottom, store.settings.asksFirst ? 0 : 12)
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .navigationTitle("")
                .toolbar(.visible, for: .navigationBar)
                .navigationDestination(for: WatchRoute.self) { route in
                    Group {
                    switch route {
                    case .compose(let key): page { composer(key: key) }.navigationTitle(composerTitle(key))
                    case .task(let runId): page { task(runId: runId) }.navigationTitle(t("任务"))
                        .onDisappear { speech.stop() }
                    case .agent(let id): agentDetailScreen(id: id)
                        .onDisappear { speech.stop() }
                    case .recent: page { recent }.navigationTitle(t("近期动态"))
                    case .activity(let entry): page { activity(entry) }.navigationTitle(t("成果详情"))
                        .onAppear { store.markViewed(entry) }
                        .onDisappear { speech.stop() }
                    case .conversation(let id): page { conversation(id: id) }.navigationTitle(t("对话"))
                    case .note(let id): page { note(id: id) }.navigationTitle(t("随手记"))
                    case .settings: page { settings }.navigationTitle(t("设置与连接"))
                    }
                    }
                    .toolbar(.visible, for: .navigationBar)
                }
        }
        .tint(model.accentPalette.accent.color)
        .environment(\.locale, WatchTaskLocalization.language(for: model.snapshot.languageCode).resolvedLocale())
        .confirmationDialog(t("取消当前任务？"), isPresented: Binding(
            get: { cancelRunId != nil }, set: { if !$0 { cancelRunId = nil } }
        ), titleVisibility: .visible) {
            Button(t("取消任务"), role: .destructive) {
                if let runId = cancelRunId { model.perform(.cancel, expectedRunId: runId) }
                cancelRunId = nil
            }
            Button(t("继续任务"), role: .cancel) {}
        } message: { Text(t("已经生成的内容会保留在 iPhone。")) }
        .confirmationDialog(t("清除手表缓存？"), isPresented: $confirmsClear, titleVisibility: .visible) {
            Button(t("清除缓存"), role: .destructive) { model.clearCache() }
        } message: { Text(t("不会删除 iPhone 会话。未同步笔记和未发送草稿会受到保护。")) }
        .confirmationDialog(t("丢弃这份草稿？"), isPresented: Binding(
            get: { discardedDraftKey != nil }, set: { if !$0 { discardedDraftKey = nil } }
        ), titleVisibility: .visible) {
            Button(t("丢弃草稿"), role: .destructive) {
                if let key = discardedDraftKey {
                    store.removeDraft(key: key)
                    if store.draft(forKey: key) == nil, !model.path.isEmpty { model.path.removeLast() }
                }
                discardedDraftKey = nil
            }
        } message: { Text(t("如果发送结果未知，请先在 iPhone 核实；丢弃草稿不会取消已接收的任务。")) }
    }

    private func page<Content: View>(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                if isLuminanceReduced && !store.settings.showContentPreview {
                    Label(t(phaseTitle), systemImage: phaseSymbol).font(.headline)
                    Label(t("抬腕查看内容"), systemImage: "lock.fill").font(.caption)
                } else {
                    if model.isRefreshing { ProgressView(t("正在同步")) }
                    content()
                    if let message = model.statusMessage {
                        Text(message).font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("watch.status")
                    }
                    if let error = store.storageError {
                        Label(t(error), systemImage: "exclamationmark.triangle")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6).padding(.bottom, 10)
        }
        .contentMargins(.top, 0, for: .scrollContent)
        #if DEBUG
        .defaultScrollAnchor(ProcessInfo.processInfo.arguments.contains("-amber-watch-scroll-bottom") ? .bottom
                             : ProcessInfo.processInfo.arguments.contains("-amber-watch-scroll-middle") ? .center : nil)
        #endif
    }

    @ViewBuilder private var home: some View {
        if !model.agents.isEmpty {
            agentOverviewHeader
            VStack(spacing: 6) {
                ForEach(model.agents) { agent in
                    agentRow(agent)
                }
            }
        } else if model.showsCurrentTask {
            Button { model.path.append(.task(model.snapshot.runId)) } label: {
                WatchResultCard(status: currentTaskCardStatus, symbol: phaseSymbol,
                    title: model.snapshot.headline,
                    summary: model.snapshot.summary ?? model.snapshot.detail ?? "",
                    updatedAt: model.snapshot.updatedAt, palette: model.accentPalette)
            }
            .buttonStyle(.plain).privacySensitive()
            .accessibilityIdentifier("watch.current-task")
        } else if let entry = model.activities.first {
            Button { model.openActivity(entry) } label: {
                WatchResultCard(status: activityStatusLabel(for: entry), symbol: entry.statusSymbol,
                    title: entry.resultTitle ?? entry.title, summary: entry.summary, updatedAt: entry.updatedAt,
                    palette: model.accentPalette)
                    .accessibilityValue(!store.hasViewed(entry) ? t("未读") : "")
            }
            .buttonStyle(.plain).privacySensitive()
            .accessibilityIdentifier("watch.latest-result")
        } else {
            WatchResultCard(status: "Amber", symbol: "sparkles", title: t("准备好了"),
                summary: t("问一个问题，或先记下一点想法。"), palette: model.accentPalette)
                .accessibilityIdentifier("watch.empty-home")
        }
        Button { model.path.append(.recent) } label: {
            HStack {
                Text(t("近期动态"))
                Spacer(minLength: 4)
                if model.activities.contains(where: { !store.hasViewed($0) }) {
                    Circle().fill(model.accentPalette.accent.color).frame(width: 5, height: 5).accessibilityHidden(true)
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 28)
            .foregroundStyle(Color.white.opacity(0.66))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(model.activities.contains(where: { !store.hasViewed($0) }) ? t("未读") : "")
        .accessibilityIdentifier("watch.activities")
        Button { model.compose(mode: .note) } label: {
            Label(t("随手记"), systemImage: "square.and.pencil").font(.caption)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("watch.note")
        if model.library == nil || model.library?.isConfigured == false {
            card {
                Text(t("先连接 iPhone 上的 Amber")).font(.caption.weight(.semibold))
                Text(t(model.library?.configurationMessage ?? "在 iPhone 打开 Amber 并配置模型。问题由手机上的助手处理；记事可以先保存在手表。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        if let quickActions = model.library?.quickActions, !quickActions.isEmpty {
            sectionTitle("快捷动作")
            ForEach(quickActions) { action in
                Button { model.compose(mode: .ask, quickAction: action) } label: {
                    Label(action.title, systemImage: "bolt.fill").font(.caption)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity)
                .privacySensitive()
            }
        }
        if !store.drafts.isEmpty {
            sectionTitle("未发送草稿")
            ForEach(store.drafts) { draft in
                navigationButton(t(draft.composerMode == .note ? "记事草稿" : "问题草稿"),
                                 symbol: draft.pendingRequest == nil ? "pencil" : "clock", route: .compose(draft.key))
            }
        }
        Button { model.path.append(.settings) } label: {
            HStack(spacing: 6) {
                Image(systemName: "gearshape")
                    .font(.caption2.weight(.semibold))
                Text(t("设置"))
                    .font(.caption2.weight(.medium))
                Spacer(minLength: 4)
                Circle()
                    .fill(model.isPhoneReachable ? Color.green : Color.orange)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
                Text(compactConnectionTag)
                    .font(.caption2)
                    .foregroundStyle(model.isPhoneReachable ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 28)
            .foregroundStyle(Color.white.opacity(0.74))
            .background(Color.white.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("watch.settings")
    }

    private var askButton: some View {
        Button { model.compose(mode: .ask) } label: {
            Label(t("问 Amber"), systemImage: "mic.fill")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
                .foregroundStyle(model.accentPalette.onAccent.color)
                .background(model.accentPalette.accent.color, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .handGestureShortcut(.primaryAction, isEnabled: model.path.isEmpty)
        .accessibilityIdentifier("watch.ask")
    }

    @ViewBuilder private func composer(key: String) -> some View {
        if let draft = store.draft(forKey: key) {
            if let targetName = draft.replyTargetName, !targetName.isEmpty {
                let target = model.effectiveTargetOrigin(for: draft)
                Label(
                    "\(t("回复")) \(targetName)",
                    systemImage: target.symbolName
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            } else if draft.conversationId != nil {
                sectionTitle("继续原对话")
            } else if draft.composerMode == .ask {
                let target = model.effectiveTargetOrigin(for: draft)
                Label(
                    "\(t("发往")) \(target.localizedTitle(languageCode: model.snapshot.languageCode))",
                    systemImage: target.symbolName
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            }
            if draft.pendingRequest != nil {
                card {
                    Text(t("正在确认是否已接收")).font(.caption.weight(.semibold))
                    Text(t("原文已锁定。重新确认使用同一请求，不会另发一条新问题。"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            let template = model.template(for: draft)
            let sentText = template?.filled(with: draft.text) ?? draft.text
            if draft.pendingRequest != nil || (draft.quickActionId != nil && template == nil) {
                Text(template?.filled(with: draft.text) ?? draft.text)
                    .font(.body).fixedSize(horizontal: false, vertical: true).privacySensitive()
            } else {
                TextField(t(template == nil ? "听写或输入" : "填写空白处"), text: Binding(
                    get: { store.draft(forKey: key)?.text ?? "" },
                    set: { model.handleComposerTextChange(key: key, newText: $0) }
                ), axis: .vertical)
                .lineLimit(3...8)
                .onSubmit { model.submitIfDirectSendEnabled(key: key) }
                .accessibilityIdentifier("watch.composer")
                if let template {
                    // Shows exactly what will be sent once the blank is filled.
                    Text(draft.text.isEmpty ? template.prompt : template.filled(with: draft.text) ?? draft.text)
                        .font(.body).foregroundStyle(draft.text.isEmpty ? Color.secondary : Color.primary)
                        .fixedSize(horizontal: false, vertical: true).privacySensitive()
                } else if !draft.text.isEmpty {
                    // watchOS renders TextField as a compact input launcher;
                    // show the complete text separately for review before sending.
                    Text(draft.text).font(.body).fixedSize(horizontal: false, vertical: true).privacySensitive()
                }
            }
            if sentText.count > 2_000 {
                Text(t("内容超出 2000 字上限")).font(.caption2).foregroundStyle(.red)
            }
            if model.isSending { ProgressView(t("正在发送")) }
            actionButton(t(draft.composerMode == .note ? "保存记事" : draft.pendingRequest != nil ? "确认接收结果" : "发送")) {
                model.submitDraft(key: key)
            }
            .buttonStyle(.borderedProminent)
            .handGestureShortcut(.primaryAction, isEnabled: model.path.last == .compose(key))
            .disabled(model.isSending || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sentText.count > 2_000)
            .accessibilityIdentifier("watch.submit")
            if draft.composerMode == .ask, !model.isPhoneReachable {
                Text(t("无法连接 iPhone，问题已保留为草稿")).font(.caption2).foregroundStyle(.orange)
            }
            actionButton(t("丢弃草稿"), role: .destructive) { discardedDraftKey = key }
                .disabled(model.isSending)
        } else { Text(t("这份草稿已处理")) }
    }

    @ViewBuilder private func task(runId: String) -> some View {
        if runId != model.snapshot.runId {
            Text(t("这项任务已不在当前快照中")).font(.headline)
            Text(t("请在最近记录或 iPhone 中查看原任务。")).font(.caption)
            navigationButton(t("最近记录"), symbol: "clock", route: .recent)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack {
                    taskPhaseLabel.fixedSize()
                    Spacer(minLength: 4)
                    taskUpdateTime.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    taskPhaseLabel
                    taskUpdateTime
                }
            }
            if !model.snapshot.headline.isEmpty {
                Text(model.snapshot.headline).font(.headline)
                    .fixedSize(horizontal: false, vertical: true).privacySensitive()
            }
            if model.snapshot.decision == nil, !["completed", "failed", "cancelled"].contains(model.snapshot.phase),
               let detail = model.snapshot.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            if let metric = model.snapshot.metricText { Text(metric).font(.caption.monospacedDigit()) }
            if let decision = model.snapshot.decision { decisionCard(decision, runId: runId) }
            if let summary = model.snapshot.summary, !summary.isEmpty {
                card {
                    sectionTitle("回答节选")
                    Text(summary).font(.body).fixedSize(horizontal: false, vertical: true)
                }.privacySensitive()
                speakButton(summary)
            }
            if model.isSending { ProgressView(t("正在发送")) }
            if model.snapshot.actions.contains(.retry) {
                actionButton(t("重试")) { model.perform(.retry, expectedRunId: runId) }.disabled(!model.canControl)
            }
            if model.snapshot.actions.contains(.cancel) {
                actionButton(t("取消任务"), role: .destructive) { cancelRunId = runId }.disabled(!model.canControl)
            }
            if ["completed", "failed", "cancelled"].contains(model.snapshot.phase), let id = model.snapshot.conversationId {
                actionButton(t("继续追问")) { model.compose(mode: .ask, conversationId: id) }
            }
            if model.snapshot.actions.contains(.openOnPhone) {
                actionButton(t("在 iPhone 继续")) { model.perform(.openOnPhone, expectedRunId: runId) }.disabled(!model.canControl)
            }
            if !model.isPhoneReachable { Text(t("连接 iPhone 后可继续操作")).font(.caption2).foregroundStyle(.orange) }
            actionButton(t("刷新")) { model.refresh() }.disabled(model.isBusy)
        }
    }

    private var taskPhaseLabel: some View {
        Label(currentTaskCardStatus, systemImage: phaseSymbol).font(.caption.weight(.semibold))
    }

    @ViewBuilder private var taskUpdateTime: some View {
        if model.snapshot.updatedAt != .distantPast {
            Text(model.snapshot.updatedAt, style: .time).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func decisionCard(_ decision: WatchDecision, runId: String) -> some View {
        let visibleOptions = decision.visibleOptionsForWatch
        let doubleTapOptionId = decision.doubleTapPrimaryOptionId
        return card {
            if !decision.title.isEmpty { Text(decision.title).font(.headline) }
            HStack(spacing: 6) {
                if decision.type == .approval {
                    Label(t(decision.riskLevel == .low ? "低风险" : decision.riskLevel == .medium ? "中等风险" : "高风险"), systemImage: "shield.lefthalf.filled")
                        .font(.caption2).foregroundStyle(decision.blocksWatchApproval ? .orange : .secondary)
                }
                if let origin = decision.origin {
                    Label(origin.localizedTitle(languageCode: model.snapshot.languageCode), systemImage: origin.symbolName)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(decision.body).font(.body).fixedSize(horizontal: false, vertical: true)
            if decision.type == .approval && !decision.canApproveOnWatch {
                Text(t(decision.blocksWatchApproval
                       ? "高危操作不支持手表批准，请去 iPhone 处理。"
                       : "此请求无法在手表完整显示，请去 iPhone 处理。"))
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if let openOption = visibleOptions.first(where: { $0.style == .openOnPhone }) {
                    Button {
                        model.perform(.openOnPhone, expectedRunId: runId, expectedDecisionId: decision.id)
                    } label: {
                        Text(openOption.title).font(.caption.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canControl)
                }
            } else {
                ForEach(visibleOptions) { option in
                    Button {
                        switch option.style {
                        case .approve:
                            guard decision.canApproveOnWatch else { return }
                            model.perform(.approve, optionId: option.id, expectedRunId: runId, expectedDecisionId: decision.id)
                        case .deny:
                            model.perform(decision.type == .approval ? .deny : .choose, optionId: option.id, expectedRunId: runId, expectedDecisionId: decision.id)
                        case .choice:
                            model.perform(.choose, optionId: option.id, expectedRunId: runId, expectedDecisionId: decision.id)
                        case .openOnPhone:
                            model.perform(.openOnPhone, expectedRunId: runId, expectedDecisionId: decision.id)
                        case .dictate: break
                        }
                    } label: {
                        Text(option.title).font(.caption.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                    }
                    .handGestureShortcut(
                        .primaryAction,
                        isEnabled: model.path.last == .task(runId)
                            && !decision.blocksWatchApproval
                            && doubleTapOptionId != nil
                            && option.id == doubleTapOptionId
                    )
                    .disabled(!model.canControl)
                }
            }
            if decision.allowsVoice {
                TextField(t("输入或听写回答"), text: $model.draftAnswer, axis: .vertical)
                    .lineLimit(2...6)
                if !model.draftAnswer.isEmpty {
                    Text(model.draftAnswer).font(.body).fixedSize(horizontal: false, vertical: true)
                }
                actionButton(t("提交回答")) { model.submitAnswer(runId: runId, decisionId: decision.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canControl || model.draftAnswer.count > 2_000 || model.draftAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.privacySensitive()
    }

    @ViewBuilder private var recent: some View {
        if !model.activities.isEmpty {
            sectionTitle("最近发生")
            ForEach(model.activities) { entry in
                Button { model.openActivity(entry) } label: {
                    card {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Label(activityStatusLabel(for: entry), systemImage: entry.statusSymbol)
                                .font(.caption2).foregroundStyle(.orange)
                            Spacer(minLength: 0)
                            if !store.hasViewed(entry) {
                                Circle().fill(model.accentPalette.accent.color).frame(width: 5, height: 5)
                                    .accessibilityLabel(t("未读"))
                            }
                        }
                        Text(entry.title).font(.caption.weight(.semibold)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if store.settings.showContentPreview, !entry.summary.isEmpty {
                            Text(entry.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(entry.updatedAt, style: .relative).font(.caption2).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain).privacySensitive()
                .accessibilityIdentifier("watch.activity.\(entry.id)")
            }
        }

        if let recent = model.library?.recent, !recent.isEmpty {
            sectionTitle("最近对话")
            ForEach(recent) { entry in
                Button { model.path.append(.conversation(entry.id)) } label: {
                    card {
                        Text(entry.title).font(.caption.weight(.semibold)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if store.settings.showContentPreview, !entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(entry.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(entry.updatedAt, style: .relative).font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("watch.recent.\(entry.id)")
                .privacySensitive()
            }
        }
        if model.library == nil && model.activities.isEmpty {
            if !model.isRefreshing {
                Text(t("请在 iPhone 打开 Amber 完成首次同步。")).font(.caption).foregroundStyle(.secondary)
            }
            actionButton(t("随手记")) { model.compose(mode: .note) }
        } else if model.library?.recent.isEmpty == true && model.activities.isEmpty {
            Label(t("还没有记录"), systemImage: "tray").font(.headline)
            Text(t("问一个问题，或先记下一点想法。")).font(.caption).foregroundStyle(.secondary)
            actionButton(t("问 Amber")) { model.compose(mode: .ask) }
            actionButton(t("随手记")) { model.compose(mode: .note) }
        }
        actionButton(t("刷新")) { model.refresh() }.disabled(model.isBusy)
    }

    @ViewBuilder private func activity(_ entry: WatchRecentActivity) -> some View {
        Label(activityStatusLabel(for: entry), systemImage: entry.statusSymbol)
            .font(.caption.weight(.semibold)).foregroundStyle(.orange)
        Text(entry.title).font(.headline).fixedSize(horizontal: false, vertical: true).privacySensitive()
        updatedAt(entry.updatedAt)
        if !entry.summary.isEmpty {
            sectionTitle("内容节选")
            Text(entry.summary).font(.body).fixedSize(horizontal: false, vertical: true).privacySensitive()
            speakButton(entry.summary)
        }
        if let id = entry.conversationId {
            actionButton(t("继续追问")) { model.compose(mode: .ask, conversationId: id) }
                .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
            actionButton(t("在 iPhone 继续")) { model.openConversation(id) }
                .frame(maxWidth: .infinity).disabled(!model.isPhoneReachable || model.isSending)
            if !model.isPhoneReachable {
                Text(t("连接 iPhone 后可继续操作")).font(.caption2).foregroundStyle(.orange)
            }
        } else if entry.kind == "note" {
            Text(t("可在 iPhone 主界面收件箱或 设置 → Amber 多终端 → Watch 查看。"))
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            Text(t("在 iPhone 查看完整内容")).font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func conversation(id: String) -> some View {
        if !model.isPhoneReachable {
            Text(t("连接 iPhone 后可继续操作")).font(.caption2).foregroundStyle(.orange)
        }
        if let entry = model.library?.recent.first(where: { $0.id == id }) {
            Text(entry.title).font(.headline).privacySensitive()
            updatedAt(entry.updatedAt)
            sectionTitle("内容节选")
            Text(entry.preview.isEmpty ? t("在 iPhone 查看完整内容") : entry.preview)
                .font(.body).privacySensitive()
            actionButton(t("继续追问")) { model.compose(mode: .ask, conversationId: id) }
                .buttonStyle(.borderedProminent)
            actionButton(t("在 iPhone 继续")) { model.openConversation(id) }
                .disabled(!model.isPhoneReachable || model.isSending)
        } else {
            Text(t("这条记录已不在最近列表中")).font(.caption)
            actionButton(t("在 iPhone 继续")) { model.openConversation(id) }.disabled(!model.isPhoneReachable)
        }
    }

    @ViewBuilder private func note(id: String) -> some View {
        if let note = store.note(id: id) {
            Label(t(note.syncedAt == nil ? "已存手表，待同步" : "已存 iPhone"),
                  systemImage: note.syncedAt == nil ? "clock" : "checkmark.icloud")
                .font(.caption.weight(.semibold))
            updatedAt(note.createdAt)
            Text(note.text).font(.body).fixedSize(horizontal: false, vertical: true).privacySensitive()
            if let error = model.noteSyncErrors[id] { Text(error).font(.caption2).foregroundStyle(.orange) }
            if note.syncedAt == nil {
                actionButton(t("重试同步")) { model.retryNote(id: id) }
            }
            Text(t("可在 iPhone 主界面收件箱或 设置 → Amber 多终端 → Watch 查看。"))
                .font(.caption2).foregroundStyle(.secondary)
            let directInstruction = "请整理并处理这条随手记："
            if model.noteQuestion(note, instruction: directInstruction).count <= 2_000 {
                sectionTitle("交给 Amber")
                if let remoteOrigin = model.library?.remoteTargetOrigin {
                    actionButton(t(remoteOrigin == .mac ? "交给 Mac 整理" : "交给云端整理")) {
                        model.composeFromNote(
                            note,
                            instruction: directInstruction,
                            targetOrigin: remoteOrigin,
                            autoSubmit: true
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isSending)
                } else {
                    actionButton(t("交给 Amber 处理")) {
                        model.composeFromNote(
                            note,
                            instruction: directInstruction,
                            autoSubmit: true
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isSending)
                }
            }
            let handOffs = Self.noteInstructions.filter { model.noteQuestion(note, instruction: $0.instruction).count <= 2_000 }
            if !handOffs.isEmpty {
                ForEach(handOffs, id: \.title) { item in
                    actionButton(t(item.title)) { model.composeFromNote(note, instruction: item.instruction) }
                }
            }
        } else { Text(t("找不到这条记事")) }
    }

    private var connectionTitle: String {
        switch model.connectionPresentation {
        case .connecting: return t("正在连接 iPhone")
        case .waitingForPhone: return t("等待 iPhone 响应")
        case .connected: return t("iPhone 已连接")
        case .offline: return t("iPhone 暂不可达")
        }
    }

    @ViewBuilder private var settings: some View {
        card {
            Label(connectionTitle, systemImage: "iphone")
                .font(.caption.weight(.semibold))
            if let library = model.library {
                let target = library.preferredExecutionTarget ?? .local
                HStack(spacing: 4) {
                    Text(library.assistantName).font(.caption).privacySensitive()
                    Text("·").font(.caption2).foregroundStyle(.secondary)
                    Label(target.localizedTitle(languageCode: model.snapshot.languageCode), systemImage: target.symbolName)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                updatedAt(library.updatedAt)
                if let message = library.configurationMessage { Text(t(message)).font(.caption2) }
            } else { Text(t("请在 iPhone 打开 Amber 完成首次同步。")).font(.caption2) }
            actionButton(t("重新同步")) { model.refresh() }.disabled(model.isBusy)
        }
        sectionTitle("输入与提问")
        Toggle(t("听写后直接发送"), isOn: Binding(
            get: { store.settings.directSendAfterDictation },
            set: { value in store.updateSettings { $0.directSendAfterDictation = value } }
        ))
        Text(t("开启后语音听写完成即发送，关闭时先确认草稿。"))
            .font(.caption2).foregroundStyle(.secondary)
        sectionTitle("触感")
        Toggle(t("触感反馈"), isOn: Binding(
            get: { store.settings.hapticsEnabled }, set: { value in store.updateSettings { $0.hapticsEnabled = value } }
        ))
        if store.settings.hapticsEnabled {
            Toggle(t("任务完成"), isOn: Binding(
                get: { store.settings.hapticsOnCompleted }, set: { value in store.updateSettings { $0.hapticsOnCompleted = value } }
            ))
            Toggle(t("需要你回答"), isOn: Binding(
                get: { store.settings.hapticsOnWaiting }, set: { value in store.updateSettings { $0.hapticsOnWaiting = value } }
            ))
            Toggle(t("任务失败"), isOn: Binding(
                get: { store.settings.hapticsOnFailed }, set: { value in store.updateSettings { $0.hapticsOnFailed = value } }
            ))
        }
        sectionTitle("显示")
        Picker(t("首页"), selection: Binding(
            get: { store.settings.asksFirst }, set: { value in store.updateSettings { $0.asksFirst = value } }
        )) {
            Text(t("成果优先")).tag(false)
            Text(t("提问优先")).tag(true)
        }
        .pickerStyle(.navigationLink)
        Toggle(t("跟随 iPhone 配色"), isOn: Binding(
            get: { store.settings.followsPhoneAccent }, set: { model.setFollowsPhoneAccent($0) }
        ))
        Toggle(t("内容预览"), isOn: Binding(
            get: { store.settings.showContentPreview }, set: { value in store.updateSettings { $0.showContentPreview = value } }
        ))
        Text(t("开启后，最近列表和低亮度界面可显示内容。表盘和通知始终使用简短状态。"))
            .font(.caption2).foregroundStyle(.secondary)
        sectionTitle("任务通知")
        Text(t("在 iPhone 的 Amber 设置中开启任务通知，并在 Watch App 中允许通知镜像。"))
            .font(.caption2).foregroundStyle(.secondary)
        actionButton(t("清除缓存"), role: .destructive) { confirmsClear = true }
        Text("Amber \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")")
            .font(.caption2).foregroundStyle(.secondary)
    }

    private func actionButton(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    /// Read-aloud stops when its page is popped (see the task/activity routes),
    /// not when a lowered wrist swaps the content for the privacy placeholder.
    private func speakButton(_ text: String) -> some View {
        let speaking = speech.speakingText == text
        return Button { speech.toggle(text) } label: {
            Label(t(speaking ? "停止朗读" : "朗读"), systemImage: speaking ? "stop.fill" : "speaker.wave.2.fill")
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    private func navigationButton(_ title: String, symbol: String, route: WatchRoute) -> some View {
        Button { model.path.append(route) } label: {
            Label(title, systemImage: symbol).font(.caption.weight(.medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }
    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
    private func sectionTitle(_ text: String) -> some View {
        Text(t(text)).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
    }
    private func updatedAt(_ date: Date) -> some View {
        Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
    }
    private func composerTitle(_ key: String) -> String {
        if let draft = store.draft(forKey: key), draft.replyTargetName != nil {
            return t("回复")
        }
        return t(store.draft(forKey: key)?.composerMode == .note ? "随手记" : "问 Amber")
    }

    @ViewBuilder private var agentOverviewHeader: some View {
        let waiting = model.waitingAgentsCount
        let working = model.workingAgentsCount
        if waiting > 0 || working > 0 {
            HStack(spacing: 5) {
                Circle()
                    .fill(waiting > 0 ? model.accentPalette.cardAccent.color : model.accentPalette.accent.color)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(agentOverviewSummaryText(waiting: waiting, working: working))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(waiting > 0 ? model.accentPalette.cardAccent.color : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        } else {
            sectionTitle("智能体")
                .padding(.horizontal, 4)
        }
    }

    private func agentOverviewSummaryText(waiting: Int, working: Int) -> String {
        var parts: [String] = []
        if waiting > 0 {
            parts.append("\(waiting) \(t("等你处理"))")
        }
        if working > 0 {
            parts.append("\(working) \(t("工作中"))")
        }
        return parts.joined(separator: " · ")
    }

    private func agentRow(_ agent: WatchAgentSummary) -> some View {
        let highlighted = agent.status == .waiting || agent.status == .working
        let statusColor = agentStatusColor(agent.status)
        let statusText = "\(agent.status.localizedTitle(languageCode: model.snapshot.languageCode)) · \(shortTime(agent.updatedAt))"
        return Button { model.path.append(.agent(agent.id)) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if agent.origin != .local {
                        Image(systemName: agent.origin.symbolName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(highlighted ? model.accentPalette.cardAccent.color : .secondary)
                            .accessibilityHidden(true)
                    } else {
                        Circle()
                            .fill(highlighted ? model.accentPalette.accent.color : Color.white.opacity(0.35))
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                    }
                    Text(agent.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 4) {
                    Image(systemName: agent.status.symbolName)
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(statusText)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(statusColor)
                if !agent.excerpt.isEmpty {
                    Text(agent.excerpt)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                if highlighted {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(LinearGradient(
                            colors: model.accentPalette.cardGradient.map(\.color),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                } else {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.white.opacity(0.07))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        highlighted
                            ? model.accentPalette.cardAccent.color.opacity(0.55)
                            : Color.white.opacity(0.09),
                        lineWidth: 0.7
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .multilineTextAlignment(.leading)
        .accessibilityIdentifier("watch.agent.\(agent.id)")
    }

    @ViewBuilder private func agentDetailScreen(id: String) -> some View {
        if let agent = model.agent(id: id) {
            let showBottomPhoneHandoff = agent.needsPhoneHandoff
            let showBottomReply = agent.supportsReply
                && !showBottomPhoneHandoff
                && agent.decision?.type != .approval
            let hasPinnedBottom = showBottomReply || showBottomPhoneHandoff
            VStack(spacing: 4) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if isLuminanceReduced && !store.settings.showContentPreview {
                            Label(
                                agent.status.localizedTitle(languageCode: model.snapshot.languageCode),
                                systemImage: agent.status.symbolName
                            ).font(.headline)
                            Label(t("抬腕查看内容"), systemImage: "lock.fill").font(.caption)
                        } else {
                            if model.isRefreshing { ProgressView(t("正在同步")) }
                            agentDetailContent(agent)
                            if let message = model.statusMessage {
                                Text(message).font(.caption2).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("watch.status")
                            }
                            if let error = store.storageError {
                                Label(t(error), systemImage: "exclamationmark.triangle")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                    .padding(.horizontal, 6)
                    .padding(.bottom, hasPinnedBottom ? 6 : 16)
                }
                .contentMargins(.top, 0, for: .scrollContent)
                .clipped()
                if showBottomPhoneHandoff {
                    Button { model.openAgentOnPhone(agent) } label: {
                        Text(t("去 iPhone 处理"))
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .foregroundStyle(model.accentPalette.onAccent.color)
                            .background(model.accentPalette.accent.color, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.isPhoneReachable || model.isSending)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("watch.agent.open-phone-only")
                } else if showBottomReply {
                    Button { model.replyToAgent(agent) } label: {
                        Label(t("回复"), systemImage: "mic.fill")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .foregroundStyle(model.accentPalette.onAccent.color)
                            .background(model.accentPalette.accent.color, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .handGestureShortcut(
                        .primaryAction,
                        isEnabled: model.path.last == .agent(id)
                            && agent.decision?.doubleTapPrimaryOptionId == nil
                    )
                    .padding(.horizontal, 9)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("watch.agent.reply")
                }
            }
            .padding(.top, 36)
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            .navigationTitle("")
        } else {
            page {
                Text(t("这个智能体已不在当前列表中")).font(.headline)
                Text(t("请返回首页刷新，或在 iPhone 中查看。")).font(.caption).foregroundStyle(.secondary)
                actionButton(t("刷新")) { model.refresh() }.disabled(model.isBusy)
            }
            .navigationTitle(t("智能体"))
        }
    }

    @ViewBuilder private func agentDetailContent(_ agent: WatchAgentSummary) -> some View {
        let statusColor = agentStatusColor(agent.status)
        let statusText = "\(agent.status.localizedTitle(languageCode: model.snapshot.languageCode)) · \(shortTime(agent.updatedAt))"
        let badgeBreathes = agent.status == .working && !reduceMotion && !isLuminanceReduced

        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .fill(LinearGradient(
                        colors: model.accentPalette.cardGradient.map(\.color),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .overlay {
                        Circle()
                            .strokeBorder(model.accentPalette.cardAccent.color.opacity(0.6), lineWidth: 0.9)
                    }
                if agent.origin == .local {
                    ZStack {
                        Capsule().frame(width: 4, height: 10).rotationEffect(.degrees(35)).offset(x: -2, y: -0.8)
                        Circle().frame(width: 6, height: 6).offset(x: 3, y: 2)
                    }
                    .foregroundStyle(model.accentPalette.accent.color)
                } else {
                    Image(systemName: agent.origin.symbolName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.accentPalette.cardAccent.color)
                }
            }
            .frame(width: 28, height: 28)
            .phaseAnimator(badgeBreathes ? [1, 0.45] : [1]) { badge, opacity in
                badge.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 1.2) }
            .accessibilityHidden(true)

            Text(agent.name)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive()

            HStack(spacing: 4) {
                Image(systemName: agent.status.symbolName)
                    .font(.system(size: 9.5, weight: .semibold))
                    .accessibilityHidden(true)
                Text(statusText)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(statusColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color.white.opacity(0.08), in: Capsule())
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 1)

        if agent.needsPhoneHandoff {
            card {
                Label(t("需要在 iPhone 处理"), systemImage: "iphone")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(agent.excerpt.isEmpty ? t("此请求无法在手表完整显示，请去 iPhone 处理。") : agent.excerpt)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let decision = agent.decision {
            agentDecisionSection(agent, decision: decision)
        } else {
            if !agent.excerpt.isEmpty {
                card {
                    Text(agent.excerpt)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .privacySensitive()
                speakButton(agent.excerpt)
            }
            if model.isPhoneReachable {
                actionButton(t("在 iPhone 查看")) { model.openAgentOnPhone(agent) }
                    .disabled(model.isSending)
            }
        }
        if model.isSending { ProgressView(t("正在发送")) }
        if !model.isPhoneReachable {
            Text(t("连接 iPhone 后可继续操作")).font(.caption2).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func agentDecisionSection(_ agent: WatchAgentSummary, decision: WatchDecision) -> some View {
        let visibleOptions = decision.visibleOptionsForWatch
        let doubleTapOptionId = decision.doubleTapPrimaryOptionId
        card {
            if !decision.title.isEmpty {
                Text(decision.title)
                    .font(.caption.weight(.semibold))
            }
            if decision.type == .approval {
                HStack(spacing: 6) {
                    Label(
                        t(decision.riskLevel == .low ? "低风险" : decision.riskLevel == .medium ? "中等风险" : "高风险"),
                        systemImage: "shield.lefthalf.filled"
                    )
                    .font(.caption2)
                    .foregroundStyle(decision.blocksWatchApproval ? .orange : .secondary)
                    if agent.origin != .local {
                        Label(
                            agent.origin.localizedTitle(languageCode: model.snapshot.languageCode),
                            systemImage: agent.origin.symbolName
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            Text(decision.body)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .privacySensitive()

        if decision.type == .approval {
            if decision.canApproveOnWatch {
                if let approve = visibleOptions.first(where: { $0.style == .approve }) {
                    Button {
                        model.performForAgent(agent, action: .approve, optionId: approve.id)
                    } label: {
                        Text(approve.title).font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .handGestureShortcut(
                        .primaryAction,
                        isEnabled: model.path.last == .agent(agent.id)
                            && doubleTapOptionId != nil
                            && approve.id == doubleTapOptionId
                    )
                    .disabled(!model.canControl)
                    .accessibilityIdentifier("watch.agent.approve")
                }
                if let deny = visibleOptions.first(where: { $0.style == .deny }) {
                    Button(role: .destructive) {
                        model.performForAgent(agent, action: .deny, optionId: deny.id)
                    } label: {
                        Text(deny.title).font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!model.canControl)
                }
                actionButton(t("在 iPhone 查看")) { model.openAgentOnPhone(agent) }
                    .disabled(!model.isPhoneReachable || model.isSending)
            } else {
                actionButton(t("去 iPhone 处理")) { model.openAgentOnPhone(agent) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isPhoneReachable || model.isSending)
            }
        } else {
            speakButton(decision.body)
            ForEach(visibleOptions.filter { $0.style == .choice || $0.style == .deny }) { option in
                Button {
                    model.performForAgent(agent, action: .choose, optionId: option.id)
                } label: {
                    Text(option.title).font(.caption.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                .handGestureShortcut(
                    .primaryAction,
                    isEnabled: model.path.last == .agent(agent.id)
                        && doubleTapOptionId != nil
                        && option.id == doubleTapOptionId
                )
                .disabled(!model.canControl)
            }
            if visibleOptions.contains(where: { $0.style == .openOnPhone }) {
                actionButton(t("在 iPhone 查看")) { model.openAgentOnPhone(agent) }
                    .disabled(!model.isPhoneReachable || model.isSending)
            }
        }
    }

    private func agentStatusColor(_ status: WatchAgentStatus) -> Color {
        switch status {
        case .waiting: model.accentPalette.cardAccent.color
        case .working: model.accentPalette.accent.color
        case .failed: .orange
        case .idle: .secondary
        }
    }

    private func shortTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
    private var phaseTitle: String {
        switch model.snapshot.phase {
        case "running": "进行中"
        case "waitingForUser": "等待你"
        case "reconnecting": "重连中"
        case "completed": "已完成"
        case "failed": "需要处理"
        case "cancelled": "已取消"
        case "stale": "状态过期"
        default: "待命"
        }
    }
    private var phaseSymbol: String {
        switch model.snapshot.phase {
        case "running": "waveform"
        case "waitingForUser": "hand.raised.fill"
        case "reconnecting": "arrow.triangle.2.circlepath"
        case "completed": "checkmark.circle.fill"
        case "failed": "exclamationmark.triangle.fill"
        case "cancelled": "stop.circle"
        case "stale": "clock.badge.exclamationmark"
        default: "sparkles"
        }
    }
    private static let noteInstructions: [(title: String, instruction: String)] = [
        ("整理成要点", "请把这条记事整理成要点："),
        ("提取待办", "请从这条记事中提取待办事项："),
        ("扩写成段落", "请把这条记事扩写成完整的一段话：")
    ]
    private var logoBreathes: Bool {
        ["running", "reconnecting"].contains(model.snapshot.phase) && !reduceMotion && !isLuminanceReduced
    }
    private var currentTaskCardStatus: String {
        let base = t(phaseTitle)
        let origin = model.snapshot.effectiveOrigin
        guard origin != .local || model.snapshot.origin != nil else { return base }
        return "\(base) · \(origin.localizedTitle(languageCode: model.snapshot.languageCode))"
    }

    private func activityStatusLabel(for entry: WatchRecentActivity) -> String {
        let base = t(entry.statusKey)
        guard entry.kind != "note", let origin = entry.origin else { return base }
        return "\(base) · \(origin.localizedTitle(languageCode: model.snapshot.languageCode))"
    }

    private var compactConnectionTag: String {
        if !model.isPhoneReachable {
            return t("离线")
        }
        if let target = model.library?.preferredExecutionTarget, target != .local {
            return target.localizedTitle(languageCode: model.snapshot.languageCode)
        }
        return t("已连接")
    }

    private func t(_ key: String) -> String { model.localized(key) }
}

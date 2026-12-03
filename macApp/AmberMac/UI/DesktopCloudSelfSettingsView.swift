import AppKit
import SwiftUI

/// 设置 › 云端：pair this Mac to a cloud amberd, review its model/search configuration,
/// and import selected local provider/search keys over the paired, pinned channel.
struct DesktopCloudSelfSettingsView: View {
    @Bindable var store: DesktopCloudSelfStore
    var embeddedInAdvanced: Bool = false
    @State private var confirmsUnpair = false
    @State private var importPresented = false
    @State private var configEditorPresented = false
    @State private var pairingSheetPresented = false
    @State private var showTechnical = false
    @State private var showAddRuleForm = false
    @State private var showHistoryRules = false
    @State private var newRuleTitle = ""
    @State private var newRuleInstruction = ""
    @State private var rulePendingRevoke: DesktopProceduralRule?
    @State private var copiedFieldID: String?
    @State private var customHeartbeatMinutesText = ""
    @State private var screenPeekPresented = false

    var body: some View {
        Group {
            if embeddedInAdvanced {
                advancedInnerContent
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("让云端 Amber 使用你选择的模型与搜索配置。Key 只在这台 Mac 的钥匙串读取，经已配对的加密连接上传，不经聊天、不落明文盘。")
                            .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary).fixedSize(horizontal: false, vertical: true)
                        connectionCard
                        if let notice = store.notice {
                            Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle" : "info.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(notice.isError ? DesktopTheme.danger : DesktopTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if store.connection != nil {
                            advancedInnerContent
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear { store.startPolling() }
        .onDisappear { store.stopPolling() }
        .onChange(of: store.issuedPairingTicket != nil) { _, hasTicket in
            if hasTicket { pairingSheetPresented = true }
        }
        .onChange(of: store.connection == nil) { _, unpaired in
            if unpaired {
                pairingSheetPresented = false
                rulePendingRevoke = nil
            }
        }
        .sheet(isPresented: $importPresented) {
            DesktopCloudImportSheet(store: store)
        }
        .sheet(isPresented: $configEditorPresented) {
            DesktopCloudConfigSheet(store: store)
        }
        .sheet(isPresented: $pairingSheetPresented, onDismiss: {
            store.clearIssuedPairing()
        }) {
            DesktopCloudSingleScanPairingSheet(store: store)
        }
        .sheet(isPresented: $screenPeekPresented) {
            DesktopRemoteScreenPeekSheet(store: store)
        }
        .confirmationDialog("取消与云端的配对？", isPresented: $confirmsUnpair, titleVisibility: .visible) {
            Button("取消配对", role: .destructive) { Task { await store.unpair() } }
            Button("保留", role: .cancel) {}
        } message: { Text("本机保存的配对凭据会移除；云端设备列表里的此设备同时吊销。本机 Mac Gateway 与已配对手机不受影响。") }
        .confirmationDialog(
            "移除这条习惯？",
            isPresented: Binding(
                get: { rulePendingRevoke != nil },
                set: { if !$0 { rulePendingRevoke = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移除", role: .destructive) {
                if let rule = rulePendingRevoke {
                    rulePendingRevoke = nil
                    Task { await store.revokeRule(id: rule.id) }
                }
            }
            Button("取消", role: .cancel) { rulePendingRevoke = nil }
        } message: {
            if let rule = rulePendingRevoke {
                Text("「\(rule.title)」移除后将立即失效且不可恢复；如需再次启用，需要重新添加并确认。")
            }
        }
    }

    private var advancedInnerContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            remoteConfigCard
            unifiedSyncCard
            heartbeatCard
            importCard
            proceduralRulesCard
            DisclosureGroup("连接详情", isExpanded: $showTechnical) {
                technicalCard
                    .padding(.top, 8)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DesktopTheme.inkSecondary)
        }
    }

    // MARK: heartbeat & mail watch

    private static let heartbeatPresetIntervals: [(label: String, minutes: Int)] = [
        ("关闭", 0),
        ("15 分钟", 15),
        ("30 分钟（推荐）", 30),
        ("60 分钟", 60),
        ("120 分钟", 120),
        ("240 分钟", 240),
    ]

    private var heartbeatCard: some View {
        let restraint = store.proactiveSummary?.restraint
        let interval = restraint?.heartbeatIntervalMinutes ?? 0
        return card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("后台定时检查")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Text(interval == 0 ? "已关闭" : "每 \(interval) 分钟")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(interval > 0 ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                }
                Text("在非静默时段按设定间隔自动检查未完事项与已授权邮件跟进。")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    ForEach(Self.heartbeatPresetIntervals, id: \.minutes) { preset in
                        Button(preset.label) {
                            Task { await store.updateHeartbeat(intervalMinutes: preset.minutes) }
                        }
                        .buttonStyle(.bordered)
                        .tint(interval == preset.minutes ? DesktopTheme.accent : nil)
                        .controlSize(.small)
                        .disabled(store.isUpdatingHeartbeat)
                    }
                }

                HStack(spacing: 8) {
                    TextField("自定义间隔（15–1440 分钟）", text: $customHeartbeatMinutesText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(maxWidth: 200)
                    Button("应用自定义") {
                        let trimmed = customHeartbeatMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let mins = Int(trimmed), (15...1440).contains(mins) {
                            Task {
                                await store.updateHeartbeat(intervalMinutes: mins)
                                customHeartbeatMinutesText = ""
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(store.isUpdatingHeartbeat || {
                        let trimmed = customHeartbeatMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let mins = Int(trimmed) else { return true }
                        return !(15...1440).contains(mins)
                    }())
                }

                if let r = restraint {
                    HStack(spacing: 12) {
                        Text("今日检查 \(r.heartbeatDigsToday)/\(r.heartbeatMaxDigsPerDay)")
                        Text("·")
                        Text("Token \(r.heartbeatTokensUsedToday)/\(r.heartbeatMaxTokensPerDay)")
                        Text("·")
                        Text("补充 \(r.heartbeatDeliveriesToday)/\(min(r.heartbeatMaxDeliveriesPerDay, r.dailyMaxPushes))")
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkSecondary)

                    DisclosureGroup("每日心跳预算") {
                        VStack(spacing: 6) {
                            DesktopHeartbeatBudgetRow(title: "检查次数", value: r.heartbeatMaxDigsPerDay, range: 0...48) { amount in
                                Task { await store.updateHeartbeat(maxDigsPerDay: amount) }
                            }
                            DesktopHeartbeatBudgetRow(title: "模型 Token", value: r.heartbeatMaxTokensPerDay, range: 0...500_000) { amount in
                                Task { await store.updateHeartbeat(maxTokensPerDay: amount) }
                            }
                            DesktopHeartbeatBudgetRow(title: "补充条数", value: r.heartbeatMaxDeliveriesPerDay, range: 0...5) { amount in
                                Task { await store.updateHeartbeat(maxDeliveriesPerDay: amount) }
                            }
                        }
                        .padding(.top, 4)
                        .disabled(store.isUpdatingHeartbeat)
                    }

                    if let lastCheck = r.heartbeatLastCheckAtMs {
                        let formatted = Date(timeIntervalSince1970: Double(lastCheck) / 1_000.0)
                            .formatted(date: .abbreviated, time: .shortened)
                        Text("最近一次云端心跳检查：\(formatted)")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }

                    Divider()
                    Toggle("自动气泡表情（Agent 克制档，最近 5 条主人消息最多 1 次）", isOn: Binding(
                        get: { r.autoReactionsEnabled },
                        set: { enabled in Task { await store.updateAutoReactionsEnabled(enabled) } }
                    ))
                    .font(.system(size: 12))
                    .disabled(store.isUpdatingHeartbeat)
                    .accessibilityIdentifier("cloud-auto-reactions-toggle")
                }

                if let watches = store.proactiveSummary?.mailWatches, !watches.isEmpty {
                    Divider()
                    Text("已授权邮件跟进（\(watches.count)）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.ink)
                    ForEach(watches) { watch in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(watch.filterSummary.isEmpty ? watch.accountBinding : watch.filterSummary)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(DesktopTheme.ink)
                                    .lineLimit(1)
                                Spacer()
                                Text(mailWatchStatusLabel(watch.lastCheckStatus))
                                    .font(.system(size: 11))
                                    .foregroundStyle(watch.gapDetected ? DesktopTheme.danger : DesktopTheme.inkSecondary)
                                if let connection = store.connection {
                                    DesktopCloudRevokeMailWatchButton(store: store, watch: watch, connection: connection)
                                }
                            }
                            if let fullMs = watch.lastFullCheckAtMs {
                                let t = Date(timeIntervalSince1970: Double(fullMs) / 1_000.0)
                                    .formatted(date: .abbreviated, time: .shortened)
                                Text("最近完整检查：\(t)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                            if watch.gapDetected {
                                Text("这段时间未完整检查（游标重建曾超出覆盖窗口）")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(DesktopTheme.danger)
                            }
                        }
                    }
                }

                if let err = store.heartbeatError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.danger)
                }
            }
        }
    }

    private func mailWatchStatusLabel(_ raw: String) -> String {
        switch raw {
        case "baseline_pending": "等待本机建立起始检查点"
        case "waiting_device_offline": "等待 Mac 上线"
        case "consent_disabled": "本机未开启 mailWatch"
        case "mail_destination_unconfirmed": "请在 Mac 确认新的主模型接收地址"
        case "history_gap": "存在未覆盖缺口"
        case "paginating": "分页续读中"
        case "matched_delivered": "已命中交付"
        case "armed", "ok": "正常观察中"
        default: raw
        }
    }

    // MARK: device connectors (P3 L1)

    private var deviceConnectorsCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("本机能力授权")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Text(deviceLoopStatusLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(store.deviceToolLoop?.state == .live ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                }
                Text("仅开放只读能力，所有开关默认关闭；关闭后本机直接返回拒绝。私人邮件摘录仅限你授权的原生私聊与当前主模型。")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Gmail 只读检索与摘录（gws 固定白名单）", isOn: Binding(
                    get: { store.deviceToolConsent.mailRead },
                    set: { store.deviceToolConsent.mailRead = $0 }
                ))
                .font(.system(size: 12))
                if store.deviceToolConsent.mailRead {
                    if let destination = store.remoteConfig?.mailModelDestination {
                        Text("摘录经当前配对云端发送给主模型 \(store.remoteConfig?.model.modelId ?? "") · \(destination)")
                            .font(.caption).textSelection(.enabled)
                        if store.deviceToolConsent.state.mailModelDestination != destination {
                            Button("同意向此模型发送邮件摘录") {
                                store.deviceToolConsent.confirmMailDestination(destination)
                            }
                        }
                    } else {
                        Text("请先配置云端主模型。确认接收地址后可使用 Gmail。").font(.caption)
                    }
                    Button("刷新主模型接收地址") { Task { await store.refreshRemoteConfig() } }
                    HStack(spacing: 8) {
                        TextField("绑定 Gmail 邮箱（如 me@gmail.com）", text: Binding(
                            get: { store.deviceToolConsent.gmailAccountBinding },
                            set: { store.deviceToolConsent.gmailAccountBinding = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        TextField("gws 绝对路径", text: Binding(
                            get: { store.deviceToolConsent.gwsExecutablePath },
                            set: { store.deviceToolConsent.gwsExecutablePath = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    }
                    if let paused = store.deviceToolConsent.state.mailPausedReason {
                        Text("Gmail 来源已暂停（\(paused)），请检查授权或重新开启开关。")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.danger)
                    }
                    Toggle("Gmail 后台增量跟进（独立 mailWatch 授权）", isOn: Binding(
                        get: { store.deviceToolConsent.mailWatch },
                        set: { store.deviceToolConsent.mailWatch = $0 }
                    ))
                    .font(.system(size: 12))
                    if let fullCheck = store.deviceToolConsent.state.lastFullMailWatchCheckAtMs {
                        let formatted = Date(timeIntervalSince1970: Double(fullCheck) / 1_000.0)
                            .formatted(date: .abbreviated, time: .shortened)
                        Text("本机邮件跟进最近完整检查：\(formatted)")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    if let gap = store.deviceToolConsent.state.mailWatchGapNotice {
                        Text(gap)
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.danger)
                    }
                }
                Toggle("Apple 日历只读", isOn: Binding(
                    get: { store.deviceToolConsent.calendar },
                    set: { setCalendarConsent(.calendar, enabled: $0) }
                ))
                .font(.system(size: 12))
                Toggle("Apple 提醒事项只读", isOn: Binding(
                    get: { store.deviceToolConsent.reminders },
                    set: { setCalendarConsent(.reminders, enabled: $0) }
                ))
                .font(.system(size: 12))
                Toggle("本机历史会话只读搜索", isOn: Binding(
                    get: { store.deviceToolConsent.history },
                    set: { store.deviceToolConsent.history = $0 }
                ))
                .font(.system(size: 12))
                Toggle("本机非敏感记忆只读搜索", isOn: Binding(
                    get: { store.deviceToolConsent.memory },
                    set: { store.deviceToolConsent.memory = $0 }
                ))
                .font(.system(size: 12))
                Toggle("本机状态查询（电量与在线态）", isOn: Binding(
                    get: { store.deviceToolConsent.deviceStatus },
                    set: { store.deviceToolConsent.deviceStatus = $0 }
                ))
                .font(.system(size: 12))
                Toggle("本机剪贴板读取与写入", isOn: Binding(
                    get: { store.deviceToolConsent.clipboard },
                    set: { store.deviceToolConsent.clipboard = $0 }
                ))
                .font(.system(size: 12))

                Divider()
                HStack {
                    Toggle("长期记忆云同步（默认开启，可对单条标为仅本机）", isOn: Binding(
                        get: { store.isMemorySyncEnabled },
                        set: { store.setMemorySyncEnabled($0) }
                    ))
                    .font(.system(size: 12))
                    Spacer()
                    Button(store.isMemorySyncing ? "同步中…" : "立即同步") {
                        Task { await store.syncMemoryNow() }
                    }
                    .controlSize(.small)
                    .disabled(store.isMemorySyncing || !store.isMemorySyncEnabled)
                }
                if let memErr = store.lastMemorySyncError {
                    Text("记忆同步异常：\(memErr)")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.danger)
                }

                if let lastSuccess = store.deviceToolConsent.latestSuccessAtMs() {
                    let formatted = Date(timeIntervalSince1970: Double(lastSuccess) / 1_000.0)
                        .formatted(date: .abbreviated, time: .shortened)
                    Text("最近成功读取：\(formatted)")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                if let failure = store.deviceToolConsent.latestFailureCategory() {
                    Text("最近失败类别：\(failure)")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.danger)
                }
            }
        }
    }

    private var crossDeviceApprovalsCard: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("跨端待你确认（\(store.pendingCrossDeviceApprovals.count)）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Button("刷新") {
                        Task { await store.refreshPendingCrossDeviceApprovals() }
                    }
                    .controlSize(.small)
                }
                DesktopCrossDeviceApprovalsBanner(store: store)
            }
        }
    }

    private var unifiedSyncCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("跨端数据与活跃状态")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                        Text(store.lastUnifiedSyncSummary ?? "待办、记忆、规则与人设与云端保持四端同步")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    Spacer()
                    Button(store.isSyncingUnifiedData ? "同步中…" : "立即同步") {
                        Task { await store.syncAllCrossDeviceData() }
                    }
                    .controlSize(.small)
                    .disabled(store.isSyncingUnifiedData)
                }
                Divider()
                Toggle(isOn: Binding(
                    get: { store.shareLiveDevicePresenceEnabled },
                    set: { store.setShareLiveDevicePresence($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同步这台 Mac 的在线与活跃状态")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                        Text("仅上报前后台状态、电源与网络类型，让云端智能推给正在使用的设备，不含隐私原文")
                            .font(.system(size: 11))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
    }

    private var amberDropCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("跨端接力")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Button("看 Android 虚拟屏") {
                        screenPeekPresented = true
                    }
                    .controlSize(.small)
                    Button("接力当前对话") {
                        Task {
                            if let draft = store.activeConversationHandoffProvider?() {
                                _ = await store.createConversationHandoff(draft)
                            } else {
                                store.notice = .init(text: "当前对话暂无可接力内容", isError: true)
                            }
                        }
                    }
                    .controlSize(.small)
                    Button(store.isRefreshingRelay ? "刷新中…" : "刷新收件箱") {
                        Task { await store.refreshRelayInbox(targetSelf: true) }
                    }
                    .controlSize(.small)
                    .disabled(store.isRefreshingRelay)
                    Button("发送剪贴板") {
                        Task { await store.sendClipboardToRelay() }
                    }
                    .controlSize(.small)
                }
                Text("把剪贴板、图片或小文件短时发到其他已配对设备，15 分钟后自动清理。")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let err = store.relayError {
                    Text("接力刷新失败：\(err)")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.danger)
                }
                if store.relayInboxItems.isEmpty {
                    Text("收件箱暂无待接收内容。")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                } else {
                    ForEach(Array(store.relayInboxItems.prefix(5)), id: \.id) { item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.kind == "clipboard" ? "剪贴板" : item.filename ?? item.textPreview ?? item.kind)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(DesktopTheme.ink)
                                    .lineLimit(1)
                                Text("来自 \(item.sourceDeviceName) · \(item.byteSize) 字节")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                            Spacer()
                            Button("接收") {
                                Task { await store.receiveRelayItemToClipboard(id: item.id) }
                            }
                            .controlSize(.small)
                            Button("删除") {
                                Task { await store.deleteRelayItem(id: item.id) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .task {
            await store.refreshRelayInbox(targetSelf: true)
        }
    }

    private func setCalendarConsent(_ kind: DesktopCalendarKind, enabled: Bool) {
        let key: ReferenceWritableKeyPath<DesktopDeviceToolConsentStore, Bool> = kind == .calendar ? \.calendar : \.reminders
        guard enabled, let executor = store.deviceToolLoop?.executor else {
            store.deviceToolConsent[keyPath: key] = false
            return
        }
        Task { @MainActor in
            do {
                try await executor.requestCalendarAccess(kind)
                store.deviceToolConsent[keyPath: key] = true
            } catch {
                store.notice = .init(text: error.localizedDescription, isError: true)
            }
        }
    }

    private var deviceLoopStatusLabel: String {
        switch store.deviceToolLoop?.state {
        case .live: "长轮询在线 (live)"
        case .connecting: "连接中…"
        case .offline: "离线 (offline)"
        case .revoked: "已吊销"
        case .stopped, .none: "未启动"
        }
    }

    // MARK: connection

    private var connectionCard: some View {
        card {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("云端连接").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink)
                    HStack(spacing: 6) {
                        connectionStatusIndicator
                        Text(connectionStatusText)
                            .font(.system(size: 12))
                            .foregroundStyle(connectionStatusColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if store.connection != nil {
                    Button { Task { await store.refresh() } } label: {
                        Group {
                            if store.isRefreshing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold))
                            }
                        }
                        .frame(width: 28, height: 28)
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                    .disabled(store.isRefreshing || store.isBusy)
                    .help("刷新云端状态")
                    .accessibilityLabel("刷新云端状态")
                }
            }
            if let connection = store.connection {
                let endpointSummary = DesktopCloudSelfStore.formattedEndpoints(
                    addresses: connection.addrs,
                    port: connection.port
                )
                Divider()
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "cloud").font(.system(size: 15)).foregroundStyle(DesktopTheme.accent)
                        .frame(width: 22).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(connection.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                            .lineLimit(1)
                        Text(endpointSummary)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(endpointSummary)
                    }
                    .frame(minWidth: 0, alignment: .leading)
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        Button {
                            Task {
                                await store.issueSingleScanPairing()
                                if store.issuedPairingTicket != nil {
                                    pairingSheetPresented = true
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if store.isIssuingPairing {
                                    ProgressView().controlSize(.small)
                                }
                                Text(store.isIssuingPairing ? "生成配对码…" : "扫码配对新手机…")
                            }
                        }
                        .disabled(store.isIssuingPairing || store.isBusy)
                        Button("取消配对", role: .destructive) { confirmsUnpair = true }
                            .disabled(store.isBusy)
                    }
                    .fixedSize()
                }
            } else if let pending = store.pendingPairing {
                Divider()
                pendingPairingRows(pending)
            } else {
                Divider()
                HStack(alignment: .center, spacing: 12) {
                    Text("在云端主机运行 amber-cli pair，把输出的 amber:// 配对链接复制到这里。")
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("粘贴配对链接") { store.pasteLinkFromClipboard() }
                        .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private var connectionStatusIndicator: some View {
        if store.connection != nil {
            switch store.isReachable {
            case true:
                Circle().fill(DesktopTheme.success).frame(width: 6, height: 6).accessibilityHidden(true)
            case false:
                Circle().fill(DesktopTheme.danger).frame(width: 6, height: 6).accessibilityHidden(true)
            case nil:
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            }
        }
    }

    private func pendingPairingRows(_ payload: DesktopCloudPairingPayload) -> some View {
        let endpointSummary = DesktopCloudSelfStore.formattedEndpoints(
            addresses: payload.addrs,
            port: payload.port
        )
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.shield").font(.system(size: 15)).foregroundStyle(DesktopTheme.accent)
                    .frame(width: 22).padding(.top, 1).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(payload.name).font(.system(size: 13, weight: .medium)).foregroundStyle(DesktopTheme.ink)
                    Text(endpointSummary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(endpointSummary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("证书指纹").font(.system(size: 11.5, weight: .medium)).foregroundStyle(DesktopTheme.inkSecondary)
                    Spacer()
                    copyIconButton(value: payload.fp, fieldID: "pending-fp", label: "复制证书指纹")
                }
                Text(payload.fp)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DesktopTheme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("请核对与云端终端显示的指纹一致。").font(.system(size: 11)).foregroundStyle(DesktopTheme.inkTertiary)
            }
            .padding(10)
            .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline))
            HStack(spacing: 8) {
                if store.isBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { store.pendingPairing = nil }.disabled(store.isBusy)
                Button("配对") { Task { await store.confirmPairing() } }
                    .buttonStyle(.desktopProminent).disabled(store.isBusy)
            }
        }
    }

    private var connectionStatusText: String {
        if store.connection == nil {
            return store.pendingPairing == nil ? "未配对" : "核对指纹后确认配对"
        }
        switch store.isReachable {
        case nil: return "正在连接…"
        case false: return "无法连接（云端未启动或网络不可达）"
        case true:
            if let sampled = store.status?.serverTime {
                return "在线 · 更新于 " + sampled.formatted(.relative(presentation: .named))
            }
            return "在线"
        }
    }

    private var connectionStatusColor: Color {
        store.isReachable == false ? DesktopTheme.danger : DesktopTheme.inkTertiary
    }

    // MARK: remote config

    private var remoteConfigCard: some View {
        card {
            HStack {
                Text("云端配置").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink)
                Spacer()
                if store.canSyncConfig {
                    Button("手动更新…") { configEditorPresented = true }
                }
            }
            if !store.canSyncConfig {
                Text("云端配置接口由后端契约接入；当前可先核对下方「从本机导入」预览。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let config = store.remoteConfig {
                Divider()
                LabeledContent("模型") {
                    let label = [config.model.provider, config.model.modelId].filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(label.isEmpty ? "未配置" : label).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkSecondary)
                }
                if !config.model.baseURL.isEmpty {
                    LabeledContent("接口地址") {
                        Text(config.model.baseURL).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                LabeledContent("模型 Key") { keyBadge(configured: config.model.keyConfigured) }
                let search = config.search
                LabeledContent("搜索") {
                    Text(search.sources.isEmpty ? "未配置" : search.sources.joined(separator: search.mode == "aggregate" ? " + " : " → "))
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkSecondary)
                }
                if search.sources.contains("exa") || search.exaKeyConfigured {
                    LabeledContent("Exa Key") { keyBadge(configured: search.exaKeyConfigured) }
                }
                if search.sources.contains("brave") || search.braveKeyConfigured {
                    LabeledContent("Brave Key") { keyBadge(configured: search.braveKeyConfigured) }
                }
            } else {
                Text(store.remoteConfigError ?? "读取云端配置中…")
                    .font(.system(size: 12))
                    .foregroundStyle(store.remoteConfigError == nil ? DesktopTheme.inkTertiary : DesktopTheme.danger)
            }
        }
    }

    private func keyBadge(configured: Bool) -> some View {
        Text(configured ? "已配置" : "未配置")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(configured ? DesktopTheme.inkSecondary : DesktopTheme.danger)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().strokeBorder(DesktopTheme.hairline, lineWidth: 1))
    }

    // MARK: import

    private var importCard: some View {
        card {
            Text("从本机导入").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink)
            Text("选择要复用到云端的服务商与搜索 Key；上传前可预览每一项将替换的云端配置，Key 离开钥匙串即封装加密。")
                .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let configured = store.lastConfiguredSecrets, !configured.isEmpty {
                Text("上次导入已配置：" + configured.sorted().map(DesktopCloudSelfStore.secretDisplayName).joined(separator: "、"))
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkSecondary)
            }
            HStack {
                Spacer()
                Button("选择并导入…") { importPresented = true }
                    .buttonStyle(.desktopProminent)
            }
        }
    }

    // MARK: procedural rules (Stage 3-A)

    private var proceduralRulesCard: some View {
        let proposedRules = store.rules.filter { $0.status == .proposed }
        let activeRules = store.rules.filter { $0.status == .active }
        let historyRules = store.rules.filter { $0.status == .archived || $0.status == .revoked }
        let primaryRules = proposedRules + activeRules

        return card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("行为习惯与规则")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                        Text(rulesSummaryText(proposed: proposedRules.count, active: activeRules.count, history: historyRules.count))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    Spacer(minLength: 8)
                    Button(showAddRuleForm ? "收起" : "添加一条习惯") {
                        showAddRuleForm.toggle()
                    }
                    .buttonStyle(.desktopActionPill)
                    .disabled(store.isMutatingRule)
                    Button { Task { await store.refreshRules() } } label: {
                        Group {
                            if store.isRefreshingRules {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold))
                            }
                        }
                        .frame(width: 28, height: 28)
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                    .disabled(store.isRefreshingRules || store.isMutatingRule)
                    .help("刷新行为习惯与规则")
                    .accessibilityLabel("刷新行为习惯与规则")
                }
                Text("你交代给 Amber 的固定做法，确认后会自动遵守；高风险操作仍会先征得你同意。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if showAddRuleForm {
                addRuleForm
            }

            if let redirect = store.ruleSoulRedirectNotice {
                Label(redirect, systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.honeyEdge))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = store.rulesError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if store.rules.isEmpty {
                Text("还没有固定习惯。你在对话中纠正过的做法会先出现在这里，确认后才会长期生效。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if !primaryRules.isEmpty {
                    Divider()
                    ForEach(Array(primaryRules.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 { Divider() }
                        ruleRow(rule)
                    }
                }
                if !historyRules.isEmpty {
                    if primaryRules.isEmpty {
                        Divider()
                        Text("已暂停与已移除（\(historyRules.count)）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                        ForEach(Array(historyRules.enumerated()), id: \.element.id) { index, rule in
                            if index > 0 { Divider() }
                            ruleRow(rule)
                        }
                    } else {
                        Divider()
                        DisclosureGroup("已暂停与已移除（\(historyRules.count)）", isExpanded: $showHistoryRules) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(Array(historyRules.enumerated()), id: \.element.id) { index, rule in
                                    if index > 0 { Divider() }
                                    ruleRow(rule)
                                }
                            }
                            .padding(.top, 8)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    }
                }
            }
        }
    }

    private func rulesSummaryText(proposed: Int, active: Int, history: Int) -> String {
        var parts = ["待确认 \(proposed)", "生效中 \(active)"]
        if history > 0 { parts.append("已停用 \(history)") }
        return parts.joined(separator: " · ")
    }

    private var addRuleForm: some View {
        let trimmedInstruction = newRuleInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("简短名称（可选）", text: $newRuleTitle)
                .textFieldStyle(.desktop)
                .disabled(store.isMutatingRule)
            TextField("固定做法（如：提交代码前先跑定向单测）", text: $newRuleInstruction, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.desktop)
                .disabled(store.isMutatingRule)
            HStack(alignment: .center, spacing: 8) {
                Text("如果是语气或性格偏好，请前往「形象人设」调整。")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if store.isMutatingRule && store.mutatingRuleId == nil {
                    ProgressView().controlSize(.small)
                }
                Button("取消") {
                    newRuleTitle = ""
                    newRuleInstruction = ""
                    showAddRuleForm = false
                }
                .disabled(store.isMutatingRule)
                Button("添加（待确认）") {
                    let title = newRuleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedInstruction.isEmpty else { return }
                    Task {
                        let result = await store.proposeRule(
                            title: title.isEmpty ? nil : title,
                            instruction: trimmedInstruction
                        )
                        if case .proposed = result {
                            newRuleTitle = ""
                            newRuleInstruction = ""
                            showAddRuleForm = false
                        }
                    }
                }
                .buttonStyle(.desktopProminent)
                .disabled(store.isMutatingRule || trimmedInstruction.isEmpty)
            }
        }
        .padding(12)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline))
    }

    private func ruleRow(_ rule: DesktopProceduralRule) -> some View {
        let isHistory = rule.status == .archived || rule.status == .revoked
        let isThisMutating = store.mutatingRuleId == rule.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(rule.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHistory ? DesktopTheme.inkSecondary : DesktopTheme.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    ruleStatusBadge(rule.status)
                        .fixedSize()
                        .layoutPriority(1)
                }
                .frame(minWidth: 0, alignment: .leading)
                Spacer(minLength: 10)
                if rule.status == .proposed || rule.status == .active {
                    HStack(spacing: 8) {
                        if isThisMutating {
                            ProgressView().controlSize(.small)
                        }
                        if rule.status == .proposed {
                            Button("确认生效") { Task { await store.confirmRule(id: rule.id) } }
                                .buttonStyle(.desktopTintedPill)
                                .disabled(store.isMutatingRule)
                            Button("移除", role: .destructive) { rulePendingRevoke = rule }
                                .buttonStyle(RuleDestructivePillButtonStyle())
                                .disabled(store.isMutatingRule)
                        } else if rule.status == .active {
                            Button("暂停") { Task { await store.archiveRule(id: rule.id) } }
                                .buttonStyle(.desktopActionPill)
                                .disabled(store.isMutatingRule)
                            Button("移除", role: .destructive) { rulePendingRevoke = rule }
                                .buttonStyle(RuleDestructivePillButtonStyle())
                                .disabled(store.isMutatingRule)
                        }
                    }
                    .fixedSize()
                    .layoutPriority(2)
                }
            }
            Text(rule.instruction)
                .font(.system(size: 12.5))
                .foregroundStyle(isHistory ? DesktopTheme.inkTertiary : DesktopTheme.inkSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                let scopeLabel = rule.scope == "global" ? "全部对话" : rule.scope
                Text("适用范围：\(scopeLabel)")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(rule.scope)
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Text("已应用 \(rule.hitCount) 次")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    private func ruleStatusBadge(_ status: DesktopProceduralRuleStatus) -> some View {
        let style = Self.badgeStyle(for: status)
        return Text(Self.statusLabel(for: status))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(style.foreground)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(style.background))
            .overlay(Capsule().strokeBorder(style.border, lineWidth: 0.75))
    }

    private static func statusLabel(for status: DesktopProceduralRuleStatus) -> String {
        switch status {
        case .proposed: "待确认"
        case .active: "生效中"
        case .archived: "已暂停"
        case .revoked: "已移除"
        }
    }

    private static func badgeStyle(for status: DesktopProceduralRuleStatus) -> (foreground: Color, background: Color, border: Color) {
        switch status {
        case .proposed:
            return (DesktopTheme.accentInk, DesktopTheme.honeySoft, DesktopTheme.honeyEdge)
        case .active:
            return (DesktopTheme.success, DesktopTheme.success.opacity(0.12), DesktopTheme.success.opacity(0.32))
        case .archived:
            return (DesktopTheme.inkSecondary, DesktopTheme.paperDeep, DesktopTheme.hairlineStrong)
        case .revoked:
            return (DesktopTheme.danger, DesktopTheme.danger.opacity(0.10), DesktopTheme.danger.opacity(0.28))
        }
    }

    private var technicalCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let connection = store.connection {
                let endpointSummary = DesktopCloudSelfStore.formattedEndpoints(
                    addresses: connection.addrs,
                    port: connection.port
                )
                techRow("TLS 代理", endpointSummary, fieldID: "tech-endpoint")
                techRow("云端实例", connection.gatewayId, fieldID: "tech-gateway")
                techRow("设备标识", connection.deviceId, fieldID: "tech-device")
                techRow("证书指纹", connection.fingerprint, fieldID: "tech-fp")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline))
    }

    private func techRow(_ title: String, _ value: String, fieldID: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            copyIconButton(value: value, fieldID: fieldID, label: "复制\(title)")
        }
    }

    private func copyIconButton(value: String, fieldID: String, label: String) -> some View {
        let isCopied = copiedFieldID == fieldID
        return Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copiedFieldID = fieldID
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                if copiedFieldID == fieldID { copiedFieldID = nil }
            }
        } label: {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isCopied ? DesktopTheme.success : DesktopTheme.inkTertiary)
                .frame(width: 24, height: 22)
        }
        .buttonStyle(DesktopQuietButtonStyle())
        .help(isCopied ? "已复制" : label)
        .accessibilityLabel(isCopied ? "已复制" : label)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.hairline))
    }
}

/// Destructive counterpart of `DesktopActionPillButtonStyle` sharing identical 25pt height and geometry.
private struct RuleDestructivePillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }
    private struct Label: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DesktopTheme.danger)
                .padding(.horizontal, 10)
                .frame(height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering && enabled ? DesktopTheme.danger.opacity(0.14) : DesktopTheme.danger.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DesktopTheme.danger.opacity(hovering && enabled ? 0.42 : 0.24), lineWidth: 0.75)
                )
                .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.42)
                .scaleEffect(configuration.isPressed && enabled ? 0.97 : 1)
                .animation(.easeOut(duration: 0.14), value: hovering)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

/// Single-scan onboarding QR sheet for pairing a new phone with encrypted config + C-SOUL-V1 + active rules sync.
struct DesktopCloudSingleScanPairingSheet: View {
    @Bindable var store: DesktopCloudSelfStore
    @Environment(\.dismiss) private var dismiss
    @State private var now = Date()
    @State private var copiedLink = false
    @State private var copiedFingerprint = false

    private static let qrDisplaySize: CGFloat = 240
    private static let qrQuietZone: CGFloat = 20

    var body: some View {
        let ticket = store.issuedPairingTicket
        let remainingSeconds = ticket.map { max(0, Int(Date(timeIntervalSince1970: $0.expiresAt).timeIntervalSince(now))) } ?? 0
        let isExpired = ticket != nil && remainingSeconds == 0

        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("单次扫码配对新手机")
                    .font(DesktopTheme.serif(size: 20, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                Text("手机一次扫码即可建立配对，并通过加密信道自动同步当前模型配置、形象人设与已生效的行为习惯。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            qrContainer(ticket: ticket, isExpired: isExpired)

            if let issueError = store.pairingIssueError {
                Label(issueError, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let ticket {
                let endpointSummary = DesktopCloudSelfStore.formattedEndpoints(
                    addresses: ticket.addresses,
                    port: ticket.port
                )
                VStack(alignment: .leading, spacing: 8) {
                    infoRow("TLS 代理", value: endpointSummary, mono: true)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("证书指纹")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .frame(width: 64, alignment: .leading)
                        Text(ticket.fingerprint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DesktopTheme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(ticket.fingerprint, forType: .string)
                            copiedFingerprint = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.6))
                                copiedFingerprint = false
                            }
                        } label: {
                            Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(copiedFingerprint ? DesktopTheme.success : DesktopTheme.inkTertiary)
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(DesktopQuietButtonStyle())
                        .help(copiedFingerprint ? "已复制证书指纹" : "复制证书指纹")
                        .accessibilityLabel(copiedFingerprint ? "已复制证书指纹" : "复制证书指纹")
                    }
                    infoRow("同步内容", value: syncSummary(ticket.bootstrap), mono: false)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("有效期")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .frame(width: 64, alignment: .leading)
                        Text(remainingText(seconds: remainingSeconds))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(remainingSeconds <= 30 ? DesktopTheme.danger : DesktopTheme.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    infoRow("安全说明", value: "二维码不含明文 API Key 或 OAuth Token", mono: false, subtle: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.hairline))
            }

            HStack(spacing: 10) {
                Button {
                    guard let ticket else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ticket.deepLinkUrl, forType: .string)
                    copiedLink = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedLink = false
                    }
                } label: {
                    Label(copiedLink ? "已复制链接" : "复制配对链接", systemImage: copiedLink ? "checkmark" : "doc.on.doc")
                }
                .disabled(ticket == nil || isExpired || store.isIssuingPairing)

                Button {
                    copiedLink = false
                    copiedFingerprint = false
                    Task { await store.issueSingleScanPairing() }
                } label: {
                    HStack(spacing: 5) {
                        if store.isIssuingPairing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("刷新配对码")
                    }
                }
                .disabled(store.isIssuingPairing)

                Spacer()

                Button("完成") {
                    store.clearIssuedPairing()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(DesktopTheme.paper)
        .task {
            while !Task.isCancelled {
                now = Date()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder
    private func qrContainer(ticket: DesktopIssuedPairingTicket?, isExpired: Bool) -> some View {
        let totalSize = Self.qrDisplaySize + Self.qrQuietZone * 2
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 1)
                )

            if let ticket, let image = DesktopGatewayPairingSheet.qrImage(ticket.deepLinkUrl) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: Self.qrDisplaySize, height: Self.qrDisplaySize)
                    .padding(Self.qrQuietZone)
                    .opacity(isExpired || store.isIssuingPairing ? 0.16 : 1)
                    .accessibilityLabel("单次扫码配对二维码")
            } else if !store.isIssuingPairing {
                VStack(spacing: 8) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 32))
                        .foregroundStyle(Color.black.opacity(0.45))
                    Text("无法渲染二维码，请刷新配对码或复制链接")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.black.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .padding(20)
            }

            if store.isIssuingPairing {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("正在生成新配对码…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.black.opacity(0.75))
                }
                .padding(14)
                .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
            } else if isExpired {
                VStack(spacing: 10) {
                    Text("配对码已过期")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.85))
                    Button("刷新配对码") {
                        Task { await store.issueSingleScanPairing() }
                    }
                    .buttonStyle(.desktopProminent)
                }
                .padding(16)
                .background(Color.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .frame(width: totalSize, height: totalSize)
    }

    private func syncSummary(_ hint: DesktopPairingBootstrapHint) -> String {
        let auth = hint.siwcConfigured ? "SIWC" : (hint.authMode.isEmpty ? "apiKey" : hint.authMode)
        let provider = hint.provider.isEmpty ? "默认配置" : "\(hint.provider) (\(auth))"
        return "\(provider) · 人设 v\(hint.soulRevision) · \(hint.activeRulesCount) 条生效习惯"
    }

    private func infoRow(_ title: String, value: String, mono: Bool, subtle: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: mono ? 11.5 : (subtle ? 11.5 : 12), design: mono ? .monospaced : .default))
                .foregroundStyle(subtle ? DesktopTheme.inkTertiary : DesktopTheme.inkSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func remainingText(seconds: Int) -> String {
        if seconds <= 0 {
            return "已过期，请刷新配对码"
        }
        return String(format: "%d:%02d，仅可使用一次", seconds / 60, seconds % 60)
    }
}

struct DesktopHeartbeatBudgetRow: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    let apply: (Int) -> Void
    @State private var draft = ""

    nonisolated static func editedValue(_ draft: String, current: Int, range: ClosedRange<Int>) -> Int? {
        guard let amount = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(amount), amount != current else { return nil }
        return amount
    }

    var body: some View {
        let input = Self.editedValue(draft, current: value, range: range)
        HStack(spacing: 8) {
            Text(title)
            Text("\(range.lowerBound)–\(range.upperBound)").foregroundStyle(.secondary)
            Spacer()
            TextField(String(value), text: $draft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 86)
                .accessibilityLabel(title)
            Button("应用") {
                if let input { apply(input) }
            }
            .disabled(input == nil)
            .accessibilityLabel("应用" + title)
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .onChange(of: value) { _, updated in
            if Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)) == updated { draft = "" }
        }
    }
}

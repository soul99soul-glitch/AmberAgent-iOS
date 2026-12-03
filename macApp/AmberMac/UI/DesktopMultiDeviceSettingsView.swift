import AppKit
import EventKit
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import GatewayCore

/// §1 Unified macOS Settings › Amber 多终端
/// Segmented tabs: 云端 | 手机 | 本机
struct DesktopMultiDeviceSettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case cloud
        case phones
        case local

        var id: String { rawValue }
        var title: String {
            switch self {
            case .cloud: "云端"
            case .phones: "手机"
            case .local: "本机"
            }
        }
    }

    var cloudStore: DesktopCloudSelfStore?
    var gateway: DesktopGateway?
    @State private var selectedTab: Tab = .cloud
    @State private var expandedDeviceIds: Set<String> = []
    @State private var showRecentCloud = false
    @State private var showAdvancedCloud = false
    @State private var showRecentPhones = false
    @State private var showAdvancedPhones = false
    @State private var screenPeekPresented = false
    @State private var screenPeekDeviceId: String?
    @State private var confirmsUnpairCloud = false
    @State private var localPermissionNotice: String?

    init(cloudStore: DesktopCloudSelfStore?, gateway: DesktopGateway?, initialTab: Tab = .cloud) {
        self.cloudStore = cloudStore
        self.gateway = gateway
        self._selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("多终端分类", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .cloud:
                        cloudTabContent
                    case .phones:
                        phonesTabContent
                    case .local:
                        localTabContent
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            cloudStore?.startPolling()
            gateway?.startPolling()
        }
        .onDisappear {
            cloudStore?.stopPolling()
            gateway?.stopPolling()
        }
        .sheet(isPresented: $screenPeekPresented) {
            if let cloudStore {
                DesktopRemoteScreenPeekSheet(store: cloudStore, targetDeviceId: screenPeekDeviceId)
            }
        }
        .confirmationDialog("断开与 Amber 云端的连接？", isPresented: $confirmsUnpairCloud, titleVisibility: .visible) {
            Button("断开连接", role: .destructive) {
                Task { await cloudStore?.unpair() }
            }
            Button("保留", role: .cancel) {}
        } message: {
            Text("断开后将移除这台 Mac 的云端凭据，不影响已配对的本地手机连接。")
        }
    }

    // MARK: - 云端 Tab

    @ViewBuilder
    private var cloudTabContent: some View {
        if let store = cloudStore {
            if let pending = store.pendingPairing {
                pendingCloudPairingCard(store: store, pending: pending)
            } else {
                // 1. 状态卡（单行：连接状态 + 唯一主操作）
                statusCard(
                    icon: "icloud",
                    title: store.connection?.name ?? "Amber 云端",
                    statusText: store.connection == nil ? "未连接" : (store.isReachable == false ? "暂时无法连接" : "已连接"),
                    isConnected: store.connection != nil,
                    isReachable: store.isReachable != false,
                    primaryTitle: store.connection == nil ? "连接" : (store.isReachable == false ? "重新连接" : "断开"),
                    isDestructive: store.connection != nil && store.isReachable != false,
                    isBusy: store.isBusy
                ) {
                    if store.connection == nil {
                        store.pasteLinkFromClipboard()
                    } else if store.isReachable == false {
                        Task { await store.refresh() }
                    } else {
                        confirmsUnpairCloud = true
                    }
                }

                if let notice = store.notice, notice.isError {
                    errorRetryCard(message: "连接 Amber 云端时遇到问题，请重试。") {
                        Task { await store.refresh() }
                    }
                }

                // 2. 在线设备列表
                onlineDevicesCard(store: store, platformFilter: nil)

                // 3. 最近跨设备活动（默认折叠，最多 5 条）
                recentActivityCard(activities: store.recentCrossDeviceActivities, isExpanded: $showRecentCloud)

                // 4. 高级（默认折叠：所有原有云端设置、配置、同步、规则、心跳、诊断等）
                card {
                    DisclosureGroup("高级", isExpanded: $showAdvancedCloud) {
                        DesktopCloudSelfSettingsView(store: store, embeddedInAdvanced: true)
                            .padding(.top, 8)
                    }
                    .font(.system(size: 13, weight: .semibold))
                }
            }
        } else {
            card {
                Text("当前模式暂不可配置云端连接。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
    }

    // MARK: - 手机 Tab

    @ViewBuilder
    private var phonesTabContent: some View {
        if cloudStore?.connection == nil {
            card {
                HStack(spacing: 12) {
                    Image(systemName: "icloud")
                        .font(.system(size: 18))
                        .foregroundStyle(DesktopTheme.accent)
                    Text("跨设备接力、看屏、快传需要连接 Amber 云端")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DesktopTheme.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("去连接") { selectedTab = .cloud }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }

        if let gateway {
            // 1. 状态卡（单行）
            statusCard(
                icon: "iphone",
                title: "本地手机配对",
                statusText: gateway.isEnabled ? (gateway.status == .running ? "已开启 · \(gateway.devices.count) 台手机" : "正在准备") : "未连接",
                isConnected: gateway.isEnabled,
                isReachable: gateway.status == .running,
                primaryTitle: gateway.isEnabled ? "断开" : "连接",
                isDestructive: gateway.isEnabled,
                isBusy: false
            ) {
                if gateway.isEnabled {
                    gateway.disable()
                } else {
                    gateway.enable()
                }
            }
        }

        // 2. 在线设备列表（手机）
        if let store = cloudStore, store.connection != nil {
            onlineDevicesCard(store: store, platformFilter: ["ios", "android", "harmony", "harmonyos"])
        } else if let gateway {
            card {
                HStack {
                    Text("已配对手机").font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    if gateway.status == .running {
                        Button("配对手机…") { gateway.startPairing() }
                            .controlSize(.small)
                    }
                }
                if gateway.devices.isEmpty {
                    Text("暂无已配对手机。")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                } else {
                    ForEach(gateway.devices, id: \.id) { device in
                        HStack(spacing: 10) {
                            Image(systemName: device.platform == .ios ? "iphone" : "smartphone")
                                .foregroundStyle(DesktopTheme.accent)
                            Text(device.name).font(.system(size: 13, weight: .medium))
                            Spacer()
                            Text("本地已配对")
                                .font(.system(size: 11.5))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                }
            }
        }

        // 3. 最近跨设备活动（默认折叠）
        recentActivityCard(activities: cloudStore?.recentCrossDeviceActivities ?? [], isExpanded: $showRecentPhones)

        // 4. 高级（默认折叠：本地手机网关、推送凭据、Codex 配置等）
        if let gateway {
            card {
                DisclosureGroup("高级", isExpanded: $showAdvancedPhones) {
                    DesktopGatewaySettingsView(gateway: gateway)
                        .frame(minHeight: 360)
                        .padding(.top, 8)
                }
                .font(.system(size: 13, weight: .semibold))
            }
        }
    }

    // MARK: - 本机 Tab（合并所有跨端权限开关，打开时当场申请系统权限）

    @ViewBuilder
    private var localTabContent: some View {
        if let store = cloudStore {
            card {
                Text("允许其他设备调用这台 Mac 的能力")
                    .font(.system(size: 14, weight: .semibold))
                Text("所有能力默认关闭。开启需要系统授权的项目时，会当场向 macOS 申请权限；若未同意，开关会自动退回关闭。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                localToggleRow(
                    title: "设备状态与活跃度",
                    subtitle: "允许查看电量、网络和当前活跃状态",
                    isOn: Binding(
                        get: { store.deviceToolConsent.deviceStatus || store.shareLiveDevicePresenceEnabled },
                        set: { enabled in
                            store.deviceToolConsent.deviceStatus = enabled
                            store.setShareLiveDevicePresence(enabled)
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "剪贴板",
                    subtitle: "允许其他设备读取或写入这台 Mac 的剪贴板",
                    isOn: Binding(
                        get: { store.deviceToolConsent.clipboard },
                        set: { enabled in
                            store.deviceToolConsent.clipboard = enabled
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "日历",
                    subtitle: "允许按需读取日历日程（只读）",
                    isOn: Binding(
                        get: { store.deviceToolConsent.calendar },
                        set: { enabled in handleCalendarToggle(enabled, store: store) }
                    )
                )
                Divider()
                localToggleRow(
                    title: "提醒事项",
                    subtitle: "允许按需读取提醒事项（只读）",
                    isOn: Binding(
                        get: { store.deviceToolConsent.reminders },
                        set: { enabled in handleRemindersToggle(enabled, store: store) }
                    )
                )
                Divider()
                localToggleRow(
                    title: "本地对话历史检索",
                    subtitle: "允许其他设备检索这台 Mac 上的历史对话",
                    isOn: Binding(
                        get: { store.deviceToolConsent.history },
                        set: { enabled in
                            store.deviceToolConsent.history = enabled
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "本地记忆检索",
                    subtitle: "允许其他设备检索这台 Mac 上的记忆",
                    isOn: Binding(
                        get: { store.deviceToolConsent.memory },
                        set: { enabled in
                            store.deviceToolConsent.memory = enabled
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "邮件读取",
                    subtitle: "允许按需搜索并阅读已绑定的邮件",
                    isOn: Binding(
                        get: { store.deviceToolConsent.mailRead },
                        set: { enabled in
                            store.deviceToolConsent.mailRead = enabled
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "屏幕画面",
                    subtitle: "允许其他已配对设备查看这台 Mac 的屏幕截图",
                    isOn: Binding(
                        get: { store.deviceToolConsent.screenSnapshot },
                        set: { enabled in handleScreenSnapshotToggle(enabled, store: store) }
                    )
                )
                Divider()
                localToggleRow(
                    title: "远程执行任务",
                    subtitle: "允许其他设备把任务交给这台 Mac 执行",
                    isOn: Binding(
                        get: { store.deviceToolConsent.macRunTask },
                        set: { enabled in
                            store.deviceToolConsent.macRunTask = enabled
                        }
                    )
                )
                Divider()
                localToggleRow(
                    title: "远程打开链接",
                    subtitle: "允许其他设备在这台 Mac 的浏览器中打开网页链接",
                    isOn: Binding(
                        get: { store.deviceToolConsent.macOpenUrl },
                        set: { enabled in
                            store.deviceToolConsent.macOpenUrl = enabled
                        }
                    )
                )
            }

            if let localPermissionNotice {
                card {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield")
                            .foregroundStyle(.orange)
                        Text(localPermissionNotice)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            card {
                Text("当前模式暂不可配置本机跨设备权限。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
    }

    // MARK: - Shared Section Components

    private func statusCard(
        icon: String,
        title: String,
        statusText: String,
        isConnected: Bool,
        isReachable: Bool,
        primaryTitle: String,
        isDestructive: Bool,
        isBusy: Bool,
        onAction: @escaping () -> Void
    ) -> some View {
        card {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(DesktopTheme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isConnected ? (isReachable ? Color.green : Color.orange) : DesktopTheme.inkTertiary.opacity(0.4))
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                    }
                }
                Spacer()
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Button(primaryTitle, role: isDestructive ? .destructive : nil, action: onAction)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
    }

    private func errorRetryCard(message: String, onRetry: @escaping () -> Void) -> some View {
        card {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试", action: onRetry).controlSize(.small)
            }
        }
    }

    private func pendingCloudPairingCard(store: DesktopCloudSelfStore, pending: DesktopCloudPairingPayload) -> some View {
        card {
            Text("确认连接 Amber 云端").font(.system(size: 14, weight: .semibold))
            Text("\(pending.name)（\(pending.addrs.joined(separator: " · "))）")
                .font(.system(size: 12.5))
                .foregroundStyle(DesktopTheme.inkSecondary)
            HStack(spacing: 10) {
                Button("确认连接") { Task { await store.confirmPairing() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy)
                Button("取消") { store.pendingPairing = nil }
                    .disabled(store.isBusy)
            }
        }
    }

    @ViewBuilder
    private func onlineDevicesCard(store: DesktopCloudSelfStore, platformFilter: Set<String>?) -> some View {
        let devices = store.pairedDeviceListEntries.filter { entry in
            guard let platformFilter else { return true }
            return platformFilter.contains(entry.platform.lowercased())
        }
        card {
            Text("在线设备").font(.system(size: 13.5, weight: .semibold))
            if devices.isEmpty {
                Text(store.connection == nil ? "连接 Amber 云端后可查看所有在线设备。" : "暂无其他已配对设备在线。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            } else {
                ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                    if index > 0 { Divider() }
                    let isExpanded = expandedDeviceIds.contains(device.id)
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                if isExpanded { expandedDeviceIds.remove(device.id) }
                                else { expandedDeviceIds.insert(device.id) }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: device.platformSymbolName)
                                    .font(.system(size: 15))
                                    .foregroundStyle(DesktopTheme.accent)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name).font(.system(size: 13, weight: .medium)).foregroundStyle(DesktopTheme.ink)
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(device.online ? Color.green : DesktopTheme.inkTertiary.opacity(0.4))
                                            .frame(width: 6, height: 6)
                                        Text(device.online ? "在线" : "离线")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(device.online ? Color.green : DesktopTheme.inkTertiary)
                                        Text("·").foregroundStyle(DesktopTheme.inkTertiary)
                                        Text(CrossDeviceCapabilityDisplay.relativeActiveText(epochMs: device.lastActiveAt))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                    }
                                }
                                Spacer()
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                        }
                        .buttonStyle(.plain)

                        if isExpanded {
                            let labels = CrossDeviceCapabilityDisplay.deduplicatedHumanLabels(for: device.capabilities)
                            if !labels.isEmpty {
                                Text("支持能力：\(labels.joined(separator: "、"))")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                            let showScreen = device.online && device.supportsScreenSnapshot && store.cloudFeatureAvailability.screenPeekSupported
                            let showFile = device.online && store.cloudFeatureAvailability.relaySupported
                            let showHandoff = store.cloudFeatureAvailability.handoffSupported
                            if showScreen || showFile || showHandoff {
                                HStack(spacing: 8) {
                                    if showScreen {
                                        Button("看屏幕") {
                                            screenPeekDeviceId = device.deviceId
                                            screenPeekPresented = true
                                        }
                                        .controlSize(.small)
                                    }
                                    if showFile {
                                        Button("发文件") {
                                            pickAndSendFile(to: device, store: store)
                                        }
                                        .controlSize(.small)
                                    }
                                    if showHandoff {
                                        Button("接力到这台") {
                                            Task {
                                                if let req = await store.activeConversationFullHandoffProvider?(device.deviceId, nil, nil) {
                                                    _ = await store.createUnifiedConversationHandoff(req)
                                                }
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func recentActivityCard(activities: [CrossDeviceRecentActivityItem], isExpanded: Binding<Bool>) -> some View {
        card {
            DisclosureGroup(isExpanded: isExpanded) {
                if activities.isEmpty {
                    Text("暂无最近跨设备活动。")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.top, 6)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(activities.prefix(5).enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { Divider() }
                            HStack(spacing: 10) {
                                Image(systemName: item.symbolName)
                                    .foregroundStyle(DesktopTheme.accent)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.system(size: 12.5, weight: .medium))
                                    if !item.detail.isEmpty {
                                        Text(item.detail)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Text(item.statusLabel)
                                    .font(.system(size: 11))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                        }
                    }
                    .padding(.top, 8)
                }
            } label: {
                HStack {
                    Text("最近跨设备活动").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if !activities.isEmpty {
                        Text("\(min(activities.count, 5))")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
            }
        }
    }

    private func localToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
        .toggleStyle(.switch)
    }

    private func handleScreenSnapshotToggle(_ enabled: Bool, store: DesktopCloudSelfStore) {
        localPermissionNotice = nil
        guard enabled else {
            store.deviceToolConsent.screenSnapshot = false
            return
        }
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() {
            store.deviceToolConsent.screenSnapshot = true
        } else {
            store.deviceToolConsent.screenSnapshot = false
            localPermissionNotice = "未获得系统录屏权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 录屏与系统录音」允许 Amber 后再试。"
        }
    }

    private func handleCalendarToggle(_ enabled: Bool, store: DesktopCloudSelfStore) {
        localPermissionNotice = nil
        guard enabled else {
            store.deviceToolConsent.calendar = false
            return
        }
        Task { @MainActor in
            let current = EKEventStore.authorizationStatus(for: .event)
            let granted: Bool
            if current == .fullAccess {
                granted = true
            } else if current == .notDetermined {
                granted = (try? await EKEventStore().requestFullAccessToEvents()) == true
            } else {
                granted = false
            }
            if granted {
                store.deviceToolConsent.calendar = true
            } else {
                store.deviceToolConsent.calendar = false
                localPermissionNotice = "未获得系统日历权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 日历」允许 Amber 后再试。"
            }
        }
    }

    private func handleRemindersToggle(_ enabled: Bool, store: DesktopCloudSelfStore) {
        localPermissionNotice = nil
        guard enabled else {
            store.deviceToolConsent.reminders = false
            return
        }
        Task { @MainActor in
            let current = EKEventStore.authorizationStatus(for: .reminder)
            let granted: Bool
            if current == .fullAccess {
                granted = true
            } else if current == .notDetermined {
                granted = (try? await EKEventStore().requestFullAccessToReminders()) == true
            } else {
                granted = false
            }
            if granted {
                store.deviceToolConsent.reminders = true
            } else {
                store.deviceToolConsent.reminders = false
                localPermissionNotice = "未获得系统提醒事项权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 提醒事项」允许 Amber 后再试。"
            }
        }
    }

    private func pickAndSendFile(to device: CrossDeviceListEntry, store: DesktopCloudSelfStore) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                store.notice = .init(text: "无法读取所选文件，请重试", isError: true)
                return
            }
            guard data.count <= RelayStore.maxItemBytes else {
                store.notice = .init(text: "文件超过 8 MB 限制，暂不支持发送", isError: true)
                return
            }
            let argsJSON = (try? JSONSerialization.data(withJSONObject: [
                "deviceId": device.deviceId,
                "path": url.path
            ])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            _ = await store.executeRelayAgentTool(name: CrossDeviceToolNames.deviceSendFile, argumentsJSON: argsJSON)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.hairline))
    }
}

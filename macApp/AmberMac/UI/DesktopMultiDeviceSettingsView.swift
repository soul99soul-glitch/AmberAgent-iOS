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
    @State private var cloudPairingSheetPresented = false
    @State private var cloudPairingLink = ""
    @State private var confirmsUnpairCloud = false
    @State private var localPermissionNotice: String?
    @State private var renameTargetDevice: CrossDeviceListEntry?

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
                .fixedSize()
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
        .background(DesktopTheme.paper)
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
        .sheet(isPresented: $cloudPairingSheetPresented) {
            if let cloudStore {
                DesktopCloudSingleScanPairingSheet(store: cloudStore)
            }
        }
        .sheet(item: $renameTargetDevice) { target in
            if let cloudStore {
                DesktopCrossDeviceRenameSheet(device: target) { newName in
                    await cloudStore.renameDevice(deviceId: target.deviceId, name: newName)
                }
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

                if let cleanupError = store.credentialCleanupError {
                    card {
                        cloudPairingError(cleanupError)
                        if let notice = store.notice, !notice.isError {
                            Text(notice.text).font(.callout)
                        }
                        Button("重试清理") { store.retryCredentialCleanup() }
                            .buttonStyle(.desktopTintedPill)
                            .disabled(store.isBusy)
                    }
                }

                if let notice = store.notice, notice.isError {
                    card {
                        cloudPairingError(notice.text)
                        if store.connection == nil {
                            HStack(spacing: 10) {
                                TextField("粘贴配对链接", text: $cloudPairingLink)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { submitCloudPairingLink(store) }
                                Button("继续") { submitCloudPairingLink(store) }
                                    .buttonStyle(.desktopTintedPill)
                                    .disabled(cloudPairingLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                }

                // 2. 在线设备列表
                onlineDevicesCard(store: store, platformFilter: nil)

                // 3. 最近跨设备活动（默认折叠，最多 5 条）
                recentActivityCard(activities: store.recentCrossDeviceActivities, isExpanded: $showRecentCloud)

                // 4. 高级（默认折叠：所有原有云端设置、配置、同步、规则、心跳、诊断等）
                advancedDisclosureCard(isExpanded: $showAdvancedCloud)
                if showAdvancedCloud {
                    if store.connection != nil {
                        DesktopCloudSelfSettingsView(store: store, embeddedInAdvanced: true)
                    } else {
                        card {
                            HStack(spacing: 12) {
                                Text("连接 Amber 云端后可在此管理云端配置、同步、定时检查与习惯规则。")
                                    .font(.system(size: 12))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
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
        // §3.4 Migration guidance: Mac gateway merges into Amber Cloud; no new pure-Mac pairing entry.
        if let store = cloudStore, store.connection != nil {
            if let gateway, gateway.isEnabled || !gateway.devices.isEmpty {
                card {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accent)
                            .frame(width: 28, height: 28)
                            .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已通过 Amber 云端协同，可停用旧版本地网关")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(DesktopTheme.ink)
                            Text("手机通过云端扫码即可接收这台 Mac 的审批、定时任务与接力，不再需要单独维护旧版直连服务。")
                                .font(.system(size: 12))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Button("生成云端配对码") {
                                    cloudPairingSheetPresented = true
                                    Task { await store.issueSingleScanPairing() }
                                }
                                .buttonStyle(.desktopProminent)
                                if gateway.isEnabled {
                                    Button("停用旧版网关", role: .destructive) {
                                        gateway.disable()
                                    }
                                    .buttonStyle(DesktopCrossDeviceDestructivePillStyle())
                                }
                            }
                            .padding(.top, 4)
                        }
                    }
                }
            }
        } else {
            card {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "icloud")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accent)
                        .frame(width: 28, height: 28)
                        .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(gateway?.isEnabled == true ? "升级到 Amber 云端" : "跨设备接力、看屏、快传需要连接 Amber 云端")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DesktopTheme.ink)
                        Text(gateway?.isEnabled == true
                            ? "旧版直连网关即将退场。请先连接 Amber 云端，再一键生成云端配对码邀请手机迁移，Mac 的定时任务与审批会自动并入云端。"
                            : "所有设备统一通过 Amber 云端连接与协同，请先完成云端接入。")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("去连接") { selectedTab = .cloud }
                        .buttonStyle(.desktopProminent)
                }
            }
        }

        // 2. 在线设备列表（手机）
        if let store = cloudStore, store.connection != nil {
            card {
                HStack {
                    Text("添加手机到 Amber 云端")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Button("生成云端配对码…") {
                        cloudPairingSheetPresented = true
                        Task { await store.issueSingleScanPairing() }
                    }
                    .buttonStyle(.desktopActionPill)
                }
                Text("手机扫码后即可与这台 Mac 双向接力、远程审批、查看屏幕并共享定时任务。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            onlineDevicesCard(store: store, platformFilter: ["ios", "android", "harmony", "harmonyos"])
        } else if let gateway, !gateway.devices.isEmpty {
            card {
                HStack {
                    Text("旧版已配对手机").font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    Text("仅兼容保留")
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                ForEach(gateway.devices, id: \.id) { device in
                    HStack(spacing: 10) {
                        Image(systemName: device.platform == .ios ? "iphone" : "smartphone")
                            .foregroundStyle(DesktopTheme.accent)
                        Text(device.name).font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text("旧版直连")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
            }
        }

        // 3. 最近跨设备活动（默认折叠）
        recentActivityCard(activities: cloudStore?.recentCrossDeviceActivities ?? [], isExpanded: $showRecentPhones)

        // 4. 高级（默认折叠：旧版网关兼容状态与停用）
        if let gateway {
            advancedDisclosureCard(isExpanded: $showAdvancedPhones)
            if showAdvancedPhones {
                DesktopGatewaySettingsView(gateway: gateway, embeddedInAdvanced: true)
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
                    title: "屏幕录制",
                    subtitle: "允许录制这台 Mac 的短视频（1–30 秒，不超过 8 MB），每次仍需单次确认",
                    isOn: Binding(
                        get: { store.deviceToolConsent.screenRecord },
                        set: { enabled in handleScreenRecordToggle(enabled, store: store) }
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
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(DesktopTheme.accent)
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
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DesktopTheme.accent)
                    .frame(width: 30, height: 30)
                    .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isConnected ? (isReachable ? DesktopTheme.success : DesktopTheme.accent) : DesktopTheme.inkTertiary.opacity(0.45))
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                    }
                }
                Spacer(minLength: 12)
                if isBusy {
                    ProgressView().controlSize(.small)
                } else if isDestructive {
                    Button(primaryTitle, role: .destructive, action: onAction)
                        .buttonStyle(DesktopCrossDeviceDestructivePillStyle())
                } else {
                    Button(primaryTitle, action: onAction)
                        .buttonStyle(.desktopProminent)
                }
            }
        }
    }

    private func submitCloudPairingLink(_ store: DesktopCloudSelfStore) {
        store.receivePairingLink(cloudPairingLink)
        if store.pendingPairing != nil { cloudPairingLink = "" }
    }

    private func cloudPairingError(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(DesktopTheme.accent)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(DesktopTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pendingCloudPairingCard(store: DesktopCloudSelfStore, pending: DesktopCloudPairingPayload) -> some View {
        card {
            Text("确认连接 Amber 云端").font(.system(size: 14, weight: .semibold))
            Text("\(pending.name)（\(pending.addrs.joined(separator: " · "))）")
                .font(.system(size: 12.5))
                .foregroundStyle(DesktopTheme.inkSecondary)
            if let notice = store.notice, notice.isError {
                cloudPairingError(notice.text)
            }
            HStack(spacing: 10) {
                Button("确认连接") { Task { await store.confirmPairing() } }
                    .buttonStyle(.desktopProminent)
                    .disabled(store.isBusy)
                Button("取消") {
                    store.cancelPairing()
                    cloudPairingLink = ""
                }
                    .buttonStyle(.desktopActionPill)
                    .disabled(store.isBusy)
                if store.isBusy {
                    ProgressView("正在连接…").controlSize(.small)
                }
            }
        }
    }

    private func presenceDotColor(for presence: CrossDeviceListEntry.PresenceState) -> Color {
        switch presence {
        case .online: DesktopTheme.success
        case .standby: DesktopTheme.accent
        case .offline: DesktopTheme.inkTertiary.opacity(0.45)
        }
    }

    private func presenceTextColor(for presence: CrossDeviceListEntry.PresenceState) -> Color {
        switch presence {
        case .online: DesktopTheme.success
        case .standby: DesktopTheme.accent
        case .offline: DesktopTheme.inkTertiary
        }
    }

    @ViewBuilder
    private func onlineDevicesCard(store: DesktopCloudSelfStore, platformFilter: Set<String>?) -> some View {
        let devices = store.pairedDeviceListEntries.filter { entry in
            guard let platformFilter else { return true }
            return platformFilter.contains(entry.platform.lowercased())
        }
        card {
            Text("在线设备")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
            if devices.isEmpty {
                Text(store.connection == nil ? "连接 Amber 云端后可查看所有在线设备。" : "暂无其他已配对设备在线。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            } else {
                ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                    if index > 0 { Divider() }
                    let isExpanded = expandedDeviceIds.contains(device.id)
                    let presence = device.presenceState
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                if isExpanded { expandedDeviceIds.remove(device.id) }
                                else { expandedDeviceIds.insert(device.id) }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: device.platformSymbolName)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(DesktopTheme.accent)
                                    .frame(width: 26, height: 26)
                                    .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(DesktopTheme.ink)
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(presenceDotColor(for: presence))
                                            .frame(width: 6, height: 6)
                                        Text(device.statusDisplayText)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(presenceTextColor(for: presence))
                                        Text("·").foregroundStyle(DesktopTheme.inkTertiary)
                                        Text(CrossDeviceCapabilityDisplay.relativeActiveText(epochMs: device.lastActiveAt))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(DesktopTheme.inkTertiary)
                                    }
                                }
                                Spacer(minLength: 8)
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isExpanded {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("状态：\(device.statusDisplayText)")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(presence == .offline ? DesktopTheme.inkTertiary : presenceTextColor(for: presence))
                                let labels = CrossDeviceCapabilityDisplay.deduplicatedHumanLabels(for: device.capabilities)
                                if !labels.isEmpty {
                                    Text("支持能力：\(labels.joined(separator: "、"))")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                }
                                let showScreen = device.online && device.supportsScreenSnapshot && store.cloudFeatureAvailability.screenPeekSupported
                                let showFile = device.online && store.cloudFeatureAvailability.relaySupported
                                let showRename = store.connection != nil
                                let showHandoff = store.cloudFeatureAvailability.handoffSupported
                                if showScreen || showFile || showRename || showHandoff {
                                    HStack(spacing: 8) {
                                        if showScreen {
                                            Button("看屏幕") {
                                                screenPeekDeviceId = device.deviceId
                                                screenPeekPresented = true
                                            }
                                            .buttonStyle(.desktopActionPill)
                                        }
                                        if showFile {
                                            Button("发文件") {
                                                pickAndSendFile(to: device, store: store)
                                            }
                                            .buttonStyle(.desktopActionPill)
                                        }
                                        if showRename {
                                            Button("重命名") {
                                                renameTargetDevice = device
                                            }
                                            .buttonStyle(.desktopActionPill)
                                        }
                                        if showHandoff {
                                            Button("接力到这台") {
                                                Task {
                                                    if let req = await store.activeConversationFullHandoffProvider?(device.deviceId, nil, nil, .continue) {
                                                        let continuity = store.activeConversationContinuityProvider?(req.sourceConversationId, req.pendingTask)
                                                        let phase2 = DesktopPhase2HandoffCreateRequest(
                                                            from: req,
                                                            kind: .continue,
                                                            targetConversationId: nil,
                                                            continuity: continuity
                                                        )
                                                        _ = await store.createPhase2ConversationHandoff(phase2)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.desktopTintedPill)
                                        }
                                    }
                                }
                            }
                            .padding(.leading, 36)
                        }
                    }
                    .contextMenu {
                        if store.connection != nil {
                            Button {
                                renameTargetDevice = device
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                        }
                    }
                }
            }
        }
    }

    private func recentActivityCard(activities: [CrossDeviceRecentActivityItem], isExpanded: Binding<Bool>) -> some View {
        card {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("最近跨设备活动")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    if !activities.isEmpty {
                        Text("\(min(activities.count, 5))")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded.wrappedValue {
                Divider()
                if activities.isEmpty {
                    Text("暂无最近跨设备活动。")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(activities.prefix(5).enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { Divider() }
                            HStack(spacing: 10) {
                                Image(systemName: item.symbolName)
                                    .foregroundStyle(DesktopTheme.accent)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(DesktopTheme.ink)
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
                }
            }
        }
    }

    private func advancedDisclosureCard(isExpanded: Binding<Bool>) -> some View {
        card {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text("高级")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                    Spacer()
                    Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func localToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesktopTheme.ink)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(title)
        }
        .padding(.vertical, 2)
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

    private func handleScreenRecordToggle(_ enabled: Bool, store: DesktopCloudSelfStore) {
        localPermissionNotice = nil
        guard enabled else {
            store.deviceToolConsent.screenRecord = false
            return
        }
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() {
            store.deviceToolConsent.screenRecord = true
        } else {
            store.deviceToolConsent.screenRecord = false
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

@MainActor
private struct DesktopCrossDeviceRenameSheet: View {
    @Environment(\.dismiss) private var dismiss

    let device: CrossDeviceListEntry
    let onSave: (String) async -> DesktopCloudSelfStore.DeviceRenameResult

    @State private var draft: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFieldFocused: Bool

    init(
        device: CrossDeviceListEntry,
        onSave: @escaping (String) async -> DesktopCloudSelfStore.DeviceRenameResult
    ) {
        self.device = device
        self.onSave = onSave
        let initial = String(device.name.prefix(DesktopCloudClient.maxDeviceNameLength))
        self._draft = State(initialValue: initial)
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !isSaving && !trimmedDraft.isEmpty && trimmedDraft.count <= DesktopCloudClient.maxDeviceNameLength
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重命名设备")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)

            TextField("输入设备名称", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($isFieldFocused)
                .disabled(isSaving)
                .onSubmit { submit() }
                .onChange(of: draft) { _, next in
                    if next.count > DesktopCloudClient.maxDeviceNameLength {
                        draft = String(next.prefix(DesktopCloudClient.maxDeviceNameLength))
                    }
                    if errorMessage != nil {
                        errorMessage = nil
                    }
                }

            HStack(alignment: .top, spacing: 8) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text("\(draft.count)/\(DesktopCloudClient.maxDeviceNameLength)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("取消") { dismiss() }
                    .buttonStyle(.desktopActionPill)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.horizontal, 10)
                } else {
                    Button("保存") { submit() }
                        .buttonStyle(.desktopProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 360)
        .background(DesktopTheme.paper)
        .interactiveDismissDisabled(isSaving)
        .onAppear {
            isFieldFocused = true
        }
    }

    private func submit() {
        guard canSave else { return }
        let nameToSave = trimmedDraft
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            let result = await onSave(nameToSave)
            isSaving = false
            if result.ok {
                dismiss()
            } else {
                errorMessage = result.errorMessage ?? "重命名设备失败，请稍后重试"
            }
        }
    }
}

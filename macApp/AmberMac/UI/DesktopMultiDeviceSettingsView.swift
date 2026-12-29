import AppKit
import EventKit
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import GatewayCore

struct DesktopMultiDeviceSettingsView: View {
    var cloudStore: DesktopCloudSelfStore?
    var gateway: DesktopGateway?
    var tasks: DesktopAgentTasks?

    private enum Page { case cloud, local, gateway }

    @State private var page: Page?
    @State private var showRecentCloud = false
    @State private var screenPeekPresented = false
    @State private var screenPeekDeviceId: String?
    @State private var cloudPairingSheetPresented = false
    @State private var cloudPairingLink = ""
    @State private var confirmsUnpairCloud = false
    @State private var localPermissionNotice: String?
    @State private var renameTargetDevice: CrossDeviceListEntry?
    @State private var removalTarget: CrossDeviceListEntry?

    var body: some View {
        VStack(spacing: 0) {
            if page != nil {
                DesktopSettingsBackButton("连接与权限") { page = nil }
            }
            switch page {
            case .cloud:
                if let store = cloudStore { cloudDetail(store) }
            case .local:
                if let store = cloudStore { localPermissions(store) }
            case .gateway:
                if let gateway {
                    ScrollView { DesktopGatewaySettingsView(gateway: gateway, embeddedInAdvanced: true).padding(20) }
                }
            case nil:
                overview
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
        .onAppear { gateway?.startPolling() }
        .onChange(of: cloudStore?.connection?.deviceId, initial: true) { _, id in
            if id != nil { cloudStore?.startPolling() }
            else {
                cloudPairingSheetPresented = false
                renameTargetDevice = nil
                if page == .cloud { page = nil }
            }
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
        .sheet(isPresented: $cloudPairingSheetPresented, onDismiss: { cloudStore?.clearIssuedPairing() }) {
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
        .onChange(of: cloudStore?.connection) { removalTarget = nil }
        .alert("移除「\(removalTarget?.name ?? "")」？", isPresented: Binding(
            get: { removalTarget != nil },
            set: { if !$0 { removalTarget = nil } }
        ), presenting: removalTarget) { device in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard let store = cloudStore, let connection = store.connection else { return }
                Task {
                    guard store.connection == connection else { return }
                    await store.removeDevice(deviceId: device.deviceId)
                }
            }
        } message: { _ in
            Text("移除后该设备将断开连接，需要重新扫码配对。")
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

    private var overview: some View {
        Form {
            Section {
                if let store = cloudStore {
                    devices(store)
                } else {
                    Label("这台 Mac", systemImage: "laptopcomputer")
                }
            } header: {
                HStack {
                    Text("我的设备")
                    Spacer()
                    if let store = cloudStore, store.connection != nil {
                        Button("添加", systemImage: "plus") {
                            cloudPairingSheetPresented = true
                            Task { await store.issueSingleScanPairing() }
                        }.buttonStyle(.borderless).disabled(store.isIssuingPairing)
                    }
                }
            }
            Section("连接") {
                if let store = cloudStore {
                    if let pending = store.pendingPairing {
                        pendingCloudPairingCard(store: store, pending: pending)
                    } else if let connection = store.connection {
                        DesktopSettingsRow(connection.name, icon: "icloud",
                            value: store.isReachable == false ? "暂时无法连接" :
                                (store.isReachable == true || store.deviceListState == .loaded ? "已连接" : "已配对")) {
                            page = .cloud
                        }
                    } else {
                        LabeledContent("Amber 云端") {
                            Button("粘贴配对链接") { store.pasteLinkFromClipboard() }
                        }
                        if store.notice?.isError == true {
                            HStack {
                                TextField("配对链接", text: $cloudPairingLink)
                                    .onSubmit { submitCloudPairingLink(store) }
                                Button("继续") { submitCloudPairingLink(store) }
                                    .disabled(cloudPairingLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                    if let error = store.credentialCleanupError {
                        LabeledContent(error) { Button("重试清理") { store.retryCredentialCleanup() } }
                    }
                    if let notice = store.notice, store.pendingPairing == nil {
                        Text(notice.text).font(.caption)
                            .foregroundStyle(notice.isError ? DesktopTheme.danger : DesktopTheme.inkSecondary)
                    }
                }
                if let gateway, gateway.isEnabled || !gateway.devices.isEmpty {
                    DesktopSettingsRow("旧版本地网关", icon: "network", value: gateway.isEnabled ? "已启用" : "已停用") {
                        page = .gateway
                    }
                }
            }
            Section("权限") {
                #if !AMBER_MAC_PREVIEW
                DesktopMacUIPermissions()
                #endif
                if let tasks { DesktopToolApprovalSettings(tasks: tasks) }
                if cloudStore != nil {
                    DesktopSettingsRow("允许其他设备访问本机", icon: "lock.shield") { page = .local }
                }
            }
            if let store = cloudStore, !store.recentCrossDeviceActivities.isEmpty {
                Section { recentActivityCard(activities: store.recentCrossDeviceActivities, isExpanded: $showRecentCloud) }
            }
        }
    }

    @ViewBuilder private func devices(_ store: DesktopCloudSelfStore) -> some View {
        let entries = store.pairedDeviceListEntries
        let localID = store.connection?.deviceId
        let me = entries.first { $0.deviceId == localID }
        let peers = entries.filter { $0.deviceId != localID }
        HStack {
            Label(me?.name ?? store.status?.device.name ?? DesktopCloudSelfStore.deviceName, systemImage: "laptopcomputer")
            Spacer()
            Text("本机").foregroundStyle(.secondary)
        }.frame(minHeight: 30)
        if localID != nil {
            ForEach(peers) { device in deviceRow(device, store: store) }
            if store.deviceListState == .failed {
                LabeledContent("设备列表未能更新") {
                    Button("重试") { Task { await store.refreshPairedDevicesCapabilities() } }
                }
            } else if peers.isEmpty {
                if store.deviceListState == .loaded {
                    Text("还没有添加其他设备").foregroundStyle(.secondary)
                } else {
                    ProgressView("正在获取设备…").controlSize(.small)
                }
            }
        }
    }

    private func deviceRow(_ device: CrossDeviceListEntry, store: DesktopCloudSelfStore) -> some View {
        HStack(spacing: 10) {
            Image(systemName: device.platformSymbolName).foregroundStyle(DesktopTheme.accent).frame(width: 18)
            Text(device.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if device.online {
                Text(device.isDirectConnected ? "直连" : "云端").font(.caption).foregroundStyle(.secondary)
            }
            Circle().fill(presenceDotColor(for: device.presenceState)).frame(width: 6, height: 6)
            Text(device.statusDisplayText).font(.callout).foregroundStyle(presenceTextColor(for: device.presenceState))
            Menu {
                if device.online && device.supportsScreenSnapshot && store.cloudFeatureAvailability.screenPeekSupported {
                    Button("看屏幕") {
                        screenPeekDeviceId = device.deviceId
                        screenPeekPresented = true
                    }
                }
                if device.online && store.cloudFeatureAvailability.relaySupported {
                    Button("发文件…") { pickAndSendFile(to: device, store: store) }
                }
                if store.cloudFeatureAvailability.handoffSupported {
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
                }
                deviceManagementActions(device, store: store)
                let labels = CrossDeviceCapabilityDisplay.deduplicatedHumanLabels(for: device.capabilities)
                if !labels.isEmpty {
                    Menu("支持的能力") { ForEach(labels, id: \.self) { Text($0) } }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(device.name)的操作")
        }
        .frame(minHeight: 34)
        .contextMenu { deviceManagementActions(device, store: store) }
    }

    @ViewBuilder private func deviceManagementActions(_ device: CrossDeviceListEntry, store: DesktopCloudSelfStore) -> some View {
        Button("重命名…") { renameTargetDevice = device }
            .disabled(store.removingDeviceID == device.deviceId)
        Button("移除设备", role: .destructive) { removalTarget = device }
            .disabled(store.removingDeviceID != nil)
    }

    private func cloudDetail(_ store: DesktopCloudSelfStore) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if store.isReachable == false {
                    Button("重新连接") { Task { await store.refresh() } }
                }
                if let notice = store.notice, notice.isError { cloudPairingError(notice.text) }
                DesktopCloudSelfSettingsView(store: store, embeddedInAdvanced: true)
                Button("断开这台 Mac 的连接…", role: .destructive) { confirmsUnpairCloud = true }
                    .disabled(store.isBusy)
            }.padding(20)
        }
    }

    private func localPermissions(_ store: DesktopCloudSelfStore) -> some View {
        Form {
            Section("设备与剪贴板") {
                Toggle("向云端上报本机活跃状态", isOn: Binding(
                    get: { store.shareLiveDevicePresenceEnabled }, set: store.setShareLiveDevicePresence
                )).toggleStyle(.switch).controlSize(.small)
                localToggleRow(
                    title: "查询设备状态",
                    subtitle: "允许查看电量、网络和当前活跃状态",
                    isOn: Binding(
                        get: { store.deviceToolConsent.deviceStatus },
                        set: { enabled in
                            store.deviceToolConsent.deviceStatus = enabled
                        }
                    )
                )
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
            }
            Section("个人数据") {
                localToggleRow(
                    title: "日历",
                    subtitle: "允许按需读取日历日程（只读）",
                    isOn: Binding(
                        get: { store.deviceToolConsent.calendar },
                        set: { enabled in handleCalendarToggle(enabled, store: store) }
                    )
                )
                localToggleRow(
                    title: "提醒事项",
                    subtitle: "允许按需读取提醒事项（只读）",
                    isOn: Binding(
                        get: { store.deviceToolConsent.reminders },
                        set: { enabled in handleRemindersToggle(enabled, store: store) }
                    )
                )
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
            }
            Section("屏幕共享") {
                localToggleRow(
                    title: "屏幕画面",
                    subtitle: "允许其他已配对设备查看这台 Mac 的屏幕截图",
                    isOn: Binding(
                        get: { store.deviceToolConsent.screenSnapshot },
                        set: { enabled in handleScreenSnapshotToggle(enabled, store: store) }
                    )
                )
                localToggleRow(
                    title: "屏幕录制",
                    subtitle: "允许录制这台 Mac 的短视频（1–30 秒，不超过 8 MB），每次仍需单次确认",
                    isOn: Binding(
                        get: { store.deviceToolConsent.screenRecord },
                        set: { enabled in handleScreenRecordToggle(enabled, store: store) }
                    )
                )
            }
            Section("远程操作") {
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
    private func recentActivityCard(activities: [CrossDeviceRecentActivityItem], isExpanded: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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

    private func localToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesktopTheme.ink)
                if let localPermissionNotice, localPermissionNotice.hasPrefix(title + "：") {
                    Text(localPermissionNotice).font(.caption).foregroundStyle(DesktopTheme.danger)
                } else {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
            localPermissionNotice = "屏幕画面：未获得系统录屏权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 录屏与系统录音」允许 Amber 后再试。"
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
            localPermissionNotice = "屏幕录制：未获得系统录屏权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 录屏与系统录音」允许 Amber 后再试。"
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
                localPermissionNotice = "日历：未获得系统日历权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 日历」允许 Amber 后再试。"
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
                localPermissionNotice = "提醒事项：未获得系统提醒事项权限，开关已关闭。请前往「系统设置 › 隐私与安全性 › 提醒事项」允许 Amber 后再试。"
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

#if !AMBER_MAC_PREVIEW
private struct DesktopMacUIPermissions: View {
    @State private var ax = false
    @State private var post = false
    @State private var listen = true
    @State private var screen = false
    @State private var fallback: String?

    private func refresh() {
        ax = AXIsProcessTrusted()
        post = CGPreflightPostEventAccess()
        listen = CGPreflightListenEventAccess()
        screen = CGPreflightScreenCaptureAccess()
    }

    private func open(_ pane: String, _ title: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane),
           NSWorkspace.shared.open(url) { return }
        fallback = "系统设置 → 隐私与安全性 → " + title
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    var body: some View {
        Group {
            LabeledContent {
                if ax && post { Text("已允许").foregroundStyle(.secondary) }
                else {
                    Button("去开启") {
                        if !AXIsProcessTrusted() {
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        } else if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
                        refresh()
                        if !ax || !post { open("Accessibility", "辅助功能") }
                    }
                }
            } label: {
                Text("辅助功能")
                Text("操作键盘和鼠标")
                if !listen {
                    Button("开启输入监控以便急停") {
                        if !CGRequestListenEventAccess() { open("ListenEvent", "输入监控") }
                        refresh()
                    }.buttonStyle(.link)
                }
            }
            LabeledContent {
                if screen { Text("已允许").foregroundStyle(.secondary) }
                else {
                    Button("去开启") {
                        if !CGRequestScreenCaptureAccess() { open("ScreenCapture", "录屏与系统录音") }
                        refresh()
                    }
                }
            } label: {
                Text("屏幕录制")
                Text("查看窗口画面")
            }
            if let fallback { Text(fallback).font(.caption) }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }
}
#endif

import EventKit
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - §1 Single-Line Status Card

@MainActor
struct IOSCrossDeviceStatusCard: View {
    let icon: String
    let title: String
    let statusText: String
    let isConnected: Bool
    let isReachable: Bool
    let primaryActionTitle: String
    let isDestructiveAction: Bool
    let isBusy: Bool
    let onPrimaryAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var statusDotColor: Color {
        if !isConnected {
            return AmberTheme.muted.opacity(0.55)
        }
        return isReachable ? MacDelegationSemanticInk.success : MacDelegationSemanticInk.warning
    }

    private var actionInkColor: Color {
        isDestructiveAction ? MacDelegationSemanticInk.danger : AmberTheme.accent
    }

    private var actionFillColor: Color {
        if isDestructiveAction {
            return MacDelegationSemanticInk.danger.opacity(colorScheme == .dark ? 0.18 : 0.10)
        }
        return AmberTheme.accentTint
    }

    var body: some View {
        AmberFormGroup {
            HStack(spacing: 12) {
                MacGatewayIconPlate(icon: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text(verbatim: statusText)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isBusy {
                    ProgressView()
                        .frame(width: 44, height: 32)
                } else {
                    Button(action: onPrimaryAction) {
                        Text(verbatim: primaryActionTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(actionInkColor)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 32)
                            .background(actionFillColor, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .padding(.top, 8)
    }
}

// MARK: - §1 Plain Error Banner with Retry

@MainActor
struct IOSCrossDeviceErrorBanner: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        AmberFormGroup {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(MacDelegationSemanticInk.warning)
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: onRetry) {
                    Text(verbatim: "重试")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 30)
                        .background(AmberTheme.accentTint, in: Capsule())
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .padding(.top, 10)
    }
}

// MARK: - §1 Unified Collapsible Section Card (Matches Amber Settings)

@MainActor
struct IOSCrossDeviceDisclosureCard<Content: View>: View {
    let title: String
    var badgeText: String? = nil
    @Binding var isExpanded: Bool
    var insetContent: Bool = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        AmberFormGroup {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                    Spacer(minLength: 8)
                    if let badgeText, !badgeText.isEmpty {
                        Text(verbatim: badgeText)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AmberTheme.muted)
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                    .overlay(AmberTheme.borderSoft)
                if insetContent {
                    content()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                } else {
                    content()
                }
            }
        }
        .padding(.top, 12)
    }
}

// MARK: - §1 Online Device List (Expandable per Device with Capability-Gated Actions)

@MainActor
struct IOSCrossDeviceOnlineDevicesSection: View {
    let store: MacGatewayStore
    var platformFilter: String? = nil
    let onPeekScreen: (CrossDeviceListEntry) -> Void
    let onHandoff: (CrossDeviceListEntry) -> Void

    @State private var expandedDeviceIds: Set<String> = []
    @State private var fileTargetDevice: CrossDeviceListEntry?
    @State private var isPickingFile = false
    @State private var isSendingFile = false
    @State private var renameTargetDevice: CrossDeviceListEntry?
    @State private var removalTarget: CrossDeviceListEntry?
    @State private var removalError: String?

    private var devices: [CrossDeviceListEntry] {
        let all = store.pairedDeviceListEntries
        guard let platformFilter else { return all }
        return all.filter { $0.platform.lowercased() == platformFilter.lowercased() }
    }

    var body: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "我的设备")
            AmberFormGroup {
                if devices.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .foregroundStyle(AmberTheme.muted)
                        Text(verbatim: store.hasCloudConnection ? "暂无已配对设备" : "连接 Amber 云端后可查看设备")
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.muted)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                } else {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { MacGatewayRowDivider() }
                        deviceRow(device)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isPickingFile,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            guard let target = fileTargetDevice else { return }
            fileTargetDevice = nil
            if case .success(let urls) = result, let url = urls.first {
                sendPickedFile(url, to: target)
            }
        }
        .onChange(of: store.connection) { _, _ in removalTarget = nil }
        .alert("移除「\(removalTarget?.name ?? "")」？", isPresented: Binding(
            get: { removalTarget != nil }, set: { if !$0 { removalTarget = nil } }
        ), presenting: removalTarget) { target in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                Task {
                    do { try await store.removeDevice(deviceId: target.deviceId) }
                    catch { removalError = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("移除后该设备将断开连接，需要重新扫码配对。")
        }
        .alert("无法移除设备", isPresented: Binding(
            get: { removalError != nil }, set: { if !$0 { removalError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: { Text(verbatim: removalError ?? "") }
        .sheet(item: $renameTargetDevice) { target in
            IOSCrossDeviceRenameSheet(device: target) { newName in
                await store.renameDevice(deviceId: target.deviceId, name: newName)
            }
            .presentationDetents([.height(220)])
            .presentationDragIndicator(.visible)
        }
    }

    private func presenceDotColor(for presence: CrossDeviceListEntry.PresenceState) -> Color {
        switch presence {
        case .online: MacDelegationSemanticInk.success
        case .standby: MacDelegationSemanticInk.warning
        case .offline: AmberTheme.muted.opacity(0.45)
        }
    }

    private func presenceTextColor(for presence: CrossDeviceListEntry.PresenceState) -> Color {
        switch presence {
        case .online: MacDelegationSemanticInk.success
        case .standby: MacDelegationSemanticInk.warning
        case .offline: AmberTheme.muted
        }
    }

    @ViewBuilder
    private func deviceRow(_ device: CrossDeviceListEntry) -> some View {
        let isExpanded = expandedDeviceIds.contains(device.id)
        let presence = device.presenceState
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if isExpanded {
                            expandedDeviceIds.remove(device.id)
                        } else {
                            expandedDeviceIds.insert(device.id)
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        MacGatewayIconPlate(icon: device.platformSymbolName)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: device.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(presenceDotColor(for: presence))
                                    .frame(width: 6, height: 6)
                                Text(verbatim: device.statusDisplayText)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(presenceTextColor(for: presence))
                                Text(verbatim: "·")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                Text(verbatim: CrossDeviceCapabilityDisplay.relativeActiveText(epochMs: device.lastActiveAt))
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AmberTheme.muted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if store.removingDeviceIds.contains(device.deviceId) {
                    ProgressView().frame(width: 44, height: 44)
                } else if store.hasCloudConnection {
                    Menu { deviceMenu(device) } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(AmberTheme.muted)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("设备操作")
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: "状态：\(device.statusDisplayText)")
                        .font(.caption)
                        .foregroundStyle(presence == .offline ? AmberTheme.muted : presenceTextColor(for: presence))
                    let capabilityLabels = CrossDeviceCapabilityDisplay.deduplicatedHumanLabels(for: device.capabilities)
                    if !capabilityLabels.isEmpty {
                        Text(verbatim: "支持能力：\(capabilityLabels.joined(separator: "、"))")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    let showScreen = (device.online || device.isDirectConnected)
                        && device.supportsScreenSnapshot
                        && (device.isDirectConnected || store.cloudFeatureAvailability.screenPeekSupported)
                    let showFile = device.isDirectConnected
                        || (device.online && store.cloudFeatureAvailability.relaySupported)
                    let showRename = store.hasCloudConnection
                    let showHandoff = store.cloudFeatureAvailability.handoffSupported

                    if showScreen || showFile || showRename || showHandoff {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                deviceActionButtons(
                                    device: device,
                                    showScreen: showScreen,
                                    showFile: showFile,
                                    showRename: showRename,
                                    showHandoff: showHandoff
                                )
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                deviceActionButtons(
                                    device: device,
                                    showScreen: showScreen,
                                    showFile: showFile,
                                    showRename: showRename,
                                    showHandoff: showHandoff
                                )
                            }
                        }
                    }
                }
                .padding(.leading, 40)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .disabled(store.removingDeviceIds.contains(device.deviceId))
        .contextMenu { deviceMenu(device) }
    }

    @ViewBuilder
    private func deviceMenu(_ device: CrossDeviceListEntry) -> some View {
        if store.hasCloudConnection {
            Button { renameTargetDevice = device } label: {
                Label("重命名设备", systemImage: "pencil")
            }
            if store.canRemoveDevice(device.deviceId) {
                Button(role: .destructive) { removalTarget = device } label: {
                    Label("移除设备", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func deviceActionButtons(
        device: CrossDeviceListEntry,
        showScreen: Bool,
        showFile: Bool,
        showRename: Bool,
        showHandoff: Bool
    ) -> some View {
        if showScreen {
            Button { onPeekScreen(device) } label: {
                Text(verbatim: "看屏幕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(AmberTheme.surface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
        }
        if showFile {
            Button {
                fileTargetDevice = device
                isPickingFile = true
            } label: {
                Text(verbatim: "发文件")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(AmberTheme.surface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(isSendingFile)
        }
        if showRename {
            Button {
                renameTargetDevice = device
            } label: {
                Text(verbatim: "重命名")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(AmberTheme.surface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
        }
        if showHandoff {
            Button { onHandoff(device) } label: {
                Text(verbatim: "接力到这台")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.accentInk)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(AmberTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func sendPickedFile(_ url: URL, to device: CrossDeviceListEntry) {
        isSendingFile = true
        Task {
            defer { isSendingFile = false }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            guard fileSize > 0 else {
                store.notice = MacGatewayStore.Notice(text: "无法读取所选文件，请重试", isError: true)
                return
            }
            guard store.client != nil || device.isDirectConnected else {
                store.notice = MacGatewayStore.Notice(text: "请先连接 Amber 云端后再发送文件", isError: true)
                return
            }
            let mime = UTType(filenameExtension: url.pathExtension.lowercased())?.preferredMIMEType ?? "application/octet-stream"
            do {
                let outcome = try await store.sendFileWithLanFallback(
                    deviceId: device.deviceId,
                    fileURL: url,
                    filename: url.lastPathComponent,
                    mimeType: mime
                )
                let saved: String?
                if fileSize <= Int64(MacGatewayClient.relayMaxDecodedBytes), let data = try? Data(contentsOf: url) {
                    let path = MacGatewayStore.persistCrossDeviceMedia(data: data, mimeType: mime, preferredName: url.lastPathComponent)
                    saved = path.isEmpty ? nil : path
                } else {
                    saved = nil
                }
                let cardIdSuffix = outcome.relayId ?? outcome.ticketId ?? UUID().uuidString.lowercased()
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: "file:out:\(cardIdSuffix)",
                    sourceDeviceId: device.deviceId,
                    sourceDeviceName: device.name,
                    title: url.lastPathComponent,
                    status: .done,
                    createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                    payload: CrossDeviceCardPayload(
                        name: url.lastPathComponent,
                        mimeType: mime,
                        sizeBytes: outcome.byteSize,
                        relayId: outcome.relayId,
                        localPath: saved
                    )
                )
                _ = await store.activeCrossDeviceCardInserter?(card, nil)
                let suffix = outcome.usedLanAccel ? "（局域网加速）" : ""
                store.notice = MacGatewayStore.Notice(text: "已发送「\(url.lastPathComponent)」到 \(device.name)\(suffix)", isError: false)
            } catch MacGatewayError.notFound {
                store.cloudFeatureAvailability.relaySupported = false
            } catch let lanError as CrossDeviceLanAccelError {
                store.notice = MacGatewayStore.Notice(text: lanError.localizedDescription, isError: true)
            } catch {
                store.notice = MacGatewayStore.Notice(text: "发送文件失败，请重试", isError: true)
            }
        }
    }
}

@MainActor
private struct IOSCrossDeviceRenameSheet: View {
    @Environment(\.dismiss) private var dismiss

    let device: CrossDeviceListEntry
    let onSave: (String) async -> MacGatewayStore.DeviceRenameResult

    @State private var draft: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFieldFocused: Bool

    init(
        device: CrossDeviceListEntry,
        onSave: @escaping (String) async -> MacGatewayStore.DeviceRenameResult
    ) {
        self.device = device
        self.onSave = onSave
        let initial = String(device.name.prefix(MacGatewayClient.maxDeviceNameLength))
        self._draft = State(initialValue: initial)
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !isSaving && !trimmedDraft.isEmpty && trimmedDraft.count <= MacGatewayClient.maxDeviceNameLength
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextField("输入设备名称", text: $draft)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
                    .focused($isFieldFocused)
                    .disabled(isSaving)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(AmberTheme.borderSoft)
                    )
                    .onSubmit { submit() }
                    .onChange(of: draft) { _, next in
                        if next.count > MacGatewayClient.maxDeviceNameLength {
                            draft = String(next.prefix(MacGatewayClient.maxDeviceNameLength))
                        }
                        if errorMessage != nil {
                            errorMessage = nil
                        }
                    }

                HStack(alignment: .top, spacing: 8) {
                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.caption)
                            .foregroundStyle(MacDelegationSemanticInk.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: "\(draft.count)/\(MacGatewayClient.maxDeviceNameLength)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle("重命名设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("保存") { submit() }
                            .disabled(!canSave)
                    }
                }
            }
            .onAppear {
                isFieldFocused = true
            }
        }
        .interactiveDismissDisabled(isSaving)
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

// MARK: - §1 Recent Cross-Device Activity (Collapsed by Default, Max 5)

@MainActor
struct IOSCrossDeviceRecentActivitySection: View {
    let activities: [CrossDeviceRecentActivityItem]
    @State private var isExpanded = false

    var body: some View {
        IOSCrossDeviceDisclosureCard(
            title: "最近跨设备活动",
            badgeText: activities.isEmpty ? nil : "\(min(activities.count, 5))",
            isExpanded: $isExpanded,
            insetContent: true
        ) {
            if activities.isEmpty {
                Text(verbatim: "暂无最近跨设备活动")
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activities.prefix(5).enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider()
                                .overlay(AmberTheme.borderSoft)
                                .padding(.leading, 34)
                        }
                        HStack(spacing: 10) {
                            Image(systemName: item.symbolName)
                                .font(.subheadline)
                                .foregroundStyle(AmberTheme.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(1)
                                if !item.detail.isEmpty {
                                    Text(verbatim: item.detail)
                                        .font(.caption)
                                        .foregroundStyle(AmberTheme.muted)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: item.statusLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AmberTheme.muted)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
        }
    }
}

// MARK: - §1 Local Tab ("本机") — Unified Permission Card with On-the-Spot System Authorization

@MainActor
struct IOSLocalDevicePermissionsTabView: View {
    let store: MacGatewayStore
    @State private var permissionAlertMessage: String?

    private var localRowDivider: some View {
        Divider()
            .overlay(AmberTheme.borderSoft)
            .padding(.leading, 16)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                AmberSectionLabel(text: "允许其他设备调用这台设备的能力")
                AmberFormGroup {
                    permissionToggle(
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
                    localRowDivider
                    permissionToggle(
                        title: "小应用数据",
                        subtitle: "允许已配对设备按需查询和更新数据",
                        isOn: Binding(get: { store.deviceToolConsent.miniApps }, set: { store.deviceToolConsent.miniApps = $0 })
                    )
                    localRowDivider
                    permissionToggle(
                        title: "命名积木",
                        subtitle: "仅运行单独允许跨端调用的积木",
                        isOn: Binding(get: { store.deviceToolConsent.blocks }, set: { store.deviceToolConsent.blocks = $0 })
                    )
                    localRowDivider
                    permissionToggle(
                        title: "剪贴板",
                        subtitle: "仅在应用处于前台时响应剪贴板读取或写入",
                        isOn: Binding(
                            get: { store.deviceToolConsent.clipboard },
                            set: { store.deviceToolConsent.clipboard = $0 }
                        )
                    )
                    localRowDivider
                    permissionToggle(
                        title: "相册预览",
                        subtitle: "允许按需查找并预览照片",
                        isOn: Binding(
                            get: { store.deviceToolConsent.mediaBridge },
                            set: { enabled in handlePhotosToggle(enabled) }
                        )
                    )
                    localRowDivider
                    permissionToggle(
                        title: "日历",
                        subtitle: "允许按需读取日程并共享近期日程摘要",
                        isOn: Binding(
                            get: { store.deviceToolConsent.calendar || store.shareCalendarUpcomingEnabled },
                            set: { enabled in handleCalendarToggle(enabled) }
                        )
                    )
                    localRowDivider
                    permissionToggle(
                        title: "提醒事项",
                        subtitle: "允许按需读取提醒并共享待办摘要",
                        isOn: Binding(
                            get: { store.deviceToolConsent.reminders || store.shareRemindersDueEnabled },
                            set: { enabled in handleRemindersToggle(enabled) }
                        )
                    )
                    localRowDivider
                    permissionToggle(
                        title: "屏幕画面",
                        subtitle: "允许其他设备在应用处于前台时查看当前画面",
                        isOn: Binding(
                            get: { store.deviceToolConsent.screenSnapshot },
                            set: { store.deviceToolConsent.screenSnapshot = $0 }
                        )
                    )
                    localRowDivider
                    permissionToggle(
                        title: "近期工作区文件目录",
                        subtitle: "允许共享最近产出的文件标题与简短摘要",
                        isOn: Binding(
                            get: { store.shareWorkspaceArtifactsEnabled },
                            set: { store.setShareWorkspaceArtifacts($0) }
                        )
                    )
                }

                if let permissionAlertMessage {
                    AmberFormGroup {
                        HStack(spacing: 10) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(MacDelegationSemanticInk.warning)
                            Text(verbatim: permissionAlertMessage)
                                .font(.footnote)
                                .foregroundStyle(AmberTheme.foreground)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .padding(.top, 12)
                }

                Text(verbatim: "所有能力默认关闭。打开需要系统授权的项目时会立即向系统申请权限；若未授予权限，开关会自动退回关闭。")
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }
            .padding(.bottom, 36)
        }
        .scrollIndicators(.hidden)
    }

    private func permissionToggle(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)
                Text(verbatim: subtitle)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(AmberTheme.accent)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func handlePhotosToggle(_ enabled: Bool) {
        permissionAlertMessage = nil
        guard enabled else {
            store.deviceToolConsent.mediaBridge = false
            return
        }
        Task { @MainActor in
            let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            let granted: Bool
            if current == .authorized || current == .limited {
                granted = true
            } else if current == .notDetermined {
                let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                granted = (status == .authorized || status == .limited)
            } else {
                granted = false
            }
            if granted {
                store.deviceToolConsent.mediaBridge = true
            } else {
                store.deviceToolConsent.mediaBridge = false
                permissionAlertMessage = "未获得系统相册权限，开关已关闭。请前往「系统设置 › Amber」开启相册访问后再试。"
            }
        }
    }

    private func handleCalendarToggle(_ enabled: Bool) {
        permissionAlertMessage = nil
        guard enabled else {
            store.deviceToolConsent.calendar = false
            store.setShareCalendarUpcoming(false)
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
                store.setShareCalendarUpcoming(true)
            } else {
                store.deviceToolConsent.calendar = false
                store.setShareCalendarUpcoming(false)
                permissionAlertMessage = "未获得系统日历权限，开关已关闭。请前往「系统设置 › Amber」开启日历访问后再试。"
            }
        }
    }

    private func handleRemindersToggle(_ enabled: Bool) {
        permissionAlertMessage = nil
        guard enabled else {
            store.deviceToolConsent.reminders = false
            store.setShareRemindersDue(false)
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
                store.setShareRemindersDue(true)
            } else {
                store.deviceToolConsent.reminders = false
                store.setShareRemindersDue(false)
                permissionAlertMessage = "未获得系统提醒事项权限，开关已关闭。请前往「系统设置 › Amber」开启提醒事项访问后再试。"
            }
        }
    }
}

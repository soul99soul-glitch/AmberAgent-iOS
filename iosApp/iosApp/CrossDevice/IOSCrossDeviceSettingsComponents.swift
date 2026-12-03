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
                            .fill(isConnected ? (isReachable ? Color.green : Color.orange) : AmberTheme.muted.opacity(0.5))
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
                            .foregroundStyle(isDestructiveAction ? Color.red : AmberTheme.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                (isDestructiveAction ? Color.red : AmberTheme.accent).opacity(0.12),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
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
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试", action: onRetry)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .padding(.top, 10)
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

    private var devices: [CrossDeviceListEntry] {
        let all = store.pairedDeviceListEntries
        guard let platformFilter else { return all }
        return all.filter { $0.platform.lowercased() == platformFilter.lowercased() }
    }

    var body: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "在线设备")
            AmberFormGroup {
                if devices.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .foregroundStyle(AmberTheme.muted)
                        Text(verbatim: store.hasCloudConnection ? "暂无其他已配对设备在线" : "连接 Amber 云端后可查看所有在线设备")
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
    }

    @ViewBuilder
    private func deviceRow(_ device: CrossDeviceListEntry) -> some View {
        let isExpanded = expandedDeviceIds.contains(device.id)
        VStack(alignment: .leading, spacing: 10) {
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
                                .fill(device.online ? Color.green : AmberTheme.muted.opacity(0.45))
                                .frame(width: 6, height: 6)
                            Text(verbatim: device.online ? "在线" : "离线")
                                .font(.caption)
                                .foregroundStyle(device.online ? Color.green : AmberTheme.muted)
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
            }
            .buttonStyle(.plain)

            if isExpanded {
                let capabilityLabels = CrossDeviceCapabilityDisplay.deduplicatedHumanLabels(for: device.capabilities)
                if !capabilityLabels.isEmpty {
                    Text(verbatim: "支持能力：\(capabilityLabels.joined(separator: "、"))")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let showScreen = device.online
                    && device.supportsScreenSnapshot
                    && store.cloudFeatureAvailability.screenPeekSupported
                let showFile = device.online && store.cloudFeatureAvailability.relaySupported
                let showHandoff = store.cloudFeatureAvailability.handoffSupported

                if showScreen || showFile || showHandoff {
                    HStack(spacing: 8) {
                        if showScreen {
                            Button("看屏幕") { onPeekScreen(device) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        if showFile {
                            Button("发文件") {
                                fileTargetDevice = device
                                isPickingFile = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isSendingFile)
                        }
                        if showHandoff {
                            Button("接力到这台") { onHandoff(device) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func sendPickedFile(_ url: URL, to device: CrossDeviceListEntry) {
        isSendingFile = true
        Task {
            defer { isSendingFile = false }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                store.notice = MacGatewayStore.Notice(text: "无法读取所选文件，请重试", isError: true)
                return
            }
            guard data.count <= MacGatewayClient.relayMaxDecodedBytes else {
                store.notice = MacGatewayStore.Notice(text: "文件超过 8 MB 限制，暂不支持发送", isError: true)
                return
            }
            guard let client = store.client else {
                store.notice = MacGatewayStore.Notice(text: "请先连接 Amber 云端后再发送文件", isError: true)
                return
            }
            let mime = UTType(filenameExtension: url.pathExtension.lowercased())?.preferredMIMEType ?? "application/octet-stream"
            let kind = mime.hasPrefix("image/") ? "image" : "file"
            do {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: device.deviceId,
                        mimeType: mime,
                        filename: url.lastPathComponent,
                        dataBase64: data.base64EncodedString(),
                        ttlSeconds: 900
                    )
                )
                let saved = MacGatewayStore.persistCrossDeviceMedia(data: data, mimeType: mime, preferredName: url.lastPathComponent)
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: "file:out:\(meta.id)",
                    sourceDeviceId: device.deviceId,
                    sourceDeviceName: device.name,
                    title: url.lastPathComponent,
                    status: .done,
                    createdAt: meta.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        name: url.lastPathComponent,
                        mimeType: mime,
                        sizeBytes: Int64(data.count),
                        relayId: meta.id,
                        localPath: saved
                    )
                )
                _ = await store.activeCrossDeviceCardInserter?(card, nil)
                store.notice = MacGatewayStore.Notice(text: "已发送「\(url.lastPathComponent)」到 \(device.name)", isError: false)
            } catch MacGatewayError.notFound {
                store.cloudFeatureAvailability.relaySupported = false
            } catch {
                store.notice = MacGatewayStore.Notice(text: "发送文件失败，请重试", isError: true)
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
        AmberFormGroup {
            DisclosureGroup(isExpanded: $isExpanded) {
                if activities.isEmpty {
                    Text(verbatim: "暂无最近跨设备活动")
                        .font(.footnote)
                        .foregroundStyle(AmberTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(activities.prefix(5).enumerated()), id: \.element.id) { index, item in
                            if index > 0 { MacGatewayRowDivider() }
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
                                    .font(.caption2)
                                    .foregroundStyle(AmberTheme.muted)
                            }
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.top, 4)
                }
            } label: {
                HStack {
                    Text(verbatim: "最近跨设备活动")
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                    Spacer()
                    if !activities.isEmpty {
                        Text(verbatim: "\(min(activities.count, 5))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .padding(.top, 16)
    }
}

// MARK: - §1 Local Tab ("本机") — Unified Permission Card with On-the-Spot System Authorization

@MainActor
struct IOSLocalDevicePermissionsTabView: View {
    let store: MacGatewayStore
    @State private var permissionAlertMessage: String?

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
                    MacGatewayRowDivider()
                    permissionToggle(
                        title: "剪贴板",
                        subtitle: "仅在应用处于前台时响应剪贴板读取或写入",
                        isOn: Binding(
                            get: { store.deviceToolConsent.clipboard },
                            set: { store.deviceToolConsent.clipboard = $0 }
                        )
                    )
                    MacGatewayRowDivider()
                    permissionToggle(
                        title: "相册预览",
                        subtitle: "允许按需查找并预览照片",
                        isOn: Binding(
                            get: { store.deviceToolConsent.mediaBridge },
                            set: { enabled in handlePhotosToggle(enabled) }
                        )
                    )
                    MacGatewayRowDivider()
                    permissionToggle(
                        title: "日历",
                        subtitle: "允许按需读取日程并共享近期日程摘要",
                        isOn: Binding(
                            get: { store.deviceToolConsent.calendar || store.shareCalendarUpcomingEnabled },
                            set: { enabled in handleCalendarToggle(enabled) }
                        )
                    )
                    MacGatewayRowDivider()
                    permissionToggle(
                        title: "提醒事项",
                        subtitle: "允许按需读取提醒并共享待办摘要",
                        isOn: Binding(
                            get: { store.deviceToolConsent.reminders || store.shareRemindersDueEnabled },
                            set: { enabled in handleRemindersToggle(enabled) }
                        )
                    )
                    MacGatewayRowDivider()
                    permissionToggle(
                        title: "屏幕画面",
                        subtitle: "允许其他设备在应用处于前台时查看当前画面",
                        isOn: Binding(
                            get: { store.deviceToolConsent.screenSnapshot },
                            set: { store.deviceToolConsent.screenSnapshot = $0 }
                        )
                    )
                    MacGatewayRowDivider()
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
                            Image(systemName: "lock.shield")
                                .foregroundStyle(.orange)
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
            }
        }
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

import SwiftUI
import UniformTypeIdentifiers

struct ToolPermissionsView: View {

    @Bindable var permissionStore: IOSPermissionStore
    @Bindable var documentStore: DocumentAccessStore
    @Bindable var systemPermissionCoordinator: IOSSystemPermissionCoordinator
    let localToolExecutor: IOSLocalToolExecutor

    @Environment(RouterPath.self) private var router: RouterPath?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var isImportingFile = false
    @State private var requestingCapabilityId: String?

    private let capabilities = IOSCapabilityRegistry.capabilities

    private var permissionSections: [PermissionRequestSection] {
        [
            PermissionRequestSection(
                title: "常用权限",
                items: [
                    selectedFileItem,
                    capabilityItem(
                        id: "ios.photos.library_read",
                        title: IOSAppLocalization.string("照片", defaultValue: "照片"),
                        subtitle: IOSAppLocalization.string(
                            "申请访问照片和视频图库，也可以只允许部分照片",
                            defaultValue: "申请访问照片和视频图库，也可以只允许部分照片"
                        ),
                        systemImage: "photo.on.rectangle",
                        color: AmberTheme.accentAmber
                    ),
                    capabilityItem(
                        id: "ios.camera.capture",
                        title: IOSAppLocalization.string("相机", defaultValue: "相机"),
                        subtitle: IOSAppLocalization.string(
                            "用于拍照、摄像、扫描或视觉输入",
                            defaultValue: "用于拍照、摄像、扫描或视觉输入"
                        ),
                        systemImage: "camera",
                        color: AmberTheme.accent
                    ),
                    capabilityItem(
                        id: "ios.microphone.record",
                        title: IOSAppLocalization.string("麦克风", defaultValue: "麦克风"),
                        subtitle: IOSAppLocalization.string(
                            "用于录音、语音输入或音视频采集",
                            defaultValue: "用于录音、语音输入或音视频采集"
                        ),
                        systemImage: "mic",
                        color: AmberTheme.accentRed
                    ),
                    capabilityItem(
                        id: "ios.location.when_in_use",
                        title: IOSAppLocalization.string("定位", defaultValue: "定位"),
                        subtitle: IOSAppLocalization.string(
                            "仅在使用 Amber 时读取当前位置",
                            defaultValue: "仅在使用 Amber 时读取当前位置"
                        ),
                        systemImage: "location",
                        color: AmberTheme.accentGreen
                    ),
                    capabilityItem(
                        id: "ios.notifications.alerts",
                        title: IOSAppLocalization.string("通知", defaultValue: "通知"),
                        subtitle: IOSAppLocalization.string(
                            "允许 Amber 发送提醒、声音和角标",
                            defaultValue: "允许 Amber 发送提醒、声音和角标"
                        ),
                        systemImage: "bell",
                        color: AmberTheme.accentIndigo
                    )
                ].compactMap { $0 }
            ),
            PermissionRequestSection(
                title: "个人数据",
                items: [
                    capabilityItem(
                        id: "ios.health.read",
                        title: IOSAppLocalization.string("健康", defaultValue: "健康"),
                        subtitle: IOSAppLocalization.string(
                            "读取步数、活动能量、锻炼时长、睡眠与体能训练",
                            defaultValue: "读取步数、活动能量、锻炼时长、睡眠与体能训练"
                        ),
                        systemImage: "heart.fill",
                        color: Color(red: 0.96, green: 0.25, blue: 0.37)
                    ),
                    capabilityItem(
                        id: "ios.contacts.full",
                        title: IOSAppLocalization.string("通讯录", defaultValue: "通讯录"),
                        subtitle: IOSAppLocalization.string(
                            "查找并联系你认识的人",
                            defaultValue: "查找并联系你认识的人"
                        ),
                        systemImage: "person.crop.circle.badge.checkmark",
                        color: AmberTheme.accentCyan
                    ),
                    capabilityItem(
                        id: "ios.calendar.full",
                        title: IOSAppLocalization.string("日历", defaultValue: "日历"),
                        subtitle: IOSAppLocalization.string(
                            "查看日程并添加或修改活动",
                            defaultValue: "查看日程并添加或修改活动"
                        ),
                        systemImage: "calendar",
                        color: AmberTheme.accentAmber
                    ),
                    capabilityItem(
                        id: "ios.reminders.full",
                        title: IOSAppLocalization.string("提醒事项", defaultValue: "提醒事项"),
                        subtitle: IOSAppLocalization.string(
                            "查看、创建和完成提醒事项",
                            defaultValue: "查看、创建和完成提醒事项"
                        ),
                        systemImage: "checklist",
                        color: AmberTheme.accentGreen
                    ),
                    capabilityItem(
                        id: "ios.alarmkit.alarms",
                        title: IOSAppLocalization.string("闹钟", defaultValue: "闹钟"),
                        subtitle: IOSAppLocalization.string(
                            "设置闹钟和倒计时提醒",
                            defaultValue: "设置闹钟和倒计时提醒"
                        ),
                        systemImage: "alarm.fill",
                        color: Color(red: 0.95, green: 0.56, blue: 0.14)
                    ),
                    capabilityItem(
                        id: "ios.motion.fitness",
                        title: IOSAppLocalization.string("运动与健身", defaultValue: "运动与健身"),
                        subtitle: IOSAppLocalization.string(
                            "读取日常活动与步数状态",
                            defaultValue: "读取日常活动与步数状态"
                        ),
                        systemImage: "figure.walk",
                        color: AmberTheme.accentGreen
                    ),
                    capabilityItem(
                        id: "ios.speech.recognition",
                        title: IOSAppLocalization.string("语音识别", defaultValue: "语音识别"),
                        subtitle: IOSAppLocalization.string(
                            "将你的语音转换成文字",
                            defaultValue: "将你的语音转换成文字"
                        ),
                        systemImage: "waveform",
                        color: AmberTheme.accent
                    ),
                    capabilityItem(
                        id: "ios.authentication.face_id",
                        title: IOSAppLocalization.string("面容 ID", defaultValue: "面容 ID"),
                        subtitle: IOSAppLocalization.string(
                            "用系统生物识别验证本机身份",
                            defaultValue: "用系统生物识别验证本机身份"
                        ),
                        systemImage: "faceid",
                        color: AmberTheme.accentIndigo
                    )
                ].compactMap { $0 }
            ),
            PermissionRequestSection(
                title: "设备与网络",
                items: [
                    capabilityItem(
                        id: "ios.bluetooth.ble",
                        title: IOSAppLocalization.string("蓝牙", defaultValue: "蓝牙"),
                        subtitle: IOSAppLocalization.string(
                            "发现并连接附近的蓝牙设备",
                            defaultValue: "发现并连接附近的蓝牙设备"
                        ),
                        systemImage: "dot.radiowaves.left.and.right",
                        color: AmberTheme.accentCyan
                    ),
                    capabilityItem(
                        id: "ios.network.local",
                        title: IOSAppLocalization.string("本地网络", defaultValue: "本地网络"),
                        subtitle: IOSAppLocalization.string(
                            "连接同一局域网内的电脑或设备",
                            defaultValue: "连接同一局域网内的电脑或设备"
                        ),
                        systemImage: "network",
                        color: AmberTheme.accentGreen
                    ),
                    capabilityItem(
                        id: "ios.webmount.browser",
                        title: IOSAppLocalization.string("已挂载网站", defaultValue: "已挂载网站"),
                        subtitle: IOSAppLocalization.string(
                            "让 Amber 浏览或操作你挂载的常用网站",
                            defaultValue: "让 Amber 浏览或操作你挂载的常用网站"
                        ),
                        systemImage: "globe",
                        color: AmberTheme.accentIndigo
                    )
                ].compactMap { $0 }
            )
        ]
    }

    private var selectedFileItem: PermissionRequestItem {
        PermissionRequestItem(
            id: "selected-file",
            title: IOSAppLocalization.string("文件", defaultValue: "文件"),
            subtitle: selectedFileSubtitle,
            systemImage: "doc",
            color: AmberTheme.accent,
            target: .selectedFile
        )
    }

    private var selectedFileSubtitle: String {
        if let error = documentStore.errorMessage {
            return error
        }
        if let grant = documentStore.grantSummary {
            return IOSAppLocalization.formatted(
                "已选择 %@",
                defaultValue: "已选择 %@",
                arguments: [grant.fileName]
            )
        }
        return IOSAppLocalization.string(
            "打开系统文件选择器，只允许读取你选中的单个文件",
            defaultValue: "打开系统文件选择器，只允许读取你选中的单个文件"
        )
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    header
                    intro
                    permissionList
                    footerNote
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            refreshSystemPermissions()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshSystemPermissions()
        }
        .fileImporter(
            isPresented: $isImportingFile,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                documentStore.registerPickedFile(url)
            case .failure(let error):
                documentStore.recordSelectionError(
                    IOSAppLocalization.formatted(
                        "文件选择失败：%@",
                        defaultValue: "文件选择失败：%@",
                        arguments: [error.localizedDescription]
                    )
                )
            }
        }
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(
                systemImage: "chevron.left",
                accessibilityLabel: IOSAppLocalization.string("返回", defaultValue: "返回"),
                size: 44,
                symbolSize: 20
            ) {
                dismiss()
            }

            Spacer()

            Text("权限与能力")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            Spacer()

            Color.clear
                .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 22)
    }

    private var intro: some View {
        Text("点击一项来申请系统权限或打开系统选择器。Amber 只能通过这些入口访问数据，不能绕过 iOS 授权。")
            .font(.footnote)
            .foregroundStyle(AmberTheme.muted)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
    }

    private var permissionList: some View {
        VStack(spacing: 0) {
            ForEach(permissionSections) { section in
                AmberSectionLabel(
                    verbatim: IOSAppLocalization.string(section.title, defaultValue: section.title)
                )
                AmberFormGroup {
                    ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                        PermissionRequestRow(
                            item: item,
                            status: status(for: item),
                            isBusy: isBusy(item),
                            action: { handleTap(item) }
                        )

                        if index < section.items.count - 1 {
                            Divider()
                                .overlay(AmberTheme.borderSoft)
                                .padding(.leading, 58)
                        }
                    }
                }
            }
        }
    }

    private var footerNote: some View {
        Text("权限被拒绝后，点对应项目可前往系统设置。高风险工具默认单独确认；开启高风险自动批准后将直接执行。")
            .font(.caption)
            .foregroundStyle(AmberTheme.muted2)
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 16)
    }

    private func capabilityItem(
        id: String,
        title: String,
        subtitle: String,
        systemImage: String,
        color: Color
    ) -> PermissionRequestItem? {
        guard let capability = capabilities.first(where: { $0.id == id }) else {
            return nil
        }
        return PermissionRequestItem(
            id: id,
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            color: color,
            target: .capability(capability)
        )
    }

    private func status(for item: PermissionRequestItem) -> PermissionRequestStatus {
        switch item.target {
        case .selectedFile:
            guard let grant = documentStore.grantSummary else {
                return .init(
                    text: IOSAppLocalization.string("未选择", defaultValue: "未选择"),
                    tone: .ready
                )
            }
            if grant.usedCount >= grant.maxUses {
                return .init(
                    text: IOSAppLocalization.string("已使用", defaultValue: "已使用"),
                    tone: .neutral
                )
            }
            if grant.isExpired() {
                return .init(
                    text: IOSAppLocalization.string("已过期", defaultValue: "已过期"),
                    tone: .warning
                )
            }
            return .init(
                text: IOSAppLocalization.string("已选择", defaultValue: "已选择"),
                tone: .allowed
            )

        case .capability(let capability):
            if capability.id == "ios.webmount.browser" {
                return .init(text: "管理", tone: .ready)
            }
            if requestingCapabilityId == capability.id {
                return .init(
                    text: IOSAppLocalization.string("申请中", defaultValue: "申请中"),
                    tone: .working
                )
            }
            let result = systemPermissionCoordinator.cachedStatus(for: capability)
            if capability.id == "ios.network.local", result.status == .unknown {
                return .init(text: "重试", tone: .ready)
            }
            switch result.status {
            case .authorizationRequested:
                return .init(text: "查看", tone: .ready)
            case .authorized:
                return .init(
                    text: IOSAppLocalization.string("已允许", defaultValue: "已允许"),
                    tone: .allowed
                )
            case .limited:
                return .init(
                    text: IOSAppLocalization.string("部分允许", defaultValue: "部分允许"),
                    tone: .warning
                )
            case .denied:
                return .init(
                    text: IOSAppLocalization.string("去开启", defaultValue: "去开启"),
                    tone: .denied
                )
            case .restricted:
                return .init(
                    text: IOSAppLocalization.string("受限制", defaultValue: "受限制"),
                    tone: .denied
                )
            case .notDetermined:
                return .init(
                    text: IOSAppLocalization.string("允许", defaultValue: "允许"),
                    tone: .ready
                )
            case .unknown:
                return .init(text: unknownStatusText(for: capability), tone: .ready)
            case .requiresSystemSettings:
                return .init(
                    text: IOSAppLocalization.string("去开启", defaultValue: "去开启"),
                    tone: .warning
                )
            case .requiresEntitlement, .requiresExtensionTarget, .missingUsageDescription, .unavailableOnDevice:
                return .init(
                    text: IOSAppLocalization.string("不可用", defaultValue: "不可用"),
                    tone: .neutral
                )
            }
        }
    }

    private func unknownStatusText(for capability: IOSPlatformCapability) -> String {
        switch capability.requestKind {
        case .picker:
            IOSAppLocalization.string("选择", defaultValue: "选择")
        case .foregroundSystemUI:
            IOSAppLocalization.string("打开", defaultValue: "打开")
        case .authenticationOperation:
            IOSAppLocalization.string("验证", defaultValue: "验证")
        default:
            IOSAppLocalization.string("允许", defaultValue: "允许")
        }
    }

    private func isBusy(_ item: PermissionRequestItem) -> Bool {
        guard case .capability(let capability) = item.target else {
            return false
        }
        return requestingCapabilityId == capability.id
    }

    private func handleTap(_ item: PermissionRequestItem) {
        switch item.target {
        case .selectedFile:
            isImportingFile = true

        case .capability(let capability):
            if capability.id == "ios.webmount.browser" {
                router?.navigate(to: .webMount)
                return
            }
            let result = systemPermissionCoordinator.cachedStatus(for: capability)
            if capability.id == "ios.health.read", result.status == .authorizationRequested {
                router?.navigate(to: .healthSummary)
                return
            }
            if capability.canOpenSettings,
               (result.status == .requiresSystemSettings ||
                (capability.id == "ios.network.local" && result.status == .authorized) ||
                (capability.requestKind == .directSystemPrompt && result.status == .denied)) {
                systemPermissionCoordinator.openAppSettings()
            } else if IOSSystemPermissionCoordinator.canRequestInApp(for: capability, systemStatus: result.status) {
                requestSystemPermission(capability)
            } else {
                refreshSystemPermission(capability)
            }
        }
    }

    private func refreshSystemPermissions() {
        guard requestingCapabilityId == nil else { return }
        let capabilitiesToRefresh = permissionSections
            .flatMap(\.items)
            .compactMap { item -> IOSPlatformCapability? in
                guard case .capability(let capability) = item.target,
                      capability.requestKind == .directSystemPrompt else {
                    return nil
                }
                return capability
            }

        Task {
            for capability in capabilitiesToRefresh {
                _ = await systemPermissionCoordinator.refreshStatus(for: capability)
            }
        }
    }

    private func requestSystemPermission(_ capability: IOSPlatformCapability) {
        guard requestingCapabilityId == nil else { return }
        requestingCapabilityId = capability.id
        Task {
            _ = await systemPermissionCoordinator.request(capability)
            requestingCapabilityId = nil
        }
    }

    private func refreshSystemPermission(_ capability: IOSPlatformCapability) {
        guard requestingCapabilityId == nil else { return }
        requestingCapabilityId = capability.id
        Task {
            _ = await systemPermissionCoordinator.refreshStatus(for: capability)
            requestingCapabilityId = nil
        }
    }
}

private struct PermissionRequestSection: Identifiable {
    let title: String
    let items: [PermissionRequestItem]

    var id: String { title }
}

private struct PermissionRequestItem: Identifiable {
    enum Target {
        case selectedFile
        case capability(IOSPlatformCapability)
    }

    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let color: Color
    let target: Target
}

private struct PermissionRequestStatus {
    enum Tone {
        case ready
        case allowed
        case warning
        case denied
        case neutral
        case working

        var color: Color {
            switch self {
            case .ready: AmberTheme.accent
            case .allowed: AmberTheme.accentGreen
            case .warning: AmberTheme.accentAmber
            case .denied: AmberTheme.accentRed
            case .neutral: AmberTheme.muted
            case .working: AmberTheme.accentCyan
            }
        }
    }

    let text: String
    let tone: Tone
}

private struct PermissionRequestRow: View {
    let item: PermissionRequestItem
    let status: PermissionRequestStatus
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(item.color)
                    .frame(width: 32, height: 32)
                    .background(item.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title)
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)

                    Text(verbatim: item.subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(verbatim: status.text)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(status.tone == .allowed ? AmberTheme.foreground2 : status.tone.color)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            status.tone == .allowed ? AmberTheme.surface2 : status.tone.color.opacity(0.14),
                            in: Capsule()
                        )
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 60)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title)，\(status.text)")
    }
}

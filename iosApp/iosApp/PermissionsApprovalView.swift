import SwiftUI
import UniformTypeIdentifiers

/// 统一「连接与权限」中心：顶部 3 档执行模式卡片 + 横向胶囊分段（本机能力 / 连接器）+ 透明高级开关。
struct PermissionsApprovalView: View {
    enum Segment: String, CaseIterable, Identifiable {
        case localCapabilities
        case connectors

        var id: String { rawValue }

        var title: String {
            switch self {
            case .localCapabilities:
                IOSAppLocalization.string("本机能力", defaultValue: "本机能力")
            case .connectors:
                IOSAppLocalization.string("连接器", defaultValue: "连接器")
            }
        }
    }

    @Bindable var permissionStore: IOSPermissionStore
    @Bindable var documentStore: DocumentAccessStore
    @Bindable var systemPermissionCoordinator: IOSSystemPermissionCoordinator
    let sharedSettings: IOSSharedSettingsStore?
    let settingsStore: SettingsStore?
    let mcpConfigStore: IOSMcpConfigStore
    let webMountRegistry: IOSWebMountRegistry

    @Environment(RouterPath.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @AppStorage("app.amber.ios.globalAutoApprove") private var globalAutoApprove = false
    @AppStorage("app.amber.ios.highRiskAutoApprove") private var highRiskAutoApprove = false

    @State private var selectedSegment: Segment = .localCapabilities
    @State private var isImportingFile = false
    @State private var requestingCapabilityId: String?
    @State private var isToolOverridesExpanded = false
    @State private var isJevSettingsPresented = false
    @State private var hasJevApiKeyConfigured = false

    init(
        permissionStore: IOSPermissionStore,
        documentStore: DocumentAccessStore = DocumentAccessStore(),
        systemPermissionCoordinator: IOSSystemPermissionCoordinator = IOSSystemPermissionCoordinator(),
        sharedSettings: IOSSharedSettingsStore? = nil,
        settingsStore: SettingsStore? = nil,
        mcpConfigStore: IOSMcpConfigStore = .shared,
        webMountRegistry: IOSWebMountRegistry = IOSWebMountController.shared.registry
    ) {
        self.permissionStore = permissionStore
        self.documentStore = documentStore
        self.systemPermissionCoordinator = systemPermissionCoordinator
        self.sharedSettings = sharedSettings
        self.settingsStore = settingsStore
        self.mcpConfigStore = mcpConfigStore
        self.webMountRegistry = webMountRegistry
    }

    private var currentMode: IOSExecutionApprovalMode {
        IOSExecutionApprovalMode.resolved(
            globalAutoApprove: globalAutoApprove,
            highRiskAutoApprove: highRiskAutoApprove
        )
    }

    private var localCapabilityItems: [LocalCapabilityItem] {
        [
            capabilityItem(
                id: "ios.health.read",
                title: "健康",
                subtitle: "读取步数、活动能量、锻炼时长、睡眠与体能训练",
                systemImage: "heart.fill",
                color: Color(red: 0.96, green: 0.25, blue: 0.37)
            ),
            capabilityItem(
                id: "ios.calendar.full",
                title: "日历",
                subtitle: "查看日程并添加或修改活动",
                systemImage: "calendar",
                color: Color(red: 0.92, green: 0.28, blue: 0.25)
            ),
            capabilityItem(
                id: "ios.reminders.full",
                title: "提醒事项",
                subtitle: "查看、创建和完成提醒事项",
                systemImage: "checklist",
                color: AmberTheme.accent
            ),
            capabilityItem(
                id: "ios.alarmkit.alarms",
                title: "闹钟",
                subtitle: "设置闹钟和倒计时提醒",
                systemImage: "alarm.fill",
                color: Color(red: 0.95, green: 0.56, blue: 0.14)
            ),
            capabilityItem(
                id: "ios.notifications.alerts",
                title: "通知",
                subtitle: "任务完成或定时提醒时推送通知",
                systemImage: "bell.fill",
                color: AmberTheme.accentIndigo
            ),
            capabilityItem(
                id: "ios.photos.library_read",
                title: "照片",
                subtitle: "访问你允许的照片和视频",
                systemImage: "photo.on.rectangle.angled",
                color: AmberTheme.accentAmber
            ),
            capabilityItem(
                id: "ios.contacts.full",
                title: "通讯录",
                subtitle: "查找你认识的联系人信息",
                systemImage: "person.crop.circle.fill",
                color: AmberTheme.accentCyan
            ),
            capabilityItem(
                id: "ios.location.when_in_use",
                title: "位置",
                subtitle: "在使用 Amber 时查找附近地点或天气",
                systemImage: "location.fill",
                color: Color(red: 0.16, green: 0.53, blue: 0.96)
            ),
            capabilityItem(
                id: "ios.camera.capture",
                title: "相机",
                subtitle: "拍照、扫描或进行视觉识别",
                systemImage: "camera.fill",
                color: AmberTheme.foreground2
            ),
            capabilityItem(
                id: "ios.microphone.record",
                title: "麦克风",
                subtitle: "用于语音通话与语音输入",
                systemImage: "mic.fill",
                color: AmberTheme.accentRed
            ),
            capabilityItem(
                id: "ios.motion.fitness",
                title: "运动与健身",
                subtitle: "读取日常活动与步数状态",
                systemImage: "figure.walk",
                color: AmberTheme.accentGreen
            ),
            LocalCapabilityItem(
                id: "selected-file",
                title: IOSAppLocalization.string("文件", defaultValue: "文件"),
                subtitle: selectedFileSubtitle,
                systemImage: "doc.fill",
                color: Color(red: 0.20, green: 0.56, blue: 0.95),
                target: .selectedFile
            ),
            capabilityItem(
                id: "ios.speech.recognition",
                title: "语音识别",
                subtitle: "将你的语音转换成文字",
                systemImage: "waveform",
                color: AmberTheme.accent
            ),
            capabilityItem(
                id: "ios.authentication.face_id",
                title: "面容 ID",
                subtitle: "用面容验证本机身份",
                systemImage: "faceid",
                color: AmberTheme.accentIndigo
            ),
            capabilityItem(
                id: "ios.bluetooth.ble",
                title: "蓝牙",
                subtitle: "发现并连接附近的蓝牙设备",
                systemImage: "dot.radiowaves.left.and.right",
                color: AmberTheme.accentCyan
            ),
            capabilityItem(
                id: "ios.network.local",
                title: "本地网络",
                subtitle: "连接同一局域网内的电脑或设备",
                systemImage: "network",
                color: AmberTheme.accentGreen
            )
        ].compactMap { $0 }
    }

    private var toolOverrideCapabilities: [IOSPlatformCapability] {
        [
            "ios.files.selected_read",
            "ios.workspace.file_read",
            "ios.workspace.file_write",
            "ios.agent.memory_write",
            "ios.network.search_tools",
            "ios.mcp.tool_call",
            "ios.webmount.browser",
            "ios.local.ambershell",
            "ios.remote.command",
            "ios.agent.model_council_run"
        ].compactMap { id in
            IOSCapabilityRegistry.capabilities.first { $0.id == id }
        }
    }

    private var allowedLocalCapabilityCount: Int {
        localCapabilityItems.filter { item in
            let pill = statusPill(for: item)
            return pill.tone == .allowed || pill.tone == .limited
        }.count
    }

    private var activeConnectorCount: Int {
        let enabledTools = canUseMcp ? mcpConfigStore.servers.filter(\.enabled).count : 0
        let enabledSites = canUseMountedSites ? webMountRegistry.sites.filter(\.enabled).count : 0
        let trustedHosts = canUseRemoteHosts
            ? (settingsStore?.sshProfiles ?? []).filter { $0.knownHostSHA256?.isEmpty == false }.count : 0
        return enabledTools + enabledSites + trustedHosts
    }

    private var canUseMcp: Bool {
        (sharedSettings?.isCapabilityGateEnabled(.mcp) ?? true) && isConnectorEnabled("ios.mcp.tool_call")
    }

    private var canUseMountedSites: Bool {
        isConnectorEnabled("ios.webmount.browser")
    }

    private var canUseRemoteHosts: Bool {
        (sharedSettings?.isCapabilityGateEnabled(.remoteRuntime) ?? true) && isConnectorEnabled("ios.remote.command")
    }

    private func isConnectorEnabled(_ capabilityId: String) -> Bool {
        guard let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.id == capabilityId }) else { return false }
        return permissionStore.policy(for: capability) != .disabled
    }

    private var isSmartRiskReviewOn: Bool {
        guard let sharedSettings else { return false }
        return sharedSettings.jevSettings.mode(for: .autoApprovalGate) != .off
    }

    private var isSmartRiskReviewReady: Bool {
        guard let sharedSettings else { return false }
        let settings = sharedSettings.jevSettings
        return hasJevApiKeyConfigured
            && settings.effectiveMode(for: .autoApprovalGate) == .active
            && settings.canSend(useCase: .autoApprovalGate, required: IOSJevUseCase.autoApprovalGate.defaultDataScopes)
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
            "打开系统文件选择器，读取你选中的单个文件",
            defaultValue: "打开系统文件选择器，读取你选中的单个文件"
        )
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 16) {
                        executionModeCard
                        segmentControl

                        switch selectedSegment {
                        case .localCapabilities:
                            localCapabilitiesSection
                            advancedOptionsSection
                        case .connectors:
                            connectorsContent
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            normalizeDisplayedPolicies()
            refreshJevApiKeyStatus()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await refreshVisibleSystemPermissions()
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
        .sheet(isPresented: $isJevSettingsPresented, onDismiss: {
            refreshJevApiKeyStatus()
        }) {
            if let sharedSettings {
                IOSJevSettingsView(sharedSettings: sharedSettings)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack {
            if !dynamicTypeSize.isAccessibilitySize {
                Text(IOSAppLocalization.string("连接与权限", defaultValue: "连接与权限"))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                AmberGlassCircleButton(
                    systemImage: "chevron.left",
                    accessibilityLabel: IOSAppLocalization.string("返回设置", defaultValue: "返回设置"),
                    size: 44,
                    symbolSize: 20
                ) {
                    dismiss()
                }

                if dynamicTypeSize.isAccessibilitySize {
                    Text(IOSAppLocalization.string("连接与权限", defaultValue: "连接与权限"))
                        .font(.title3.weight(.bold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Spacer()

                if !dynamicTypeSize.isAccessibilitySize {
                    headerSummaryBadge
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    private var headerSummaryBadge: some View {
        let text = selectedSegment == .localCapabilities
            ? "已允许 \(allowedLocalCapabilityCount) 项"
            : "已启用 \(activeConnectorCount) 项"
        return Text(verbatim: text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(AmberTheme.foreground2)
            .lineLimit(1)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(AmberTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(AmberTheme.borderSoft, lineWidth: 1))
            .accessibilityLabel(text)
    }

    // MARK: - 3 档执行模式卡片

    private var executionModeCard: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 6))
            : AnyLayout(HStackLayout(spacing: 6))
        return AmberFormGroup {
            VStack(alignment: .leading, spacing: 11) {
                Text(IOSAppLocalization.string("执行模式", defaultValue: "执行模式"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)

                layout {
                    ForEach(IOSExecutionApprovalMode.allCases) { mode in
                        let selected = mode == currentMode
                        Button {
                            selectExecutionMode(mode)
                        } label: {
                            Text(verbatim: mode.title)
                                .font(.subheadline.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? AmberTheme.accentInk : AmberTheme.foreground2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 44)
                                .background(
                                    selected ? AmberTheme.accent : AmberTheme.surface2.opacity(0.75),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityLabel("\(mode.title)，\(mode.shortDescription)")
                    }
                }

                Text(verbatim: currentMode.shortDescription)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
        }
    }

    private func selectExecutionMode(_ mode: IOSExecutionApprovalMode) {
        let flags = mode.storageFlags
        if reduceMotion {
            globalAutoApprove = flags.globalAutoApprove
            highRiskAutoApprove = flags.highRiskAutoApprove
        } else {
            withAnimation(.snappy(duration: 0.2)) {
                globalAutoApprove = flags.globalAutoApprove
                highRiskAutoApprove = flags.highRiskAutoApprove
            }
        }
    }

    // MARK: - 横向胶囊分段（本机能力 / 连接器）

    private var segmentControl: some View {
        HStack(spacing: 6) {
            ForEach(Segment.allCases) { segment in
                let isSelected = selectedSegment == segment
                Button {
                    if reduceMotion {
                        selectedSegment = segment
                    } else {
                        withAnimation(.snappy(duration: 0.2)) {
                            selectedSegment = segment
                        }
                    }
                } label: {
                    Text(verbatim: segment.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AmberTheme.foreground : AmberTheme.muted)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .background(
                            isSelected ? AmberTheme.surface : Color.clear,
                            in: Capsule()
                        )
                        .shadow(
                            color: isSelected ? Color.black.opacity(0.06) : .clear,
                            radius: 4,
                            y: 1
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(AmberTheme.surface2.opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(AmberTheme.borderSoft, lineWidth: 1))
        .padding(.horizontal, 16)
    }

    // MARK: - 本机能力

    private var localCapabilitiesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(IOSAppLocalization.string("此 iPhone", defaultValue: "此 iPhone"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Text(IOSAppLocalization.string(
                    "在这里开启本机权限，或在对话需要时由你临时确认。",
                    defaultValue: "在这里开启本机权限，或在对话需要时由你临时确认。"
                ))
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)

            AmberFormGroup {
                ForEach(Array(localCapabilityItems.enumerated()), id: \.element.id) { index, item in
                    LocalCapabilityRow(
                        item: item,
                        pill: statusPill(for: item),
                        isBusy: isBusy(item)
                    ) {
                        handleLocalCapabilityTap(item)
                    }

                    if index < localCapabilityItems.count - 1 {
                        Divider()
                            .overlay(AmberTheme.borderSoft)
                            .padding(.leading, 62)
                    }
                }
            }
        }
    }

    // MARK: - 连接器

    private var connectorsContent: some View {
        VStack(spacing: 16) {
            mcpConnectorSection
            webMountConnectorSection
            sshConnectorSection
        }
    }

    private var mcpConnectorSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "外部工具")
            AmberFormGroup {
                if mcpConfigStore.servers.isEmpty {
                    ConnectorActionRow(
                        systemImage: "point.3.connected.trianglepath.dotted",
                        iconColor: AmberTheme.accentCyan,
                        title: "添加外部工具服务",
                        subtitle: "连接服务，让 Amber 使用它提供的工具",
                        pillText: "添加",
                        pillTone: .action
                    ) {
                        router.navigate(to: .mcpServers)
                    }
                } else {
                    ForEach(Array(mcpConfigStore.servers.enumerated()), id: \.element.id) { index, server in
                        let enabled = server.enabled && canUseMcp
                        ConnectorActionRow(
                            systemImage: "point.3.connected.trianglepath.dotted",
                            iconColor: enabled ? AmberTheme.accentCyan : AmberTheme.muted,
                            title: server.name,
                            subtitle: hostSummary(from: server.url),
                            pillText: enabled ? "已启用" : "已停用",
                            pillTone: enabled ? .allowed : .neutral
                        ) {
                            router.navigate(to: .mcpServers)
                        }

                        Divider()
                            .overlay(AmberTheme.borderSoft)
                            .padding(.leading, 62)
                    }

                    ConnectorFooterLinkRow(title: "管理外部工具服务") {
                        router.navigate(to: .mcpServers)
                    }
                }
            }
        }
    }

    private var webMountConnectorSection: some View {
        let sites = webMountRegistry.sites
        let orderedSites = sites.sorted { lhs, rhs in
            if lhs.enabled != rhs.enabled { return lhs.enabled && !rhs.enabled }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        let visibleSites = Array(orderedSites.prefix(5))

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "已挂载网站")
            AmberFormGroup {
                if visibleSites.isEmpty {
                    ConnectorActionRow(
                        systemImage: "globe",
                        iconColor: AmberTheme.accentIndigo,
                        title: "添加常用网站",
                        subtitle: "挂载已登录网站，方便 Amber 阅读或整理内容",
                        pillText: "去配置",
                        pillTone: .action
                    ) {
                        router.navigate(to: .webMount)
                    }
                } else {
                    ForEach(Array(visibleSites.enumerated()), id: \.element.id) { index, site in
                        let enabled = site.enabled && canUseMountedSites
                        ConnectorActionRow(
                            systemImage: "globe",
                            iconColor: enabled ? AmberTheme.accentIndigo : AmberTheme.muted,
                            title: site.displayName,
                            subtitle: site.homepageHost,
                            pillText: enabled ? "已开启" : "未开启",
                            pillTone: enabled ? .allowed : .neutral
                        ) {
                            router.navigate(to: .webMountSite(site: WebMountSiteRoute(site: site)))
                        }

                        Divider()
                            .overlay(AmberTheme.borderSoft)
                            .padding(.leading, 62)
                    }

                    ConnectorFooterLinkRow(title: "管理全部网站（共 \(sites.count) 个）") {
                        router.navigate(to: .webMount)
                    }
                }
            }
        }
    }

    private var sshConnectorSection: some View {
        let profiles = settingsStore?.sshProfiles ?? []

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "远程主机")
            AmberFormGroup {
                if profiles.isEmpty {
                    ConnectorActionRow(
                        systemImage: "terminal.fill",
                        iconColor: AmberTheme.foreground2,
                        title: "添加远程主机",
                        subtitle: "连接你的服务器或 Mac，首次连接需核对主机指纹",
                        pillText: "去配置",
                        pillTone: .action
                    ) {
                        router.navigate(to: .sandbox)
                    }
                } else {
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        let trusted = profile.knownHostSHA256?.isEmpty == false
                        ConnectorActionRow(
                            systemImage: "terminal.fill",
                            iconColor: !canUseRemoteHosts ? AmberTheme.muted : (trusted ? AmberTheme.accentGreen : AmberTheme.accentAmber),
                            title: profile.displayName,
                            subtitle: "\(profile.username)@\(profile.host):\(profile.port)",
                            pillText: !canUseRemoteHosts ? "已停用" : (trusted ? "已信任" : "待核对"),
                            pillTone: !canUseRemoteHosts ? .neutral : (trusted ? .allowed : .warning)
                        ) {
                            router.navigate(to: .sandbox)
                        }

                        Divider()
                            .overlay(AmberTheme.borderSoft)
                            .padding(.leading, 62)
                    }

                    ConnectorFooterLinkRow(title: "管理远程主机与指纹信任") {
                        router.navigate(to: .sandbox)
                    }
                }
            }
        }
    }

    // MARK: - 高级选项（智能风控复核默认关闭 + 折叠单项细调）

    private var advancedOptionsSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "高级选项")
            AmberFormGroup {
                if let sharedSettings {
                    VStack(alignment: .leading, spacing: 0) {
                        Toggle(isOn: Binding(
                            get: { isSmartRiskReviewOn },
                            set: { enableSmartRiskReview($0, sharedSettings: sharedSettings) }
                        )) {
                            HStack(spacing: 12) {
                                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(isSmartRiskReviewOn ? AmberTheme.accentAmber : AmberTheme.muted)
                                    .frame(width: 34, height: 34)
                                    .background(
                                        (isSmartRiskReviewOn ? AmberTheme.accentAmber : AmberTheme.muted).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(IOSAppLocalization.string("智能风控复核", defaultValue: "智能风控复核"))
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(AmberTheme.foreground)
                                    Text(IOSAppLocalization.string(
                                        "默认关闭。开启后在自动放行前额外检查是否涉及破坏性操作或数据外发",
                                        defaultValue: "默认关闭。开启后在自动放行前额外检查是否涉及破坏性操作或数据外发"
                                    ))
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .tint(AmberTheme.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        if isSmartRiskReviewOn && !isSmartRiskReviewReady {
                            HStack(spacing: 8) {
                                Image(systemName: "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.accentAmber)
                                Text("在快速判断模型设置中完成连接测试、开启复核并允许所需数据范围后，Amber 才会暂停风险操作。")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Button("去配置") {
                                    isJevSettingsPresented = true
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AmberTheme.accent)
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 12)
                        }
                    }

                    Divider()
                        .overlay(AmberTheme.borderSoft)
                        .padding(.leading, 60)
                }

                Button {
                    if reduceMotion {
                        isToolOverridesExpanded.toggle()
                    } else {
                        withAnimation(.snappy(duration: 0.22)) {
                            isToolOverridesExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(AmberTheme.foreground2)
                            .frame(width: 34, height: 34)
                            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(IOSAppLocalization.string("单项工具开关", defaultValue: "单项工具开关"))
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                            Text(IOSAppLocalization.string(
                                "可停用某类工具，或为它单独开启自动放行",
                                defaultValue: "可停用某类工具，或为它单独开启自动放行"
                            ))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: isToolOverridesExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isToolOverridesExpanded {
                    ForEach(toolOverrideCapabilities) { capability in
                        Divider()
                            .overlay(AmberTheme.borderSoft)
                            .padding(.leading, 60)

                        ToolOverridePolicyRow(
                            capability: capability,
                            policy: displayedPolicy(for: capability),
                            executionMode: currentMode,
                            availablePolicies: displayedPolicies(for: capability)
                        ) { policy in
                            permissionStore.setPolicy(policy, for: capability)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Actions & Status Helpers

    private func enableSmartRiskReview(_ enabled: Bool, sharedSettings: IOSSharedSettingsStore) {
        var jev = sharedSettings.jevSettings
        jev.setMode(enabled ? .active : .off, for: .autoApprovalGate)
        sharedSettings.updateJevSettings(jev)
        refreshJevApiKeyStatus()
    }

    private func refreshJevApiKeyStatus() {
        hasJevApiKeyConfigured = sharedSettings?.hasJevApiKey() ?? false
    }

    private func capabilityItem(
        id: String,
        title: String,
        subtitle: String,
        systemImage: String,
        color: Color
    ) -> LocalCapabilityItem? {
        guard let capability = IOSCapabilityRegistry.capabilities.first(where: { $0.id == id }) else {
            return nil
        }
        return LocalCapabilityItem(
            id: id,
            title: IOSAppLocalization.string(title, defaultValue: title),
            subtitle: IOSAppLocalization.string(subtitle, defaultValue: subtitle),
            systemImage: systemImage,
            color: color,
            target: .capability(capability)
        )
    }

    private func statusPill(for item: LocalCapabilityItem) -> CapabilityStatusPill {
        switch item.target {
        case .selectedFile:
            guard let grant = documentStore.grantSummary else {
                return .init(text: "选择文件", tone: .action)
            }
            if grant.usedCount >= grant.maxUses || grant.isExpired() {
                return .init(text: "重新选择", tone: .action)
            }
            return .init(text: "已允许", tone: .allowed)

        case .capability(let capability):
            if requestingCapabilityId == capability.id {
                return .init(text: "申请中", tone: .working)
            }
            guard let result = systemPermissionCoordinator.results[capability.id] else {
                return .init(text: "检查中", tone: .working)
            }
            if capability.id == "ios.network.local", result.status == .unknown {
                return .init(text: "重试", tone: .action)
            }
            switch result.status {
            case .authorizationRequested:
                return .init(text: "查看", tone: .action)
            case .authorized:
                if capability.requestKind == .authenticationOperation {
                    return .init(text: "验证", tone: .action)
                }
                return .init(text: "已允许", tone: .allowed)
            case .limited:
                return .init(text: "部分允许", tone: .limited)
            case .denied, .requiresSystemSettings:
                return .init(text: "去开启", tone: .warning)
            case .restricted:
                return .init(text: "受限制", tone: .neutral)
            case .notDetermined, .unknown:
                return .init(text: capability.requestKind == .authenticationOperation ? "验证" : "允许", tone: .action)
            case .requiresEntitlement, .requiresExtensionTarget, .missingUsageDescription, .unavailableOnDevice:
                return .init(text: "不可用", tone: .neutral)
            }
        }
    }

    private func isBusy(_ item: LocalCapabilityItem) -> Bool {
        guard case .capability(let capability) = item.target else { return false }
        return requestingCapabilityId == capability.id
    }

    private func handleLocalCapabilityTap(_ item: LocalCapabilityItem) {
        switch item.target {
        case .selectedFile:
            isImportingFile = true

        case .capability(let capability):
            guard requestingCapabilityId == nil,
                  let result = systemPermissionCoordinator.results[capability.id] else { return }
            if capability.id == "ios.health.read", result.status == .authorizationRequested {
                router.navigate(to: .healthSummary)
                return
            }
            if capability.canOpenSettings,
               (result.status == .requiresSystemSettings ||
                (capability.requestKind == .directSystemPrompt && [.denied, .authorized, .limited].contains(result.status))) {
                systemPermissionCoordinator.openAppSettings()
            } else if IOSSystemPermissionCoordinator.canRequestInApp(for: capability, systemStatus: result.status) {
                requestSystemPermission(capability)
            } else {
                refreshSystemPermission(capability)
            }
        }
    }

    private func refreshVisibleSystemPermissions() async {
        let caps = localCapabilityItems.compactMap { item -> IOSPlatformCapability? in
            guard case .capability(let capability) = item.target else { return nil }
            return capability
        }
        for capability in caps {
            guard !Task.isCancelled else { return }
            if requestingCapabilityId != capability.id {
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

    private func displayedPolicies(for capability: IOSPlatformCapability) -> [IOSAgentPermissionPolicy] {
        let policies = permissionStore.availablePolicies(for: capability).filter { $0 != .allowOncePerRun }
        guard capability.id == "ios.local.ambershell" else { return policies }
        return policies.filter { $0 == .disabled || $0 == .askEveryTime }
    }

    private func displayedPolicy(for capability: IOSPlatformCapability) -> IOSAgentPermissionPolicy {
        let policy = permissionStore.policy(for: capability)
        if capability.id == "ios.local.ambershell",
           policy != .disabled,
           policy != .askEveryTime {
            return .askEveryTime
        }
        return policy == .allowOncePerRun ? .askEveryTime : policy
    }

    private func normalizeDisplayedPolicies() {
        for capability in toolOverrideCapabilities {
            let policy = permissionStore.policy(for: capability)
            if policy == .allowOncePerRun ||
                (capability.id == "ios.local.ambershell" && policy != .disabled && policy != .askEveryTime) {
                permissionStore.setPolicy(.askEveryTime, for: capability)
            }
        }
    }

    private func hostSummary(from rawURL: String) -> String {
        if let host = URL(string: rawURL)?.host, !host.isEmpty {
            return host
        }
        return "远程工具服务"
    }
}

// MARK: - Supporting Models & Clean Rows

private struct LocalCapabilityItem: Identifiable {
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

private struct CapabilityStatusPill {
    enum Tone {
        case allowed
        case limited
        case action
        case warning
        case neutral
        case working

        var foreground: Color {
            switch self {
            case .allowed: AmberTheme.foreground2
            case .limited: AmberTheme.accentAmber
            case .action: AmberTheme.accent
            case .warning: AmberTheme.accentAmber
            case .neutral: AmberTheme.muted
            case .working: AmberTheme.accent
            }
        }

        var background: Color {
            switch self {
            case .allowed: AmberTheme.surface2
            case .limited: AmberTheme.accentAmber.opacity(0.14)
            case .action: AmberTheme.accentTint
            case .warning: AmberTheme.accentAmber.opacity(0.14)
            case .neutral: AmberTheme.surface2.opacity(0.75)
            case .working: AmberTheme.accentTint
            }
        }
    }

    let text: String
    let tone: Tone
}

private struct LocalCapabilityRow: View {
    let item: LocalCapabilityItem
    let pill: CapabilityStatusPill
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(item.color)
                    .frame(width: 36, height: 36)
                    .background(item.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)

                    Text(verbatim: item.subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minWidth: 56)
                } else {
                    Text(verbatim: pill.text)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(pill.tone.foreground)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(pill.tone.background, in: Capsule())
                }
            }
            .frame(minHeight: 62)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy || pill.tone == .working || pill.tone == .neutral)
        .accessibilityLabel("\(item.title)，\(pill.text)")
    }
}

private struct ConnectorActionRow: View {
    let systemImage: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let pillText: String
    let pillTone: CapabilityStatusPill.Tone
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: 36, height: 36)
                    .background(iconColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)

                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: pillText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(pillTone.foreground)
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(pillTone.background, in: Capsule())

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .frame(minHeight: 60)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ConnectorFooterLinkRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(verbatim: title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.accent)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .frame(minHeight: 46)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ToolOverridePolicyRow: View {
    let capability: IOSPlatformCapability
    let policy: IOSAgentPermissionPolicy
    let executionMode: IOSExecutionApprovalMode
    let availablePolicies: [IOSAgentPermissionPolicy]
    let onSelect: (IOSAgentPermissionPolicy) -> Void

    private var effectiveBadgeText: String {
        if policy == .disabled {
            return "已停用"
        }
        if capability.id == "ios.files.selected_read" {
            return "选取后允许"
        }
        let flags = executionMode.storageFlags
        if IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: IOSToolApprovalPolicyResolver.tier(forCapability: capability),
            capabilityPolicy: policy,
            globalAutoApprove: flags.globalAutoApprove,
            highRiskAutoApprove: flags.highRiskAutoApprove
        ) {
            return "自动放行"
        }
        if capability.id == "ios.webmount.browser", executionMode == .dailyAuto {
            return "按操作确认"
        }
        return "先询问"
    }

    var body: some View {
        Menu {
            ForEach(availablePolicies) { option in
                Button {
                    onSelect(option)
                } label: {
                    if option == policy {
                        Label(humanPolicyOptionTitle(option), systemImage: "checkmark")
                    } else {
                        Text(humanPolicyOptionTitle(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(policy == .disabled ? AmberTheme.muted : AmberTheme.foreground2)
                    .frame(width: 34, height: 34)
                    .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: humanCapabilityTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                    Text(verbatim: humanCapabilitySummary)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: effectiveBadgeText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(policy == .disabled ? AmberTheme.muted : AmberTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(policy == .disabled ? AmberTheme.surface2 : AmberTheme.accentTint, in: Capsule())

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .frame(minHeight: 56)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .disabled(availablePolicies.count <= 1)
        .accessibilityLabel("\(humanCapabilityTitle)，\(effectiveBadgeText)")
    }

    private func humanPolicyOptionTitle(_ option: IOSAgentPermissionPolicy) -> String {
        switch option {
        case .disabled: "停用此能力"
        case .askEveryTime, .allowOncePerRun: "跟随顶部执行模式"
        case .autoApprove, .autoApproveHighRisk: "始终自动放行"
        }
    }

    private var systemImage: String {
        switch capability.id {
        case "ios.files.selected_read": "doc"
        case "ios.workspace.file_read": "doc.text"
        case "ios.workspace.file_write": "square.and.pencil"
        case "ios.agent.memory_write": "brain"
        case "ios.network.search_tools": "magnifyingglass"
        case "ios.mcp.tool_call": "point.3.connected.trianglepath.dotted"
        case "ios.webmount.browser": "globe"
        case "ios.local.ambershell", "ios.remote.command": "terminal"
        case "ios.agent.model_council_run": "bubble.left.and.bubble.right"
        default: "checkmark.shield"
        }
    }

    private var humanCapabilityTitle: String {
        switch capability.id {
        case "ios.files.selected_read": "选中文件读取"
        case "ios.workspace.file_read": "工作区文件读取"
        case "ios.workspace.file_write": "工作区文件写入"
        case "ios.agent.memory_write": "记忆写入"
        case "ios.network.search_tools": "联网搜索与网页读取"
        case "ios.mcp.tool_call": "外部工具调用"
        case "ios.webmount.browser": "已挂载网站操作"
        case "ios.local.ambershell": "本机脚本命令"
        case "ios.remote.command": "远程主机命令"
        case "ios.agent.model_council_run": "模型议会"
        default: capability.localizedTitle
        }
    }

    private var humanCapabilitySummary: String {
        switch capability.id {
        case "ios.files.selected_read": "读取你从系统文件选择器选中的文件"
        case "ios.workspace.file_read": "读取工作区里的文件与文档"
        case "ios.workspace.file_write": "新建、修改或清理工作区文件"
        case "ios.agent.memory_write": "记录、更新或忘记你的个人记忆"
        case "ios.network.search_tools": "联网搜索资料并读取网页正文"
        case "ios.mcp.tool_call": "调用已连接的外部工具服务"
        case "ios.webmount.browser": "浏览或操作已挂载的网站页面"
        case "ios.local.ambershell": "在工作区沙箱里执行受限命令"
        case "ios.remote.command": "在已信任的远程主机上执行命令"
        case "ios.agent.model_council_run": "发起多个模型协作讨论"
        default: capability.summary
        }
    }
}

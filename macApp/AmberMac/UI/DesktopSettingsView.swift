import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopSettingsView: View {
    @Bindable var settings: DesktopSettings
    private let catalog: any DesktopModelCatalog
    private let onOpenBackup: (() -> Void)?
    private let mcp: DesktopMCPManager?
    private let syncWorkspace: DesktopWorkspace?
    private let notifications: DesktopNotifications?
    private let onOpenStorage: (() -> Void)?
    private let speech: DesktopSpeechPlayer?
    private let backgroundMode: DesktopBackgroundMode?
    private let gateway: DesktopGateway?
    private let cloudSelf: DesktopCloudSelfStore?
    private let plugins: DesktopPluginStore?
    @State private var promptDraft = ""
    @State private var editingPrompt = false
    @State private var showingProvider = false
    @State private var showsAuxiliaryModels = false
    @State private var pluginDestination: Int?
    @State private var login: DesktopCodexLogin
    @State private var siwcLogin: DesktopSIWCLogin
    @State private var catalogRequest = DesktopCatalogRequest()
    @State private var tab = 0
    @State private var editingID: UUID?
    @State private var draft = Self.emptyProvider()
    @State private var savedDraft: DesktopProviderConfiguration?
    @State private var apiKey = ""
    @State private var savedKey = ""
    @State private var parameters: [UUID: ModelParameters] = [:]
    @State private var savedParameters: [UUID: ModelParameters] = [:]
    @State private var modelBeingEdited: UUID?
    @State private var catalogPresented = false
    @State private var groupToRemove: DesktopModelGroup<DesktopModelConfiguration>?
    @State private var status: String?
    @State private var failed = false
    @State private var credentialLoadFailed = false
    @State private var confirmsDelete = false
    @State private var pendingDestination: Destination?
    @State private var confirmsSwitch = false
    @State private var deleting = false
    @State private var grokSignedIn = false
    @State private var siwcLoggingOut = false
    @State private var presetPickerPresented = false
    @State private var advancedConnection = false
    @State private var pendingPreset: (DesktopProviderPreset, Bool)?
    @State private var recoveryExportMessage: String?

    private enum Destination { case provider(UUID?), providerList, tab(Int), preset(DesktopProviderPreset, Bool) }
    private struct ModelParameters: Equatable {
        var context: String
        var temperature: String
        var output: String
        var headers: String
        var body: String
        init(_ model: DesktopModelConfiguration) {
            context = model.contextWindowTokens.map(String.init) ?? ""
            temperature = model.temperature.map { String($0) } ?? ""
            output = model.maxOutputTokens.map(String.init) ?? ""
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            headers = model.customHeaders.isEmpty ? "" : (try? String(decoding: encoder.encode(model.customHeaders), as: UTF8.self)) ?? ""
            body = model.customBody ?? ""
        }
    }

    init(settings: DesktopSettings, catalog: any DesktopModelCatalog, oauth: any DesktopCodexAuthorizer,
        siwc: (any DesktopSIWCAuthorizer)? = nil,
        onOpenBackup: (() -> Void)? = nil, mcp: DesktopMCPManager? = nil, syncWorkspace: DesktopWorkspace? = nil,
        notifications: DesktopNotifications? = nil, onOpenStorage: (() -> Void)? = nil, speech: DesktopSpeechPlayer? = nil,
        backgroundMode: DesktopBackgroundMode? = nil, gateway: DesktopGateway? = nil,
        cloudSelf: DesktopCloudSelfStore? = nil, plugins: DesktopPluginStore? = nil, initialTab: Int = 1) {
        self.settings = settings
        self.catalog = catalog
        self.onOpenBackup = onOpenBackup
        self.mcp = mcp
        self.syncWorkspace = syncWorkspace
        self.notifications = notifications
        self.onOpenStorage = onOpenStorage
        self.speech = speech
        self.backgroundMode = backgroundMode
        self.gateway = gateway
        self.cloudSelf = cloudSelf
        self.plugins = plugins ?? syncWorkspace?.plugins
        _tab = State(initialValue: initialTab)
        _login = State(initialValue: DesktopCodexLogin(authorizer: oauth))
        _siwcLogin = State(initialValue: DesktopSIWCLogin(authorizer: siwc ?? DesktopMacSIWCAuthorizer()))
    }
    /// Changes whenever a new preset draft becomes fetchable (key typed, or keyless local server).
    private var autoFetchKey: String? {
        guard showingProvider, !draft.usesMagpie, editingID == nil, let preset = DesktopProviderPreset.matching(draft), preset.id != "custom" else { return nil }
        if !preset.needsKey { return draft.baseURL + ":" }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.count >= 8 ? draft.baseURL + "|" + key : nil
    }

    private var hasUnsavedChanges: Bool {
        showingProvider && (draft != savedDraft || apiKey != savedKey || parameters != savedParameters)
    }
    private var canSave: Bool {
        !credentialLoadFailed && !deleting && !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (draft.usesMagpie || !draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var requestIdentity: [String] {
        [draft.id.uuidString, draft.kind.rawValue, draft.authMode.rawValue, draft.baseURL, apiKey,
         draft.lanPrimaryURL ?? "", draft.lanBackupURL ?? "", draft.publicTunnelURL ?? ""]
    }

    var body: some View {
        observedTabs
        .onDisappear {
            catalogRequest.cancel(); login.cancel(); siwcLogin.cancel()
        }
        .sheet(isPresented: $editingPrompt) {
            VStack(alignment: .leading, spacing: 14) {
                Text("系统提示词").font(.headline)
                TextEditor(text: $promptDraft).desktopEditor()
                HStack {
                    Spacer()
                    Button("取消") { editingPrompt = false }.keyboardShortcut(.cancelAction)
                    Button("保存") { settings.systemPrompt = promptDraft; editingPrompt = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(width: 540, height: 320)
            .interactiveDismissDisabled(promptDraft != settings.systemPrompt)
        }
        .confirmationDialog("有尚未保存的配置", isPresented: $confirmsSwitch, titleVisibility: .visible) {
            Button("保存并继续") {
                let destination = pendingDestination
                if save(), let destination { apply(destination) }
            }.disabled(!canSave)
            Button("放弃修改", role: .destructive) { if let destination = pendingDestination { apply(destination) } }
            Button("取消", role: .cancel) { pendingDestination = nil }
        } message: { Text("请先保存或放弃当前服务商及模型的修改。") }
        .task(id: autoFetchKey) {
            guard let autoFetchKey, editingID == nil, draft.models.isEmpty, !catalogRequest.isLoading else { return }
            try? await Task.sleep(for: .milliseconds(autoFetchKey.hasSuffix(":") ? 0 : 700))
            guard !Task.isCancelled else { return }
            fetchModels(testOnly: false)
        }
        .onChange(of: catalogRequest.models) { _, models in
            catalogPresented = draft.usesMagpie && !models.isEmpty
        }
        .sheet(isPresented: $catalogPresented) { catalogPicker }
        .onChange(of: catalogRequest.failed) { _, failed in
            if failed && draft.authMode == .chatgptSiwc { siwcLogin.reloadAccount() }
        }
        .sheet(isPresented: $presetPickerPresented) {
            DesktopProviderPresetPicker { preset, usePlan in
                presetPickerPresented = false
                request(.preset(preset, usePlan))
            }
        }
        .confirmationDialog("移除这个服务商？", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("移除服务商", role: .destructive) { deleteProvider() }
        } message: { Text("API Key 和登录凭证也会从钥匙串移除。已有会话会保留。") }
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        .onChange(of: login.isBusy || siwcLogin.isBusy) { _, busy in
            if !busy { syncWorkspace?.autonomy?.reconcile() }
        }
        #endif
        .onChange(of: siwcLogin.isBusy) { _, busy in
            if !busy { siwcLoggingOut = false }
        }
        .sheet(isPresented: $siwcLogin.showFirstTimePlanConfirmation, onDismiss: {
            siwcLogin.acknowledgePlanConfirmation()
        }) {
            DesktopSIWCWelcomeSheet(appearance: settings.appearance) {
                siwcLogin.acknowledgePlanConfirmation()
            }
        }
    }

    private var observedTabs: some View {
        tabs
        .onChange(of: draft) { clearSavedStatus() }
        .onChange(of: apiKey) { clearSavedStatus() }
        .onChange(of: parameters) { clearSavedStatus(); invalidateModelTest() }
        .onChange(of: draft.models) {
            invalidateModelTest()
            draft.repairChatSelection()
        }
        .onChange(of: draft.selectedModelID) { invalidateModelTest() }
        .onChange(of: requestIdentity) { catalogRequest.cancel() }
        .onChange(of: draft.kind) { old, value in
            if draft.baseURL == old.defaultBaseURL { draft.baseURL = value.defaultBaseURL }
            if draft.authMode == .codexOAuth && value != .responses { draft.authMode = .apiKey }
            if draft.authMode == .chatgptSiwc && value != .responses { draft.authMode = .apiKey }
            if draft.authMode == .antigravityOAuth && value != .gemini { draft.authMode = .apiKey }
            if draft.authMode == .grokOAuth && value != .openAI { draft.authMode = .apiKey }
        }
        .onChange(of: draft.authMode) { old, value in
            if value == .chatgptSiwc {
                draft.kind = .responses
                draft.baseURL = DesktopChatGPTSIWCConstants.apiBaseURL
            } else if old == .chatgptSiwc {
                siwcLogin.cancel()
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            List {
                Section("基本") {
                    sidebarItem(1, icon: "gearshape")
                    sidebarItem(7, icon: "waveform")
                }
                Section("模型与扩展") {
                    sidebarItem(0, icon: "cpu")
                    if mcp != nil { sidebarItem(2, icon: "network") }
                    if plugins != nil { sidebarItem(5, icon: "puzzlepiece.extension") }
                }
                Section("设备与数据") {
                    if syncWorkspace != nil || gateway != nil || cloudSelf != nil {
                        sidebarItem(6, icon: "laptopcomputer.and.iphone")
                    }
                    if syncWorkspace != nil || onOpenBackup != nil {
                        sidebarItem(3, icon: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden).background(DesktopTheme.paperSide)
            .frame(width: 184)
            Rectangle().fill(DesktopTheme.hairline).frame(width: 1).allowsHitTesting(false)
            VStack(spacing: 0) {
                recoveryNotice
                settingsPage
                    .frame(maxWidth: 720, maxHeight: .infinity)
                    .frame(maxWidth: .infinity)
            }
            .background(DesktopTheme.paper)
        }
        .navigationTitle(Self.pageTitle(tab))
        .frame(minWidth: 810, idealWidth: 960, minHeight: 560, idealHeight: 720)
        .tint(DesktopTheme.accent)
        .preferredColorScheme(DesktopTheme.colorScheme(for: settings.appearance))
    }

    private func sidebarItem(_ id: Int, icon: String) -> some View {
        let selected = (tab == 4 ? 6 : tab) == id
        return Button {
            guard !selected else { return }
            if tab == 5 { pluginDestination = id }
            else { request(.tab(id)) }
        } label: {
            Label(Self.pageTitle(id), systemImage: icon)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? DesktopTheme.accentInk : DesktopTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .padding(.horizontal, 8)
                .background(selected ? DesktopTheme.honey : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    static func pageTitle(_ tab: Int) -> String {
        switch tab {
        case 1: "通用"
        case 2: "MCP"
        case 3: "同步与备份"
        case 4, 6: "连接与权限"
        case 5: "插件"
        case 7: "语音与朗读"
        default: "服务商与模型"
        }
    }

    @ViewBuilder private var settingsPage: some View {
        switch tab {
        case 1: general
        case 2: if let mcp { DesktopMCPSettingsView(manager: mcp) }
        case 3:
            if let syncWorkspace {
                DesktopWebDAVSettingsView(workspace: syncWorkspace, onOpenBackup: onOpenBackup)
            } else if let onOpenBackup { Button("备份与恢复…", action: onOpenBackup) }
        case 4, 6: DesktopMultiDeviceSettingsView(cloudStore: cloudSelf, gateway: gateway, tasks: syncWorkspace?.agentTasks)
        case 5:
            if let plugins {
                DesktopPluginsSettingsView(plugins: plugins, workspace: syncWorkspace,
                    requestedPage: $pluginDestination, switchPage: { request(.tab($0)) })
            }
        case 7: DesktopVoiceSettingsView(settings: settings, speech: speech)
        default: providers
        }
    }

    @ViewBuilder private var recoveryNotice: some View {
        if settings.hasSettingsRecoveryCopy {
            HStack(alignment: .top, spacing: 10) {
                Label(
                    settings.settingsRecoveryMessage ?? "已保留原始设置恢复副本。",
                    systemImage: settings.settingsRecoveryMessage == nil ? "archivebox" : "exclamationmark.triangle"
                )
                    .font(.system(size: 12))
                    .foregroundStyle(settings.settingsRecoveryMessage == nil ? DesktopTheme.inkTertiary : DesktopTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("导出原始设置…", action: exportRecoverySettings)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 12)
            if let recoveryExportMessage {
                Text(recoveryExportMessage)
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private var providers: some View {
        if !showingProvider {
            Form {
                Section("默认模型") {
                    DesktopDefaultModelRows(settings: settings, isExpanded: $showsAuxiliaryModels)
                }
                #if !AMBER_MAC_PREVIEW
                DesktopMacUIDecisionSection(decision: settings.macDecision)
                #endif
                Section("服务商") {
                    ForEach(settings.providers) { provider in
                        DesktopSettingsRow(provider.name, icon: "server.rack",
                            value: "\(provider.models.filter(\.enabled).count) 个启用模型") {
                            request(.provider(provider.id))
                        }
                    }
                    Button("添加服务商…", systemImage: "plus") { presetPickerPresented = true }
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
        } else {
            VStack(spacing: 0) {
                DesktopSettingsBackButton("服务商与模型") { request(.providerList) }
                Form {
                    providerConfiguration
                    if draft.authMode == .chatgptSiwc { siwcAuthentication }
                    if draft.authMode == .codexOAuth { codexAuthentication }
                    #if !AMBER_MAC_PREVIEW
                    if draft.authMode == .grokOAuth {
                        DesktopGrokAuthentication(providerID: editingID, baseURL: $draft.baseURL,
                            hasUnsavedChanges: hasUnsavedChanges, signedIn: $grokSignedIn)
                            .id(editingID)
                    }
                    #endif
                    models
                    if !draft.usesMagpie && !catalogRequest.models.isEmpty {
                        Section("可添加的模型") {
                            catalogPicker
                        }
                    }
                    if editingID != nil {
                        Section { Button("移除服务商…", role: .destructive) { confirmsDelete = true } }
                    }
                }.formStyle(.grouped).scrollContentBackground(.hidden)
                statusFooter
            }.disabled(deleting)
        }
    }

    private func gatewayAddress(_ path: WritableKeyPath<DesktopProviderConfiguration, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: path] ?? "" }, set: { draft[keyPath: path] = $0 })
    }

    private var providerConfiguration: some View {
        let preset = DesktopProviderPreset.matching(draft)
        return Section(editingID == nil ? "添加服务商" : "服务商配置") {
            TextField("名称", text: $draft.name, prompt: Text("例如：OpenAI / 本地模型")).accessibilityIdentifier("provider-name")
            if preset?.id == "openai" && (draft.authMode == .apiKey || draft.authMode == .chatgptSiwc) {
                LabeledContent("登录方式") {
                    DesktopSegmented(options: [(false, "API Key"), (true, "ChatGPT 套餐")], selection: Binding(
                        get: { draft.authMode == .chatgptSiwc },
                        set: { useSiwc in
                            draft.kind = .responses
                            draft.authMode = useSiwc ? .chatgptSiwc : .apiKey
                            draft.baseURL = DesktopChatGPTSIWCConstants.apiBaseURL
                        }))
                }
                Text(draft.authMode == .chatgptSiwc
                     ? "通过官方 Sign in with ChatGPT 使用你的 ChatGPT 订阅额度（公开 Responses API）。"
                     : "按调用量计费的 OpenAI API Key。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let preset, let plan = preset.plan {
                LabeledContent("计费方式") {
                    DesktopSegmented(options: [(false, "按量 API"), (true, preset.planTitle)], selection: Binding(
                        get: { draft.authMode == plan },
                        set: { usePlan in
                            draft.authMode = usePlan ? plan : .apiKey
                            draft.baseURL = usePlan ? (plan.planBaseURL ?? draft.baseURL) : preset.baseURL
                        }))
                }
                Text(draft.authMode == plan
                     ? "使用\(preset.planTitle)的订阅 Key 与专用地址，按套餐额度计费；可用模型以套餐为准。"
                     : "按调用量计费的普通 API Key。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            }
            if draft.authMode == .apiKey || draft.authMode.isPlan {
                if preset?.needsKey != false || preset?.allowsOptionalKey == true {
                    let isOptionalKey = preset?.allowsOptionalKey == true && preset?.needsKey == false
                    SecureField(
                        isOptionalKey ? "Gateway Key" : "API Key",
                        text: $apiKey,
                        prompt: Text(preset?.keyPlaceholder ?? "sk-…")
                    ).accessibilityIdentifier("provider-api-key")
                    if isOptionalKey && !draft.usesMagpie {
                        Text(DesktopSettings.isLoopbackEndpoint(draft.baseURL)
                             ? "本机回环地址可直接免 Key 使用；若连接局域网共享 Magpie，请在此填写 Gateway Key。"
                             : "当前为非本机地址，如目标 Magpie 开启了认证请填写 Gateway Key。")
                            .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let url = preset?.keyURL {
                        Link("获取 \(preset?.name ?? "") API Key", destination: url).font(.system(size: 12)).foregroundStyle(DesktopTheme.accent)
                    }
                }
            }
            if draft.usesMagpie {
                TextField("本机 / 局域网主地址", text: gatewayAddress(\.lanPrimaryURL), prompt: Text("http://127.0.0.1:3425/v1"))
                    .accessibilityIdentifier("provider-base-url")
                TextField("局域网备地址", text: gatewayAddress(\.lanBackupURL), prompt: Text("可选"))
                TextField("公网隧道地址", text: gatewayAddress(\.publicTunnelURL), prompt: Text("可选 · HTTPS"))
            } else if preset == nil || preset?.id == "custom" || advancedConnection {
                Picker("协议", selection: $draft.kind) {
                    ForEach(DesktopProviderKind.allCases) { Text($0.title).tag($0) }
                }
                TextField("API 地址", text: $draft.baseURL).accessibilityIdentifier("provider-base-url")
                    .disabled(draft.authMode.isPlan || draft.authMode == .chatgptSiwc)
                Picker("认证方式", selection: $draft.authMode) {
                    Text("API Key").tag(DesktopProviderAuthMode.apiKey)
                    if draft.kind == .responses { Text("ChatGPT 套餐登录（SIWC）").tag(DesktopProviderAuthMode.chatgptSiwc) }
                    if draft.kind == .responses { Text("ChatGPT / Codex 登录").tag(DesktopProviderAuthMode.codexOAuth) }
                    if draft.kind == .openAI { Text("Grok / xAI 登录").tag(DesktopProviderAuthMode.grokOAuth) }
                    if draft.authMode == .antigravityOAuth { Text("已有 Antigravity 登录").tag(DesktopProviderAuthMode.antigravityOAuth) }
                    if draft.authMode.isPlan { Text(preset?.planTitle ?? "编程套餐").tag(draft.authMode) }
                }
                Text("基础地址须使用 HTTPS；本机或局域网私有服务支持 HTTP 地址。认证方式与协议分别保存。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            } else {
                LabeledContent("接口") {
                    HStack(spacing: 8) {
                        Text("\(draft.kind.title) · \(draft.baseURL)").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("修改") { advancedConnection = true }.buttonStyle(.link).font(.system(size: 12))
                    }
                }
            }
            HStack {
                if draft.usesMagpie {
                    Button("测试并拉取模型") { fetchModels(testOnly: false) }.disabled(catalogRequest.isLoading)
                } else {
                    Button("获取模型列表") { fetchModels(testOnly: false) }
                    Button("测试模型生成") { fetchModels(testOnly: true) }.disabled(draft.selectedModel == nil)
                }
                if draft.usesMagpie && !catalogRequest.models.isEmpty {
                    Button("选择模型…") { catalogPresented = true }
                }
                if catalogRequest.isLoading {
                    ProgressView().controlSize(.small)
                    Button("取消") { catalogRequest.cancel() }.buttonStyle(.borderless)
                }
            }.disabled(credentialLoadFailed
                || (draft.authMode == .codexOAuth && (editingID == nil || login.account == nil))
                || (draft.authMode == .chatgptSiwc && (editingID == nil || siwcLogin.account == nil || siwcLogin.account?.planAvailable == false))
                || (draft.authMode == .grokOAuth && (editingID == nil || !grokSignedIn)))
            if let message = catalogRequest.status {
                statusText(message, failed: catalogRequest.failed)
                if draft.authMode == .chatgptSiwc, catalogRequest.failed,
                   let planError = DesktopSIWCError.planError(in: message),
                   planError == .usageLimitExceeded || planError == .usageUnavailable {
                    siwcManageUsageLink
                }
            }
        }
    }

    private var siwcManageUsageLink: some View {
        Link(destination: DesktopChatGPTSIWCConstants.usageSettingsURL) {
            HStack(alignment: .center, spacing: 3) {
                Text("Manage usage")
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(DesktopTheme.accent)
        }
        .fixedSize()
    }

    private var siwcAuthentication: some View {
        Section("Sign in with ChatGPT") {
            if let account = siwcLogin.account {
                let summary = [account.displayName, account.plan]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                HStack(alignment: .center, spacing: 8) {
                    Text("已登录")
                        .foregroundStyle(DesktopTheme.ink)
                        .fixedSize()
                    Spacer(minLength: 12)
                    Text(summary)
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(summary)
                    if account.planAvailable {
                        Text("Using ChatGPT plan")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesktopTheme.accentInk)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DesktopTheme.honeySoft, in: Capsule())
                            .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.5))
                            .fixedSize(horizontal: true, vertical: true)
                    } else {
                        Text("套餐不可用")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesktopTheme.danger)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DesktopTheme.danger.opacity(0.1), in: Capsule())
                            .overlay(Capsule().strokeBorder(DesktopTheme.danger.opacity(0.28), lineWidth: 0.5))
                            .fixedSize(horizontal: true, vertical: true)
                    }
                }
                if account.planAvailable {
                    HStack(alignment: .center, spacing: 8) {
                        siwcManageUsageLink
                        Spacer(minLength: 12)
                        if siwcLogin.isBusy {
                            ProgressView().controlSize(.small)
                            if siwcLoggingOut {
                                Text("正在退出…")
                                    .font(.system(size: 12))
                                    .foregroundStyle(DesktopTheme.inkSecondary)
                            }
                        } else {
                            Button("刷新模型列表") { fetchModels(testOnly: false) }
                                .disabled(editingID == nil || catalogRequest.isLoading)
                            Button("退出登录", action: logoutSIWC)
                                .disabled(editingID == nil)
                        }
                    }
                    .frame(minHeight: 28)
                } else {
                    Text("当前授权缺少 chatgpt.tokens.use.direct 权限，暂不可使用 ChatGPT 套餐额度。请重新授权或切换为 OpenAI API Key。")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .center, spacing: 8) {
                        if siwcLogin.isBusy {
                            ProgressView().controlSize(.small)
                            Text(siwcLoggingOut ? "正在退出…" : "等待浏览器回调…")
                                .font(.system(size: 12))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                            if !siwcLoggingOut {
                                Spacer(minLength: 8)
                                Button("取消登录") { siwcLogin.cancel() }
                            }
                        } else {
                            Button("Continue with ChatGPT") { startSIWCLogin() }
                                .buttonStyle(.desktopProminent)
                                .disabled(!canSave)
                            Button("切换为 API Key") {
                                draft.authMode = .apiKey
                                draft.baseURL = DesktopChatGPTSIWCConstants.apiBaseURL
                            }
                            Button("退出登录", action: logoutSIWC)
                                .disabled(editingID == nil)
                        }
                    }
                    .frame(minHeight: 28)
                }
            } else {
                Text("在系统浏览器完成官方 ChatGPT 登录，成功后将自动拉取可用模型。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .center, spacing: 8) {
                    if siwcLogin.isBusy {
                        ProgressView().controlSize(.small)
                        Text("等待浏览器回调…")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                        Spacer(minLength: 8)
                        Button("取消登录") { siwcLogin.cancel() }
                    } else {
                        Button("Continue with ChatGPT") { startSIWCLogin() }
                            .buttonStyle(.desktopProminent)
                            .disabled(!canSave)
                    }
                }
                .frame(minHeight: 28)
            }
            if let message = siwcLogin.status,
               !(siwcLogin.account?.planAvailable == false && message == DesktopSIWCError.planScopeUnavailable.localizedDescription) {
                statusText(message, failed: siwcLogin.failed)
            }
        }
    }

    private func logoutSIWC() {
        guard let id = editingID else { return }
        catalogRequest.cancel()
        siwcLoggingOut = true
        siwcLogin.logout(id)
    }

    private func startSIWCLogin() {
        let targetID: UUID
        if let existing = editingID, !hasUnsavedChanges {
            targetID = existing
        } else {
            guard save(), let savedID = editingID else { return }
            targetID = savedID
        }
        siwcLoggingOut = false
        siwcLogin.login(targetID) { account in
            if account.planAvailable && editingID == targetID && draft.authMode == .chatgptSiwc {
                fetchModels(testOnly: false)
            }
        }
    }

    private var codexAuthentication: some View {
        Section("ChatGPT / Codex 登录") {
            if let account = login.account {
                let label = [account.email, account.plan].compactMap { $0 }.joined(separator: " · ")
                LabeledContent("已登录", value: label.isEmpty ? "ChatGPT 账号" : label)
            }
            Text("先保存服务商，再获取登录码。Codex 使用 https://chatgpt.com/backend-api/codex；更换服务地址请先保存。")
                .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary).textSelection(.enabled)
            if draft.baseURL != "https://chatgpt.com/backend-api/codex" {
                Button("使用 Codex 服务地址") { draft.baseURL = "https://chatgpt.com/backend-api/codex" }
            }
            if let authorization = login.authorization {
                LabeledContent("设备码") {
                    Text(authorization.userCode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
                Link("在浏览器中打开登录页", destination: authorization.verificationURL)
            }
            HStack {
                if login.isBusy {
                    ProgressView().controlSize(.small)
                    Button("取消登录") { login.cancel() }
                } else {
                    Button(login.account == nil ? "获取登录码" : "重新登录") { if let id = editingID { login.login(id) } }
                        .disabled(editingID == nil || hasUnsavedChanges)
                }
                if login.account != nil || login.isBusy {
                    Button("退出登录") { if let id = editingID { login.logout(id) } }.disabled(editingID == nil)
                }
            }
            if hasUnsavedChanges { Text("保存当前配置后即可登录。模型可在登录后从目录添加。").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary) }
            if let message = login.status { statusText(message, failed: login.failed) }
        }
    }

    @ViewBuilder private var claudeCaching: some View {
        if draft.kind == .claude {
            Toggle("复用稳定的提示前缀（Claude prompt caching）", isOn: Binding(
                get: { draft.promptCaching },
                set: { draft.promptCaching = $0 }))
                .help("为系统提示、工具与历史插入 cache_control 断点；缓存写入按服务商价格计费，默认关闭。")
        }
    }

    private var models: some View {
        let preset = DesktopProviderPreset.matching(draft)
        return Section("模型") {
            if draft.models.isEmpty && !draft.usesMagpie {
                Text(draft.authMode == .chatgptSiwc
                     ? "完成 ChatGPT 登录后将自动拉取可用模型，也可点击上方「获取模型列表」或手动添加。"
                     : (preset?.needsKey == false
                        ? "点击上方「获取模型列表」即可自动发现可用路由组与模型；也可手动添加。"
                        : "填好地址和 API Key 后，点「获取模型列表」勾选要用的模型；服务商不提供列表时再手动添加。"))
                    .font(.system(size: 13)).foregroundStyle(DesktopTheme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                DesktopGroupedModelList(models: draft.models) { group, _ in
                    groupActions(group)
                } row: { model in
                    modelRow(model)
                }
                .id(draft.id)
                .alert(item: $groupToRemove) { group in
                    Alert(title: Text("移除「\(group.title)」全部 \(group.models.count) 个模型？"),
                          primaryButton: .destructive(Text("移除整组")) { removeModels(Set(group.models.map(\.id))) },
                          secondaryButton: .cancel(Text("取消")))
                }
            }
            claudeCaching
            Button("手动输入模型 ID", systemImage: "plus") {
                let model = DesktopModelConfiguration(modelID: "")
                draft.models.append(model); parameters[model.id] = ModelParameters(model)
                modelBeingEdited = model.id
                if draft.selectedModelID == nil { draft.selectedModelID = model.id }
            }
            if let id = modelBeingEdited, let model = draft.models.first(where: { $0.id == id }) {
                modelEditor(id: id, model: model)
            }
        }
    }

    @ViewBuilder private func groupActions(_ group: DesktopModelGroup<DesktopModelConfiguration>) -> some View {
        let visible = group.models.filter { !$0.hidden }.count
        let hide = visible > 0
        Text("\(visible)/\(group.models.count)").monospacedDigit().foregroundStyle(.secondary)
            .help("可见模型 / 全部模型")
        Button {
            let ids = Set(group.models.map(\.id))
            for index in draft.models.indices where ids.contains(draft.models[index].id) {
                draft.models[index].isHidden = hide
            }
        } label: { Image(systemName: hide ? "eye" : "eye.slash") }
            .buttonStyle(.borderless)
            .help(hide ? "隐藏整组" : "显示整组")
            .accessibilityLabel("\(hide ? "隐藏" : "显示")整组 \(group.title)")
        Button { groupToRemove = group } label: { Image(systemName: "trash") }
            .buttonStyle(.borderless).foregroundStyle(DesktopTheme.inkTertiary)
            .help("移除整组").accessibilityLabel("移除整组 \(group.title)")
    }

    private func modelRow(_ model: DesktopModelConfiguration) -> some View {
        HStack(spacing: 10) {
            Toggle("启用 \(model.displayName)", isOn: modelBinding(model.id, \.enabled, fallback: true))
                .labelsHidden().toggleStyle(.checkbox)
            Button { modelBeingEdited = model.id } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(model.displayName.isEmpty ? "新模型" : model.displayName).lineLimit(1)
                        if model.effectiveModelType != .chat {
                            Text(model.effectiveModelType.title)
                                .font(.caption).foregroundStyle(DesktopTheme.inkSecondary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(DesktopTheme.paperDeep, in: Capsule())
                        }
                        if model.isRoutingGroup {
                            routingGroupBadge(custom: model.isCustomRoutingGroup)
                        }
                    }
                    if !model.name.isEmpty { Text(model.modelID).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if draft.selectedModelID == model.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(DesktopTheme.accent).help("当前模型") }
            Button {
                modelBinding(model.id, \.isHidden, fallback: false).wrappedValue = !model.hidden
            } label: { Image(systemName: model.hidden ? "eye.slash" : "eye") }
                .buttonStyle(.borderless).foregroundStyle(DesktopTheme.inkSecondary)
                .help(model.hidden ? "显示模型" : "隐藏模型")
                .accessibilityLabel("\(model.hidden ? "显示" : "隐藏") \(model.displayName)")
            Button { removeModels([model.id]) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).foregroundStyle(DesktopTheme.inkTertiary)
                .help("移除模型").accessibilityLabel("移除 \(model.displayName)")
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(modelBeingEdited == model.id ? DesktopTheme.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private func modelEditor(id: UUID, model: DesktopModelConfiguration) -> some View {
        TextField("模型 ID", text: modelBinding(id, \.modelID, fallback: ""), prompt: Text("服务商提供的精确 ID")).accessibilityIdentifier("provider-model-id")
        TextField("显示名称", text: modelBinding(id, \.name, fallback: ""), prompt: Text("可留空"))
        let type = modelBinding(id, \.modelType, fallback: nil)
        Picker("模型类型", selection: Binding(
            get: { type.wrappedValue ?? model.effectiveModelType },
            set: { type.wrappedValue = $0 }
        )) {
            ForEach(DesktopModelType.allCases) { Text($0.title).tag($0) }
        }
        if model.effectiveModelType == .chat {
            TextField("上下文窗口", text: parameterBinding(id, \.context), prompt: Text("可留空，单位 token"))
            TextField("Temperature", text: parameterBinding(id, \.temperature), prompt: Text(draft.kind == .claude ? "默认，或 0–1" : "默认，或 0–2"))
            TextField("最大输出", text: parameterBinding(id, \.output), prompt: Text("可留空，单位 token"))
            let levels = DesktopThinkingPolicy.editorLevels(for: model, kind: draft.kind, providerName: draft.name,
                                                            baseURL: draft.baseURL, authMode: draft.authMode)
            if !levels.isEmpty {
                let reasoning = modelBinding(id, \.reasoning, fallback: .off)
                Picker("推理强度", selection: Binding(
                    get: { DesktopThinkingPolicy.coercedLevel(reasoning.wrappedValue, supported: levels, modelID: model.modelID) },
                    set: { reasoning.wrappedValue = $0 }
                )) {
                    ForEach(levels) { Text($0.title).tag($0) }
                }
            }
            let tools = modelBinding(id, \.supportsToolCall, fallback: nil)
            Toggle("支持工具调用", isOn: Binding(
                get: { tools.wrappedValue ?? true }, set: { tools.wrappedValue = $0 }
            )).toggleStyle(.checkbox)
        }
        if model.effectiveModelType != .embedding {
            VStack(alignment: .leading, spacing: 6) {
                Text("输入能力")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 6) {
                    ForEach(DesktopInputModality.allCases) { modality in
                        Toggle(modality.title, isOn: modalityBinding(id: id, modality: modality))
                            .toggleStyle(.checkbox)
                    }
                }
                Text("附件支持图片、视频和音频，按模型勾选的能力直传。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            .padding(.vertical, 2)
        }
        DisclosureGroup("自定义请求覆盖") {
            VStack(alignment: .leading, spacing: 8) {
                Text("请求头 · JSON 字符串字典").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                TextEditor(text: parameterBinding(id, \.headers)).font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 70, maxHeight: 140).desktopEditor().accessibilityLabel("自定义请求头 JSON")
                Text("请求体 · JSON 对象").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                TextEditor(text: parameterBinding(id, \.body)).font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 90, maxHeight: 180).desktopEditor().accessibilityLabel("自定义请求体 JSON")
                Text("留空使用默认值；填写后覆盖同名请求字段。覆盖会随模型配置备份；API Key 请使用上方钥匙串字段。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            }.padding(.top, 6)
        }
        if model.effectiveModelType == .chat {
            Button(draft.selectedModelID == id ? "当前模型" : "保存并使用此模型") {
                save(using: id)
            }.disabled(!model.enabled || !canSave)
        } else if model.effectiveModelType == .image {
            let current = settings.auxiliaryModelIDs[DesktopAuxiliaryModelTask.imageGeneration.rawValue] == id
            Button(current ? "默认生图模型" : "设为默认生图模型") {
                if save() {
                    settings.setAuxiliaryModel(id, for: .imageGeneration)
                    modelBeingEdited = id
                }
            }.disabled(current || !model.enabled || !canSave || model.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var catalogPicker: some View {
        DesktopCatalogPicker(models: catalogRequest.models, provider: draft) { selectedModels in
            draft.models.removeAll { $0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let editing = modelBeingEdited, !draft.models.contains(where: { $0.id == editing }) { modelBeingEdited = nil }
            let previous = Set(draft.models.map(\.id))
            draft.models = DesktopModelCatalogMerge.merge(selectedModels, into: draft.models)
            for model in draft.models where !previous.contains(model.id) { parameters[model.id] = ModelParameters(model) }
            draft.repairChatSelection()
            if modelBeingEdited == nil { modelBeingEdited = draft.selectedModelID ?? draft.models.first?.id }
            catalogPresented = false
            catalogRequest.cancel()
        }
    }

    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let status {
                HStack(alignment: .top) {
                    statusText(status, failed: failed)
                    if credentialLoadFailed { Button("重新读取") { load(editingID) }.buttonStyle(.borderless) }
                }
            }
            HStack {
                Text(hasUnsavedChanges ? "有未保存的修改" : "凭证仅保存到系统钥匙串").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                Spacer()
                Button("保存配置") { save() }.buttonStyle(.desktopProminent).disabled(!canSave)
                    .keyboardShortcut("s", modifiers: .command).accessibilityIdentifier("save-provider")
            }
        }.padding(.horizontal, 22).padding(.vertical, 16)
    }

    private var general: some View {
        Form {
            Section("外观与输入") {
                Picker("主题", selection: $settings.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                Picker("发送快捷键", selection: $settings.sendShortcut) {
                    ForEach(settings.sendShortcut.choices, id: \.self) { Text($0.title).tag($0) }
                }
                DesktopSettingsRow("系统提示词", icon: "text.alignleft", value: settings.systemPrompt.isEmpty ? "未设置" : "编辑") {
                    promptDraft = settings.systemPrompt
                    editingPrompt = true
                }
            }
            DesktopCollabPreferences(defaults: settings.defaults)
            Section("聊天显示") {
                Picker("回复呈现方式", selection: $settings.replyDeliveryMode) {
                    ForEach(DesktopReplyDeliveryMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.help(settings.replyDeliveryMode.detail)
                Picker("字体", selection: $settings.messageFontFamily) {
                    ForEach(DesktopMessageFontFamily.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("字号") {
                    HStack {
                        Slider(value: $settings.messageFontSize, in: 12...22, step: 1).frame(maxWidth: 220)
                        Text("\(Int(settings.messageFontSize)) pt").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                TextField("助手称呼", text: $settings.assistantName, prompt: Text("Amber"))
                TextField("用户昵称", text: $settings.userNickname, prompt: Text("你"))
                Picker("思考过程", selection: $settings.thinkingDisplayMode) {
                    ForEach(DesktopThinkingDisplayMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.help(settings.thinkingDisplayMode.detail)
                if settings.thinkingDisplayMode == .collapsed {
                    Toggle("思考时自动展开", isOn: $settings.autoExpandThinking)
                        .help("开始作答后自动收起")
                }
                Toggle("生成时自动跟随", isOn: $settings.automaticallyFollowGeneration)
                    .help("只在对话底部跟随，阅读历史时保持位置")
                DisclosureGroup("更多对话选项") {
                    Toggle("在对话中隐藏工具调用", isOn: $settings.hidesToolCalls)
                        .help("工具调用和结果仍保存在会话和完整导出中")
                    Toggle("启用智能 UI 任务卡", isOn: $settings.intelligentUIEnabled)
                    Toggle("每轮附带当前时间", isOn: $settings.injectCurrentTimePerTurn)
                        .help("附带本机日期、时间、星期与时区，不写入历史记录")
                }
            }
            Section("长程任务") {
                Picker("工具轮数上限", selection: $settings.agentToolRoundLimit) {
                    ForEach(DesktopAgentRunLimits.roundOptions, id: \.self) { Text("\($0) 轮").tag($0) }
                }
                Picker("运行时长上限", selection: $settings.agentRunMinutes) {
                    ForEach(DesktopAgentRunLimits.minuteOptions, id: \.self) { minutes in
                        Text(minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟").tag(minutes)
                    }
                }
                Text("一轮 = 一次模型往返 + 一批工具调用（可并行多个工具）。长程任务按轮数与运行时长双重兜底，到任一条就停止，已收到的结果保留在会话里；中途审批也占用轮数，因此长任务建议保留较大值。")
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            }
            if let notifications {
                Section("任务通知") {
                    Toggle("完成或失败时通知", isOn: Binding(get: { settings.notificationsEnabled }, set: { enabled in
                        Task { await notifications.setEnabled(enabled) }
                    })).disabled(notifications.isRequestingAuthorization)
                    if notifications.isRequestingAuthorization { ProgressView().controlSize(.small) }
                    if let message = notifications.authorizationMessage {
                        Text(message).font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    if let error = notifications.lastDeliveryError {
                        Text(error).font(.system(size: 12)).foregroundStyle(DesktopTheme.accent)
                    }
                    Text("默认关闭。启用后会向系统请求权限；通知不包含会话内容。")
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                }.task { await notifications.refreshAuthorization() }
            }
            if let backgroundMode {
                Section("后台运行") {
                    #if !AMBER_MAC_PREVIEW && canImport(Shared)
                    if let autonomy = syncWorkspace?.autonomy { DesktopAutonomyControls(autonomy: autonomy) }
                    #endif
                    Toggle("关闭窗口后继续在菜单栏运行", isOn: Binding(get: { backgroundMode.keepRunningOnClose },
                        set: { backgroundMode.setKeepsRunning($0) }))
                    Toggle("启动时静默后台运行（不弹出主窗口）", isOn: Binding(get: { backgroundMode.silentLaunch },
                        set: { backgroundMode.setSilentLaunch($0) }))
                    Toggle("登录时启动", isOn: Binding(get: { backgroundMode.launchAtLogin },
                        set: { backgroundMode.setLaunchAtLogin($0) }))
                    if let message = backgroundMode.loginItemMessage {
                        Text(message).font(.system(size: 12)).foregroundStyle(DesktopTheme.accent)
                    }
                    Text("定时任务只在 Amber 运行时执行。有启用中的定时任务时默认留在菜单栏；Mac 睡眠时不会运行，醒来后按任务设置补跑。")
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                }.onAppear { backgroundMode.refreshLoginItem() }
            }
            if let syncWorkspace {
                Section("工作区") {
                    LabeledContent("默认工作区") {
                        HStack {
                            Text(syncWorkspace.defaultWorkspaceFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "未设置")
                                .lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(syncWorkspace.defaultWorkspaceFolder == nil ? DesktopTheme.inkTertiary : DesktopTheme.ink)
                            Button("选择…") { chooseDefaultWorkspace(syncWorkspace) }
                            if syncWorkspace.defaultWorkspaceFolder != nil {
                                Button("清除") { syncWorkspace.setDefaultWorkspaceFolder(nil) }
                            }
                        }
                    }
                    Text("新会话首次保存文件时会按标题建立子文件夹，已有文件不会移动。")
                        .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
            if let onOpenStorage {
                Section("存储") {
                    DesktopSettingsRow("存储用量", icon: "internaldrive", action: onOpenStorage)
                }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private func chooseDefaultWorkspace(_ workspace: DesktopWorkspace) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择默认工作区。每个新会话会在其中使用一个子文件夹。"
        if panel.runModal() == .OK, let url = panel.url { workspace.setDefaultWorkspaceFolder(url) }
    }

    private func statusText(_ message: String, failed: Bool) -> some View {
        Label(message, systemImage: failed ? "exclamationmark.circle" : "info.circle")
            .font(.system(size: 13)).foregroundStyle(failed ? DesktopTheme.danger : DesktopTheme.inkTertiary)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
    private func exportRecoverySettings() {
        guard let data = settings.unreadableSettingsRecoveryData() else {
            recoveryExportMessage = "恢复副本不存在。"
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "amber-settings-recovery.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            recoveryExportMessage = "已导出原始设置数据。"
        } catch {
            recoveryExportMessage = "导出失败：\(error.localizedDescription)"
        }
    }
    private func modelBinding<Value>(_ id: UUID, _ path: WritableKeyPath<DesktopModelConfiguration, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { draft.models.first(where: { $0.id == id })?[keyPath: path] ?? fallback }, set: { value in
            if let index = draft.models.firstIndex(where: { $0.id == id }) { draft.models[index][keyPath: path] = value }
        })
    }

    private func modalityBinding(id: UUID, modality: DesktopInputModality) -> Binding<Bool> {
        Binding(
            get: {
                draft.models.first(where: { $0.id == id })?.effectiveInputModalities.contains(modality) ?? (modality == .text)
            },
            set: { enabled in
                guard let index = draft.models.firstIndex(where: { $0.id == id }) else { return }
                var current = draft.models[index].effectiveInputModalities
                if enabled {
                    current.insert(modality)
                } else {
                    current.remove(modality)
                }
                if current.isEmpty { current.insert(.text) }
                let ordered = DesktopInputModality.allCases.filter { current.contains($0) }
                draft.models[index].inputModalities = ordered
                draft.models[index].supportsVision = current.contains(.image)
            }
        )
    }
    private func parameterBinding(_ id: UUID, _ path: WritableKeyPath<ModelParameters, String>) -> Binding<String> {
        Binding(get: { parameters[id]?[keyPath: path] ?? "" }, set: { value in
            guard var fields = parameters[id] else { return }
            fields[keyPath: path] = value; parameters[id] = fields
        })
    }
    private func configuredDraft() throws -> DesktopProviderConfiguration {
        var value = draft
        // A row added by「手动添加模型」and never filled carries no meaning; drop it rather than block saving.
        value.models.removeAll { $0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        value.repairChatSelection()
        for index in value.models.indices {
            guard let fields = parameters[value.models[index].id] else { continue }
            func integer(_ input: String, label: String) throws -> Int? {
                let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { return nil }
                guard let number = Int(text) else { throw DesktopRuntimeError.message("\(label)须为正整数。") }
                return number
            }
            if value.models[index].effectiveModelType == .chat {
                value.models[index].contextWindowTokens = try integer(fields.context, label: "上下文窗口")
                value.models[index].maxOutputTokens = try integer(fields.output, label: "最大输出")
                let temperature = fields.temperature.trimmingCharacters(in: .whitespacesAndNewlines)
                if temperature.isEmpty { value.models[index].temperature = nil }
                else if let number = Double(temperature) { value.models[index].temperature = number }
                else { throw DesktopRuntimeError.message("Temperature 须为数字。") }
            }
            let headers = fields.headers.trimmingCharacters(in: .whitespacesAndNewlines)
            if headers.isEmpty { value.models[index].customHeaders = [:] }
            else if let data = headers.data(using: .utf8),
                    let object = try? JSONSerialization.jsonObject(with: data),
                    let headers = object as? [String: String] { value.models[index].customHeaders = headers }
            else { throw DesktopRuntimeError.message("自定义请求头须为 JSON 字符串字典。") }
            value.models[index].customBody = fields.body
        }
        return value
    }
    private func removeModels(_ ids: Set<UUID>) {
        draft.models.removeAll { ids.contains($0.id) }
        for id in ids { parameters[id] = nil }
        draft.repairChatSelection()
        if let editing = modelBeingEdited, ids.contains(editing) { modelBeingEdited = nil }
    }
    private func clearSavedStatus() {
        if hasUnsavedChanges && !credentialLoadFailed { status = nil; failed = false }
    }
    private func invalidateModelTest() {
        if catalogRequest.isTestingConnection { catalogRequest.cancel() }
    }
    private func request(_ destination: Destination) {
        guard !deleting else { return }
        if case .provider(let id) = destination, showingProvider, id == editingID, id != nil { return }
        if case .tab(let value) = destination, value == tab { return }
        if hasUnsavedChanges { pendingDestination = destination; confirmsSwitch = true }
        else { apply(destination) }
    }
    private func apply(_ destination: Destination) {
        pendingDestination = nil
        switch destination {
        case .preset(let preset, let usePlan):
            showingProvider = true
            load(nil)
            draft = preset.configuration(plan: usePlan)
            advancedConnection = preset.id == "custom"
            savedDraft = nil
        case .provider(let id):
            showingProvider = true
            load(id)
            advancedConnection = false
        case .providerList:
            showingProvider = false
            load(nil)
        case .tab(let value):
            if showingProvider { showingProvider = false; load(nil) }
            tab = value
        }
    }
    private func load(_ id: UUID?) {
        catalogRequest.cancel()
        editingID = id
        draft = settings.providers.first(where: { $0.id == id }) ?? Self.emptyProvider()
        if draft.usesMagpie {
            draft.isMagpieGateway = true
            if draft.lanPrimaryURL == nil && draft.lanBackupURL == nil && draft.publicTunnelURL == nil {
                draft.lanPrimaryURL = draft.baseURL
            }
        }
        // The first-run template carries one empty model slot; models come from「获取模型列表」, so hide it.
        draft.models.removeAll { $0.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        draft.repairChatSelection()
        status = nil; failed = false; credentialLoadFailed = false; apiKey = ""
        if let id {
            do { apiKey = try settings.apiKey(for: id) }
            catch { credentialLoadFailed = true; status = error.localizedDescription; failed = true }
        }
        parameters = Dictionary(uniqueKeysWithValues: draft.models.map { ($0.id, ModelParameters($0)) })
        modelBeingEdited = draft.selectedModel?.id ?? draft.models.first?.id
        savedDraft = draft; savedKey = apiKey; savedParameters = parameters
        login.selectProvider(id)
        siwcLoggingOut = false
        siwcLogin.selectProvider(id)
        #if !AMBER_MAC_PREVIEW
        grokSignedIn = id.map { IOSGrokOAuthAuthStore.load(providerId: $0.uuidString.lowercased()) != nil } ?? false
        #endif
    }
    @discardableResult private func save(using modelID: UUID? = nil) -> Bool {
        do {
            var value = try configuredDraft()
            if let modelID { value.selectedModelID = modelID }
            try settings.saveProvider(value, apiKey: apiKey, editing: modelID == nil ? savedDraft : nil)
            if let modelID { settings.selectModel(modelID) }
            load(value.id)
            status = "已保存"; failed = false
            return !credentialLoadFailed
        } catch { status = error.localizedDescription; failed = true; return false }
    }
    private func fetchModels(testOnly: Bool) {
        do {
            let value: DesktopProviderConfiguration
            if testOnly { value = try configuredDraft() } else { value = draft }
            if value.usesMagpie { _ = try DesktopMagpieRoutes(value, key: apiKey) }
            else { try DesktopSettings.validateEndpoint(value.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if testOnly {
                guard let model = value.selectedModel else { throw DesktopRuntimeError.message("请先添加并启用一个模型。") }
                _ = try model.validated(for: value.kind)
            }
            catalogRequest.fetch(configuration: value, apiKey: apiKey, catalog: catalog, testOnly: testOnly)
        } catch { status = error.localizedDescription; failed = true }
    }
    private func deleteProvider() {
        guard let id = editingID else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await login.removeCredentials(id)
                var revocationWarning: String?
                do { try await siwcLogin.removeCredentials(id) }
                catch DesktopSIWCError.revocationUnconfirmed { revocationWarning = DesktopSIWCError.revocationUnconfirmed.localizedDescription }
                try settings.deleteProvider(id)
                apply(.providerList)
                if let revocationWarning { status = revocationWarning; failed = true }
            } catch { status = "移除服务商失败，请解锁钥匙串后重试。"; failed = true }
        }
    }
    private static func emptyProvider() -> DesktopProviderConfiguration {
        DesktopProviderConfiguration(name: "", kind: .openAI, baseURL: DesktopProviderKind.openAI.defaultBaseURL, models: [])
    }
}

private struct DesktopSIWCWelcomeSheet: View {
    let appearance: String
    let onAcknowledge: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Using ChatGPT plan")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(DesktopTheme.accentInk)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(DesktopTheme.honeySoft, in: Capsule())
            .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.5))

            Text("You're using your ChatGPT plan")
                .font(DesktopTheme.serif(size: 20, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
                .fixedSize(horizontal: false, vertical: true)

            Text("Amber will send OpenAI Responses requests using your ChatGPT subscription plan. You can check or manage your usage anytime at chatgpt.com/settings/usage.")
                .font(.system(size: 13))
                .foregroundStyle(DesktopTheme.inkSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(height: 1)
                .padding(.top, 4)

            HStack(alignment: .center, spacing: 12) {
                Link(destination: DesktopChatGPTSIWCConstants.usageSettingsURL) {
                    HStack(alignment: .center, spacing: 3) {
                        Text("Manage usage")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.accent)
                }
                .fixedSize()
                Spacer()
                Button("Got it", action: onAcknowledge)
                    .buttonStyle(.desktopProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .background(DesktopTheme.paper)
        .tint(DesktopTheme.accent)
        .preferredColorScheme(DesktopTheme.colorScheme(for: appearance))
        .onExitCommand(perform: onAcknowledge)
    }
}

#if !AMBER_MAC_PREVIEW
/// Grok (SpaceXAI OAuth) section; reuses the iOS PKCE + loopback login model and mirrors the Codex section layout.
private struct DesktopGrokAuthentication: View {
    let providerID: UUID?
    @Binding var baseURL: String
    let hasUnsavedChanges: Bool
    @Binding var signedIn: Bool
    @StateObject private var model: GrokWebLoginModel

    init(providerID: UUID?, baseURL: Binding<String>, hasUnsavedChanges: Bool, signedIn: Binding<Bool>) {
        self.providerID = providerID
        _baseURL = baseURL
        self.hasUnsavedChanges = hasUnsavedChanges
        _signedIn = signedIn
        _model = StateObject(wrappedValue: GrokWebLoginModel(
            providerId: providerID?.uuidString.lowercased() ?? "unsaved", providerBackup: nil))
    }

    private var isBusy: Bool {
        switch model.phase {
        case .requesting, .awaitingAuthorization, .signingIn: true
        default: false
        }
    }

    var body: some View {
        Section("Grok / xAI 登录") {
            if case .signedIn(let email) = model.phase {
                LabeledContent("已登录", value: email.flatMap { $0.isEmpty ? nil : $0 } ?? "Grok 账号")
            }
            Text("先保存服务商，再在浏览器完成 xAI 授权。Grok 登录使用 \(IOSGrokOAuthConstants.cliProxyBaseUrl)，无需 API Key。")
                .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary).textSelection(.enabled)
            if baseURL != IOSGrokOAuthConstants.cliProxyBaseUrl {
                Button("使用 Grok 服务地址") { baseURL = IOSGrokOAuthConstants.cliProxyBaseUrl }
            }
            HStack {
                if isBusy {
                    ProgressView().controlSize(.small)
                    Button("取消登录") { model.cancelLogin() }
                } else {
                    Button(model.isSignedIn ? "重新登录" : "登录") {
                        model.startLogin { signedIn = true }
                    }.disabled(providerID == nil || hasUnsavedChanges)
                }
                if model.isSignedIn || isBusy {
                    Button("退出登录") { model.logout { _ in signedIn = false } }.disabled(providerID == nil)
                }
            }
            if hasUnsavedChanges { Text("保存当前配置后即可登录。模型可在登录后从目录添加。").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary) }
            switch model.phase {
            case .awaitingAuthorization: statusText("在浏览器完成登录后，此处会自动更新。", failed: false)
            case .failed(let message): statusText(message, failed: true)
            default: EmptyView()
            }
        }
        .onDisappear { model.cancelLogin() }
    }

    private func statusText(_ message: String, failed: Bool) -> some View {
        Label(message, systemImage: failed ? "exclamationmark.circle" : "info.circle")
            .font(.system(size: 13)).foregroundStyle(failed ? DesktopTheme.danger : DesktopTheme.inkTertiary)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}
#endif

private struct DesktopCatalogPicker: View {
    let models: [DesktopCatalogModel]
    let provider: DesktopProviderConfiguration
    let add: ([DesktopCatalogModel]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedCatalogIDs: Set<String>

    init(models: [DesktopCatalogModel], provider: DesktopProviderConfiguration, add: @escaping ([DesktopCatalogModel]) -> Void) {
        self.models = models
        self.provider = provider
        self.add = add
        _selectedCatalogIDs = State(initialValue: DesktopCatalogModel.initialSelection(models, for: provider))
    }

    var body: some View {
        if provider.usesMagpie {
            VStack(alignment: .leading, spacing: 14) {
                Text("选择要添加的模型").font(.headline)
                ScrollView { catalogList.padding(.trailing, 6) }
                Divider()
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    addSelectedButton.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(width: 520, height: 510)
            .background(DesktopTheme.paper).tint(DesktopTheme.accent)
        } else {
            catalogList
            addSelectedButton
        }
    }

    private var catalogList: some View {
        let existing = Set(provider.models.map(\.modelID))
        return DesktopGroupedModelList(models: models) { _, matches in
            let available = Set(matches.map(\.id)).subtracting(existing)
            if available.isEmpty {
                Text("已添加").foregroundStyle(.secondary)
            } else {
                let selected = available.intersection(selectedCatalogIDs).count
                let all = selected == available.count
                Text("\(selected)/\(available.count)").monospacedDigit().foregroundStyle(.secondary)
                Button(all ? "取消全选" : "全选") {
                    if all { selectedCatalogIDs.subtract(available) }
                    else { selectedCatalogIDs.formUnion(available) }
                }.buttonStyle(.plain).foregroundStyle(DesktopTheme.accentInk)
            }
        } row: { model in
            catalogModelRow(model, alreadyAdded: existing.contains(model.id))
        }
    }

    private var addSelectedButton: some View {
        Button("添加所选模型（\(selectedCatalogIDs.count)）") {
            add(models.filter { selectedCatalogIDs.contains($0.id) })
        }.disabled(selectedCatalogIDs.isEmpty)
    }

    private func catalogModelRow(_ model: DesktopCatalogModel, alreadyAdded: Bool) -> some View {
        return Toggle(isOn: Binding(get: { selectedCatalogIDs.contains(model.id) }, set: {
            if $0 { selectedCatalogIDs.insert(model.id) } else { selectedCatalogIDs.remove(model.id) }
        })) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(model.displayName).lineLimit(1)
                        if model.isRoutingGroup {
                            routingGroupBadge(custom: model.isCustomRoutingGroup)
                        }
                    }
                    let subtitle = [
                        model.displayName != model.modelID ? model.modelID : nil,
                        model.metadataBadgeSummary,
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if alreadyAdded {
                    Spacer()
                    Text("已添加").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
        }.toggleStyle(.checkbox).disabled(alreadyAdded)
    }
}

private func routingGroupBadge(custom: Bool) -> some View {
    Text(custom ? "路由组" : "智能路由")
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(DesktopTheme.accentInk)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(DesktopTheme.honeySoft, in: Capsule())
        .overlay(Capsule().strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.5))
        .fixedSize()
}

struct DesktopDefaultModelRows: View {
    @Environment(\.colorScheme) private var colorScheme
    let settings: DesktopSettings
    @Binding var isExpanded: Bool

    static let auxiliaryTasks = DesktopAuxiliaryModelTask.allCases.filter { $0 != .voice }

    var body: some View {
        VStack(spacing: 0) {
            modelRow(nil)
            Divider()
            modelRow(.voice)
            Divider()
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .frame(width: 10)
                    Text("辅助模型").fontWeight(.medium)
                    Spacer()
                    if !isExpanded {
                        Text("\(Self.auxiliaryTasks.count) 项").font(.caption).foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("辅助模型")
            .accessibilityValue(isExpanded ? "已展开" : "已收起，\(Self.auxiliaryTasks.count) 项")
            .accessibilityIdentifier("settings.auxiliaryModels")
            if isExpanded {
                ForEach(Self.auxiliaryTasks) { task in
                    Divider()
                    modelRow(task)
                }
            }
        }
    }

    func selection(for task: DesktopAuxiliaryModelTask?) -> Binding<UUID?> {
        Binding {
            if let task { settings.auxiliaryModelIDs[task.rawValue] } else { settings.selectedModelID }
        } set: { id in
            if let task { settings.setAuxiliaryModel(id, for: task) }
            else if let id { settings.selectModel(id) }
        }
    }

    func effort(for task: DesktopAuxiliaryModelTask) -> Binding<DesktopReasoningLevel?> {
        Binding(get: { settings.auxiliaryLevel(for: task) }, set: { settings.setAuxiliaryLevel($0, for: task) })
    }

    private func modelRow(_ task: DesktopAuxiliaryModelTask?) -> some View {
        let title = task?.title ?? "对话模型"
        let binding = selection(for: task)
        let id = binding.wrappedValue
        let choices = settings.modelSelections(including: id, type: task == .imageGeneration ? .image : .chat,
                                               requiringTools: task == .automation)
        let placeholder = task == nil || task == .imageGeneration ? "未配置"
            : task == .vision ? "不自动回退"
            : task == .approvalReview ? "跟随运行模型"
            : "跟随聊天模型"
        let levels = task.map { settings.thinkingLevels(for: $0) } ?? []
        let current = choices.first { $0.id == id }
        let approvalUnavailable = task == .approvalReview && id != nil && current == nil
        let empty = task == .imageGeneration && choices.isEmpty ? "请先在服务商中启用生图模型"
            : approvalUnavailable ? "指定模型不可用（转人工确认）"
            : placeholder
        let value = current.map { "\($0.providerName) · \($0.modelName)" } ?? empty
        let helpText: String
        if task == .approvalReview, approvalUnavailable {
            helpText = "已指定的审批模型已停用或删除，无人值守代我审批将转人工确认，直到改回「跟随运行模型」或重选可用模型。"
        } else if task == .approvalReview, let current {
            helpText = "独立审批模型：\(value)（工具参数会发给 \(current.providerName)，不同于任务执行模型时亦然）"
        } else {
            helpText = value
        }
        let crossProviderHint: String? = (task == .approvalReview && current != nil && current?.providerID != settings.selectedProviderID)
            ? "工具参数将发往 \(current!.providerName)" : nil
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 14) {
                Text(title)
                    .padding(.leading, task == nil || task == .voice ? 0 : 17)
                    .frame(width: 122, alignment: .leading)
                Menu {
                    Picker(title, selection: binding) {
                        if task != nil || id == nil { Text(placeholder).tag(nil as UUID?) }
                        ForEach(choices) { model in
                            Text("\(model.providerName) · \(model.modelName)").tag(Optional(model.id))
                        }
                    }.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: value)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(approvalUnavailable ? DesktopTheme.danger : (current == nil ? DesktopTheme.inkSecondary : DesktopTheme.accent))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DesktopTheme.field.opacity(0.7), in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        if colorScheme == .light {
                            RoundedRectangle(cornerRadius: 7).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel(title).accessibilityValue(value)
                .help(helpText)
                if let task, !levels.isEmpty {
                    thinkingMenu(task, levels: levels).frame(width: 124)
                } else {
                    Color.clear.frame(width: 124, height: 0)
                }
            }
            if let crossProviderHint {
                Text(crossProviderHint)
                    .font(.system(size: 11))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .padding(.leading, 136)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private func thinkingMenu(_ task: DesktopAuxiliaryModelTask, levels: [DesktopReasoningLevel]) -> some View {
        let binding = effort(for: task)
        let value = binding.wrappedValue?.title ?? "跟随聊天"
        return Menu {
            Picker("思考等级", selection: binding) {
                Text("跟随聊天").tag(nil as DesktopReasoningLevel?)
                ForEach(levels) { Text($0.title).tag(Optional($0)) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Text("思考").font(.system(size: 11)).foregroundStyle(DesktopTheme.inkTertiary)
                Text(value).font(.system(size: 12, weight: .medium)).foregroundStyle(DesktopTheme.accentInk)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium)).foregroundStyle(DesktopTheme.accentInk)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(DesktopTheme.honeySoft, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("\(task.title)思考等级").accessibilityValue(value)
        .help("\(task.title)思考等级")
    }
}

struct DesktopSettingsRow: View {
    let title: String
    let icon: String
    let value: String
    let action: () -> Void

    init(_ title: String, icon: String, value: String = "", action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.value = value
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(DesktopTheme.accent).frame(width: 18)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !value.isEmpty { Text(value).foregroundStyle(.secondary).lineLimit(1) }
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 26).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct DesktopSettingsBackButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, systemImage: "chevron.left", action: action)
            .buttonStyle(.borderless).keyboardShortcut("[", modifiers: .command)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.top, 12)
    }
}

struct DesktopMacUIDecisionSection: View {
    @Bindable var decision: DesktopMacUIDecision
    @State private var key = ""
    @State private var error: String?
    @State private var modelDraft = ""
    @State private var endpointDraft: String?
    @State private var endpointError: String?
    @FocusState private var editingEndpoint: Bool

    var body: some View {
        Section("桌面操作决策") {
            Picker("模式", selection: $decision.mode) {
                ForEach(IOSJevMode.allCases) { mode in
                    Text(mode == .shadow ? "仅观察" : mode.displayName).tag(mode)
                }
            }
            Picker("供应商", selection: Binding(get: { decision.provider }, set: { style in
                if commitEndpoint() { decision.provider = style }
            })) {
                ForEach(IOSJevAPIStyle.allCases) { Text($0.displayName).tag($0) }
            }
            let endpoint = decision.resolvedEndpoint
            TextField("接口地址", text: Binding(
                get: { endpointDraft ?? endpoint?.absoluteString ?? "" },
                set: { endpointDraft = $0; endpointError = nil }
            ), prompt: Text("域名或完整网址"))
                .autocorrectionDisabled()
                .focused($editingEndpoint)
                .onSubmit { commitEndpoint() }
                .onChange(of: editingEndpoint) { _, editing in if !editing { commitEndpoint() } }
                .help("清空恢复默认地址")
            if let endpointError {
                Text(endpointError).font(.caption).foregroundStyle(.red)
            } else if endpoint == nil && endpointDraft == nil {
                Text(IOSJevSettings.missingWorkspace).font(.caption).foregroundStyle(.secondary)
            }
            TextField("模型", text: $modelDraft, prompt: Text(decision.provider.modelPlaceholder))
                .onChange(of: modelDraft) { _, value in
                    if DesktopMacUIDecision.validModel(value) { decision.model = value }
                }
                .onChange(of: decision.model, initial: true) { _, value in modelDraft = value }
            HStack {
                SecureField("API Key", text: $key, prompt: Text(decision.provider.keyPlaceholder))
                Button("保存") { save(key) }.disabled(key.isEmpty)
                if decision.hasKey { Button("移除") { save("") } }
            }
            if let error { Text(error).foregroundStyle(.red) }
            Toggle("允许发送任务与桌面控件", isOn: $decision.controls)
            Toggle("允许发送遮罩后的窗口截图", isOn: $decision.screenshots)
                .disabled(!decision.controls || !decision.provider.supportsImages)
        }
        .onChange(of: decision.provider) { _, _ in
            key = ""; error = nil; modelDraft = decision.model
            endpointDraft = nil; endpointError = nil
        }
    }

    @discardableResult private func commitEndpoint() -> Bool {
        guard let endpointDraft else { return true }
        do {
            try decision.setEndpoint(endpointDraft, for: decision.provider)
            self.endpointDraft = nil
            endpointError = nil
            return true
        } catch {
            endpointError = error.localizedDescription
            return false
        }
    }

    private func save(_ value: String) {
        do { try decision.saveKey(value); key = ""; error = nil }
        catch { self.error = error.localizedDescription }
    }
}

#if !AMBER_MAC_PREVIEW && canImport(Shared)
private struct DesktopAutonomyControls: View {
    let autonomy: DesktopAutonomy
    @State private var confirming = false
    @State private var panelVisible = false
    @State private var panel = AutonomyPanelSnapshot(paused: false)
    @State private var field = "dailyRuns"
    @State private var value = AutonomyBudget().dailyRuns

    private var suggestion: Int? {
        field == "contactCooldownMinutes" ? AutonomyState.suggestedContactMinutes : autonomy.store.state.budget.values[field]
    }

    var body: some View {
        Toggle("本机自主运行", isOn: Binding(get: { autonomy.enabled }, set: { enabled in
            if enabled { confirming = true }
            else { Task { await autonomy.control(.disable) } }
        }))
        .disabled(autonomy.store.error != nil)
        .confirmationDialog("允许主助手在这台 Mac 上静默运行？", isPresented: $confirming) {
            Button("确认使用已有权益并开启") { Task { await autonomy.enable() } }
        } message: {
            Text("允许将人设、主聊正文和可追溯记忆按需交给 \(autonomy.destinationLabel ?? "主聊天模型") 处理。请确认该模型无需额外付费。用量建议可临时超出或调整。你可以锁定限制，反馈可用于本机场景试用，随时可撤回。留言与接续另行授权。")
        }
        if autonomy.enabled || autonomy.store.state.binding != nil {
            HStack {
                Button("自主活动…") { panelVisible = true }
                if autonomy.running || autonomy.store.state.pendingWork != nil {
                    Button(autonomy.running ? "停止本次" : "停止协作") { Task { await autonomy.control(.stop) } }
                }
            }
            .sheet(isPresented: $panelVisible) {
                VStack {
                    DesktopAutonomyPanelView(snapshot: panel,
                        onPause: { Task { await autonomy.control(.disable); panel = await autonomy.panel() } },
                        onClear: { Task { await autonomy.control(.clear); panel = await autonomy.panel() } },
                        onForget: { item in Task { await autonomy.forget(item); panel = await autonomy.panel() } },
                        onRollback: { id in Task {
                            await autonomy.rollback(id: id)
                            panel = await autonomy.panel()
                        } })
                    Button("完成") { panelVisible = false }.keyboardShortcut(.defaultAction).padding(.bottom)
                }.frame(width: 510, height: 560)
                .task(id: autonomy.store.state.serial) { panel = await autonomy.panel() }
            }
        }
        if autonomy.enabled {
            DisclosureGroup("自主运行权限") {
                ForEach(AutonomyGrant.allCases, id: \.self) { grant in
                    Toggle(grant.title, isOn: Binding(get: { autonomy.permits(grant) },
                        set: { autonomy.setGrant(grant, allowed: $0) }))
                    if grant == .delegation {
                        Toggle("跨端协作代我审批", isOn: Binding(
                            get: { autonomy.delegatedApprovalEnabled },
                            set: { autonomy.setDelegatedApproval($0) }
                        ))
                        .disabled(!autonomy.permits(.delegation))
                    }
                    if grant == .continuation {
                        Text("共享工作笔记可由当前主聊模型接续；仅本机工作笔记和旧笔记仍只给已确认的本机模型。")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("确认当前模型仅在本机推理（允许接续仅本机工作笔记）", isOn: Binding(
                            get: { autonomy.isLocalInferenceConfirmed },
                            set: { autonomy.setConfirmedLocalChat($0) }
                        ))
                        .disabled(!autonomy.canConfirmLocalChat || !autonomy.permits(.continuation))
                    }
                }
            }
            if autonomy.permits(.drafts) {
                DesktopAutonomyInboxBinding(autonomy: autonomy)
            }
            DisclosureGroup("用量建议与用户锁定") {
                Picker("项目", selection: $field) {
                    ForEach(AutonomyBudget.fields.map(\.key), id: \.self) { key in
                        Text(AutonomyBudget.fields.first { $0.key == key }?.title ?? key).tag(key)
                    }
                    ForEach(AutonomyState.contactLockLabels.keys.sorted(), id: \.self) { key in
                        Text(AutonomyState.contactLockLabels[key] ?? key).tag(key)
                    }
                }
                LabeledContent("建议", value: suggestion.map(String.init) ?? "未设")
                if let locked = autonomy.store.state.locks?[field] {
                    LabeledContent("用户锁定", value: "\(locked)")
                    Button("解除此项锁定") { autonomy.setLimit(field, value: nil) }
                } else {
                    TextField("限制值", value: $value, format: .number)
                    Button(field == "cooldownMinutes" || field == "contactCooldownMinutes" ? "锁定最短间隔" : "锁定上限") {
                        autonomy.setLimit(field, value: value)
                    }.disabled(value < 0)
                }
                Text("建议可临时超出。锁定后立即停止当前运行，助手不能更改锁定值。")
                    .font(.caption).foregroundStyle(.secondary)
            }.onChange(of: field, initial: true) {
                value = suggestion ?? 0
            }
        }
        if let audit = autonomy.store.state.lastBudget, audit.identityId == autonomy.store.state.binding?.identityId {
            DisclosureGroup("自主预算调整记录") {
                ForEach(autonomy.store.state.audit.reversed().filter { $0.identityId == audit.identityId && $0.habit == nil }, id: \.policyVersion) { item in
                    Text(Date(autonomyMillis: item.time).formatted() + " · " + item.before.changes(to: item.after))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("恢复上次调整前的预算") { Task { await autonomy.rollback() } }
        }
        if let message = autonomy.store.error ?? autonomy.message {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct DesktopAutonomyInboxBinding: View {
    let autonomy: DesktopAutonomy
    @State private var server: UUID?
    @State private var integration = ""
    @State private var project = ""
    @State private var thread = ""

    var body: some View {
        DisclosureGroup("开发需求接收端") {
            if let inbox = autonomy.inbox {
                LabeledContent("本次运行期间绑定", value: inbox.threadID)
                Button("解除绑定") { autonomy.bindInbox(nil) }
            } else if autonomy.intakeServers.isEmpty {
                Text("没有已配置的 Synara MCP 接收端，仅保存本机草稿。").foregroundStyle(.secondary)
            } else {
                Picker("Synara MCP", selection: $server) {
                    Text("仅本机草稿").tag(nil as UUID?)
                    ForEach(autonomy.intakeServers) { Text($0.name).tag(Optional($0.id)) }
                }
                if let server {
                    TextField("集成 ID", text: $integration)
                    TextField("项目 ID", text: $project)
                    TextField("收件线程 ID", text: $thread)
                    Button("绑定到本次退出，提交前确认") {
                        autonomy.bindInbox(.init(serverID: server, integrationID: integration, projectID: project, threadID: thread))
                    }.disabled([integration, project, thread].contains { $0.isEmpty || $0.contains(where: \.isWhitespace) })
                }
            }
        }
    }
}

private extension AutonomyBudget {
    func changes(to next: Self) -> String {
        return Self.fields.compactMap { _, name, path in
            let old = self[keyPath: path], new = next[keyPath: path]
            return old == new ? nil : "\(name) \(old) → \(new)"
        }.joined(separator: "，")
    }
}
#endif

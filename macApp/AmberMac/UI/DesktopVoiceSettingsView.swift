import AppKit
import SwiftUI

/// Dedicated macOS Settings tab for「语音与朗读」.
struct DesktopVoiceSettingsView: View {
    @Bindable var settings: DesktopSettings
    let speech: DesktopSpeechPlayer?

    @State private var previewMessageID = UUID()
    @State private var isCreatingProfile = false
    @State private var editingProfile: TtsEngineProfile?
    @State private var deletionError: String?

    @State private var signedInCodexAccount: DesktopCodexVoiceAccountSummary?
    @State private var codexDeviceAuth: IOSCodexDeviceAuthorization?
    @State private var codexAuthBusy = false
    @State private var codexAuthStatus: String?
    @State private var codexAuthFailed = false
    @State private var codexAuthTask: Task<Void, Never>?

    @State private var cloudAsrKeyDraft = ""
    @State private var cloudAsrKeySavedMessage: String?
    @State private var replicaSaveError: String?

    private var voiceSettings: DesktopVoiceSettings { settings.voiceSettings }
    private var activeProfile: TtsEngineProfile { settings.activeTtsProfile() }

    var body: some View {
        Form {
            Section {
                Toggle("自动播报", isOn: $settings.automaticSpeech)
                if settings.automaticSpeech {
                    Toggle("外放隐私模式", isOn: $settings.speakerPrivacy)
                        .help("开启后，仅在耳机模式下自动播放新语音条。文字回复仅在耳机模式下朗读。")
                }
            }
            voiceCallSection
            readingVoiceSection
            callPreferencesSection
            DesktopTinyASRSettings()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            refreshVoiceAuthState()
        }
        .onDisappear {
            cancelCodexVoiceLogin()
            speech?.stop(messageID: previewMessageID)
        }
        .task {
            await speech?.loadVoices()
        }
        .sheet(isPresented: $isCreatingProfile) {
            DesktopTTSEngineEditorSheet(settings: settings, initialProfile: nil) { saved, apiKey in
                settings.upsertTtsProfile(saved, apiKey: apiKey, activate: true) != nil
            }
        }
        .sheet(item: $editingProfile) { profile in
            DesktopTTSEngineEditorSheet(settings: settings, initialProfile: profile) { saved, apiKey in
                settings.upsertTtsProfile(saved, apiKey: apiKey, activate: false) != nil
            }
        }
        .alert("暂时无法删除该声音", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("好", role: .cancel) { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
    }

    // MARK: - Group 1: 语音通话

    private var voiceCallSection: some View {
        let isCodexSelected = voiceSettings.callEngineMode == .codexRealtime

        return Section("语音通话") {
            Picker("通话方式", selection: Binding(
                get: { settings.voiceSettings.callEngineMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.callEngineMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                Text("极速语音").tag(DesktopVoiceCallEngineMode.codexRealtime)
                Text("标准语音").tag(DesktopVoiceCallEngineMode.cascaded)
                Text("Gemini Live").tag(DesktopVoiceCallEngineMode.geminiLive)
                Text("阿里云百炼").tag(DesktopVoiceCallEngineMode.dashscopeRealtime)
            }

            if voiceSettings.callEngineMode == .geminiLive {
                geminiFields
            } else if voiceSettings.callEngineMode == .dashscopeRealtime {
                dashScopeFields
            } else {
                Text(isCodexSelected ? "真人感实时对话" : "使用「服务商与模型」里的语音对话模型和下方朗读声音")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }

            if isCodexSelected {
                Picker("音色", selection: Binding(
                    get: { settings.voiceSettings.codexRealtimeVoice },
                    set: { voice in
                        var updated = settings.voiceSettings
                        updated.codexRealtimeVoice = voice
                        settings.voiceSettings = updated
                    }
                )) {
                    ForEach(CodexRealtimeVoice.Group.allCases, id: \.self) { group in
                        Section(group.rawValue) {
                            ForEach(group.voices) { voice in
                                Text(voice.pickerLabel).tag(voice)
                            }
                        }
                    }
                }

                voiceAccountBlock
            }
        }
    }

    @ViewBuilder
    private var geminiFields: some View {
        Picker("模型", selection: $settings.voiceSettings.geminiLiveModel) {
            ForEach(GeminiLiveModel.allCases) { Text($0.displayName).tag($0) }
        }
        Picker("音色", selection: $settings.voiceSettings.geminiLiveVoice) {
            ForEach(GeminiLiveVoice.allCases) { Text($0.displayName).tag($0) }
        }
        if voiceSettings.geminiLiveModel == .duplex {
            Text("可同时说话，暂不支持文字和复刻音色。").foregroundStyle(.secondary)
        } else {
            TextField("复刻音色", text: Binding(
                get: { settings.geminiLiveCustomVoice },
                set: { value in
                    do {
                        try settings.saveGeminiLiveCustomVoice(value)
                        replicaSaveError = nil
                    } catch { replicaSaveError = error.localizedDescription }
                }
            ), prompt: Text("Tier 3 · 留空使用预设")).privacySensitive()
            if let replicaSaveError { Text(replicaSaveError).foregroundStyle(DesktopTheme.danger) }
        }
        DesktopRealtimeKeyFields(settings: settings, dashScope: false)
    }

    @ViewBuilder
    private var dashScopeFields: some View {
        let options = voiceSettings.dashScopeVoice
        Picker("模型", selection: Binding(
            get: { options.isLive ? DashScopeVoiceOptions.liveModel : options.modelID },
            set: { settings.voiceSettings.dashScopeVoice.model = $0 }
        )) {
            ForEach(DashScopeVoiceOptions.models, id: \.self) { model in
                Text(model == DashScopeVoiceOptions.liveModel ? "Qwen-Audio-4-Live · 原生全双工" : model).tag(model)
            }
        }
        HStack {
            TextField("音色", text: $settings.voiceSettings.dashScopeVoice.voice, prompt: Text(options.defaultVoice))
            Menu("预设") {
                ForEach(options.voices, id: \.self) { voice in
                    Button(voice) { settings.voiceSettings.dashScopeVoice.voice = voice }
                }
            }.fixedSize()
        }
        if options.isLive || options.isOmni38 {
            Picker("地域", selection: Binding(
                get: { options.region ?? .beijing }, set: { settings.voiceSettings.dashScopeVoice.region = $0 }
            )) {
                Text("北京").tag(DashScopeVoiceOptions.Region.beijing)
                Text("新加坡").tag(DashScopeVoiceOptions.Region.singapore)
            }
            TextField("工作空间 ID", text: Binding(
                get: { options.workspaceID ?? "" }, set: { settings.voiceSettings.dashScopeVoice.workspaceID = $0 }
            ), prompt: Text("使用专属地址可留空"))
        }
        if !options.isLive {
            Picker("停顿检测", selection: $settings.voiceSettings.dashScopeVoice.vad) {
                Text("语义").tag(DashScopeVAD.semantic)
                Text("声音").tag(DashScopeVAD.server)
            }
        }
        DesktopRealtimeKeyFields(settings: settings, dashScope: true)
    }

    @ViewBuilder
    private var voiceAccountBlock: some View {
        if let account = signedInCodexAccount {
            LabeledContent("账号") {
                HStack(spacing: 10) {
                    Text(account.compactAccountLabel)
                        .font(.system(size: 13))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if account.providerId == DesktopCodexVoiceAuthSlot.providerId {
                        Button("退出登录") {
                            logoutStandaloneCodexVoice()
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(DesktopTheme.danger)
                        .disabled(codexAuthBusy)
                    }
                }
            }
        } else {
            LabeledContent("账号") {
                HStack(spacing: 10) {
                    if codexAuthBusy {
                        ProgressView().controlSize(.small)
                        Button("取消") { cancelCodexVoiceLogin() }
                    } else {
                        Button("去登录") {
                            startStandaloneCodexVoiceLogin()
                        }
                        .buttonStyle(.desktopProminent)
                    }
                }
            }

            if let auth = codexDeviceAuth {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("登录码")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                        Text(auth.userCode)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(DesktopTheme.ink)
                            .textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button("复制并打开浏览器") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(auth.userCode, forType: .string)
                            if let url = URL(string: auth.verificationUrl) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    Text("在浏览器中输入上方登录码并登录 ChatGPT 账号，完成后自动生效")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .padding(10)
                .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
            }
        }

        if let codexAuthStatus {
            Text(codexAuthStatus)
                .font(.system(size: 12))
                .foregroundStyle(codexAuthFailed ? DesktopTheme.danger : DesktopTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Group 2: 朗读声音

    private var readingVoiceSection: some View {
        Section("朗读声音") {
            Picker("当前声音", selection: Binding(
                get: { settings.voiceSettings.activeTtsProfileId },
                set: { settings.selectActiveTtsProfile(id: $0) }
            )) {
                Text("系统声音").tag(TtsEngineProfile.systemProfileId)
                ForEach(voiceSettings.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }

            if let speech, activeProfile.provider == .system {
                Picker("系统音色", selection: $settings.speechVoiceIdentifier) {
                    Text("系统默认").tag("")
                    ForEach(speech.availableVoices) { voice in
                        Text("\(voice.name) · \(voice.language)").tag(voice.id)
                    }
                    if !settings.speechVoiceIdentifier.isEmpty,
                       !speech.availableVoices.contains(where: { $0.id == settings.speechVoiceIdentifier }) {
                        Text("已选声音暂不可用").tag(settings.speechVoiceIdentifier)
                    }
                }
            }

            HStack {
                Text("语速")
                Spacer(minLength: 16)
                let profile = activeProfile
                if profile.provider == .system {
                    Text("慢").foregroundStyle(.secondary)
                    Slider(value: $settings.speechRate, in: 0.2...0.6, step: 0.05)
                        .accessibilityLabel("系统语速")
                        .frame(maxWidth: 220)
                    Text("快").foregroundStyle(.secondary)
                } else {
                    Slider(value: Binding(
                        get: { activeProfile.clampedSpeed },
                        set: { settings.setTtsProfileSpeed(id: profile.id, speed: $0) }
                    ), in: 0.5...2.0, step: 0.05)
                    .accessibilityLabel("语速")
                    .frame(maxWidth: 220)
                    Text(String(format: "%.2f×", profile.clampedSpeed))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if !voiceSettings.profiles.isEmpty {
                ForEach(voiceSettings.profiles) { profile in
                    let hasKey = settings.hasStoredTtsApiKey(for: profile)
                    let isSelected = activeProfile.id == profile.id
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(DesktopTheme.ink)
                                .lineLimit(1)
                            Text(hasKey ? "\(profile.provider.desktopShortLabel) · \(profile.desktopVoiceLabel)" : "未配置密钥")
                                .font(.system(size: 11.5))
                                .foregroundStyle(hasKey ? DesktopTheme.inkTertiary : DesktopTheme.danger)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DesktopTheme.accent)
                        } else {
                            Button("使用") {
                                settings.selectActiveTtsProfile(id: profile.id)
                            }
                            .buttonStyle(.borderless)
                        }

                        Menu {
                            Button("编辑…") { editingProfile = profile }
                            Button("删除", role: .destructive) {
                                if !settings.deleteTtsProfile(id: profile.id) {
                                    deletionError = "暂时无法删除该声音，请稍后重试。"
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 24, height: 24)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("\(profile.name)的操作")
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack(spacing: 12) {
                Button {
                    togglePreviewSpeech()
                } label: {
                    Label(
                        speech?.currentMessageID == previewMessageID ? "停止试听" : "试听声音",
                        systemImage: speech?.currentMessageID == previewMessageID ? "stop.fill" : "play.fill"
                    )
                }
                .disabled(speech == nil || speech?.isReservedForCall == true)

                if speech?.isLoadingVoices == true {
                    ProgressView().controlSize(.small)
                }

                Spacer()

                Button("添加声音…", systemImage: "plus") {
                    isCreatingProfile = true
                }
            }

            if let notice = speech?.fallbackNotice ?? speech?.error, !notice.isEmpty {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func togglePreviewSpeech() {
        guard let speech else { return }
        if speech.currentMessageID == previewMessageID {
            speech.stop(messageID: previewMessageID)
        } else {
            _ = speech.speak(
                text: "你好，我是\(settings.assistantDisplayName)，这是语音试听。",
                messageID: previewMessageID
            )
        }
    }

    // MARK: - Group 3: 通话偏好

    private var callPreferencesSection: some View {
        Section("通话偏好") {
            Picker("打断方式", selection: Binding(
                get: { settings.voiceSettings.callInterruptMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.callInterruptMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                ForEach(IOSVoiceCallInterruptMode.allCases) { mode in
                    Text(mode.desktopShortLabel).tag(mode)
                }
            }

            Picker("音视频转写", selection: Binding(
                get: { settings.voiceSettings.mediaAsrMode },
                set: { settings.voiceSettings.mediaAsrMode = $0 }
            )) {
                ForEach(MediaASRMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Picker("语音识别", selection: Binding(
                get: { settings.voiceSettings.asrMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.asrMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                ForEach(IOSVoiceASRMode.selectableCases(current: voiceSettings.asrMode)) { mode in
                    Text(mode.desktopShortLabel).tag(mode)
                }
            }

            if voiceSettings.asrMode == .geminiTranscribeLive {
                if voiceSettings.callEngineMode != .geminiLive {
                    DesktopRealtimeKeyFields(settings: settings, dashScope: false)
                }
            } else if voiceSettings.asrMode == .qwenAudio4ASR {
                Text(QwenAudio4ASRWireProtocol.credentialHint(settings.resolvedDashScopeRealtime(), options: voiceSettings.dashScopeVoice))
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                    .lineLimit(1)
                    .help(IOSVoiceASRMode.qwenAudio4ASR.detail)
            } else if voiceSettings.asrMode == .onDevicePreferred {
                Text("本机实时识别，默认")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }

            if voiceSettings.asrMode == .cloudOpenAI {
                let openAIProviders = settings.availableOpenAICompatibleChatProviders()
                if !openAIProviders.isEmpty {
                    Picker("密钥来源", selection: Binding(
                        get: { settings.voiceSettings.cloudAsrLinkedProviderId ?? "" },
                        set: { value in
                            var updated = settings.voiceSettings
                            updated.cloudAsrLinkedProviderId = value.isEmpty ? nil : value
                            settings.voiceSettings = updated
                        }
                    )) {
                        Text("手动填写").tag("")
                        ForEach(openAIProviders) { provider in
                            Text("使用 \(provider.name)").tag(provider.id)
                        }
                    }
                }
                if voiceSettings.cloudAsrLinkedProviderId == nil {
                    TextField("接口地址", text: Binding(
                        get: { settings.voiceSettings.cloudAsrBaseUrl },
                        set: { value in
                            var updated = settings.voiceSettings
                            updated.cloudAsrBaseUrl = value
                            settings.voiceSettings = updated
                            if updated.cloudAsrApiKeyRef != nil, settings.voiceSettings.cloudAsrApiKeyRef == nil {
                                cloudAsrKeySavedMessage = "接口地址已更改，请重新填写 API Key"
                            }
                        }
                    ), prompt: Text("https://api.openai.com/v1"))
                    HStack {
                        TextField(
                            "API Key",
                            text: $cloudAsrKeyDraft,
                            prompt: Text(voiceSettings.cloudAsrApiKeyRef != nil ? "已保存（输入新密钥覆盖）" : "填写 API Key")
                        ).privacySensitive()
                        Button("保存") {
                            guard settings.setCloudAsrApiKey(cloudAsrKeyDraft) else {
                                cloudAsrKeySavedMessage = "保存失败，请检查密钥和钥匙串权限。"
                                return
                            }
                            cloudAsrKeyDraft = ""
                            cloudAsrKeySavedMessage = "已保存"
                        }
                        .disabled(cloudAsrKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if voiceSettings.cloudAsrApiKeyRef != nil {
                            Button("删除密钥", role: .destructive) {
                                guard settings.clearCloudAsrApiKey() else {
                                    cloudAsrKeySavedMessage = "删除失败，请检查钥匙串权限。"
                                    return
                                }
                                cloudAsrKeyDraft = ""
                                cloudAsrKeySavedMessage = "已删除"
                            }
                        }
                    }
                    if let cloudAsrKeySavedMessage {
                        Text(cloudAsrKeySavedMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                TextField("识别模型", text: Binding(
                    get: { settings.voiceSettings.cloudAsrModel },
                    set: { value in
                        var updated = settings.voiceSettings
                        updated.cloudAsrModel = value
                        settings.voiceSettings = updated
                    }
                ), prompt: Text("whisper-1"))
            }

            Toggle("实时字幕", isOn: Binding(
                get: { settings.voiceSettings.showLiveTranscriptInCall },
                set: { show in
                    var updated = settings.voiceSettings
                    updated.showLiveTranscriptInCall = show
                    settings.voiceSettings = updated
                }
            ))
        }
    }

    // MARK: - Standalone Voice Account Login Actions

    private func refreshVoiceAuthState() {
        signedInCodexAccount = settings.signedInCodexVoiceAccount()
    }

    private func startStandaloneCodexVoiceLogin() {
        cancelCodexVoiceLogin()
        codexAuthBusy = true
        codexAuthFailed = false
        codexAuthStatus = "正在获取登录码…"

        codexAuthTask = Task { @MainActor in
            let client = IOSCodexOAuthClient(providerId: DesktopCodexVoiceAuthSlot.providerId)
            do {
                let auth = try await client.requestDeviceCode()
                guard !Task.isCancelled else { return }
                codexDeviceAuth = auth
                codexAuthStatus = nil
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(auth.userCode, forType: .string)
                if let url = URL(string: auth.verificationUrl) {
                    NSWorkspace.shared.open(url)
                }

                _ = try await client.pollDeviceCode(auth)
                guard !Task.isCancelled else { return }
                codexDeviceAuth = nil
                codexAuthBusy = false
                codexAuthFailed = false
                codexAuthStatus = "已登录"
                refreshVoiceAuthState()
            } catch is CancellationError {
                codexAuthBusy = false
            } catch {
                codexDeviceAuth = nil
                codexAuthBusy = false
                codexAuthFailed = true
                codexAuthStatus = "登录失败：\(error.localizedDescription)"
            }
        }
    }

    private func cancelCodexVoiceLogin() {
        codexAuthTask?.cancel()
        codexAuthTask = nil
        codexAuthBusy = false
        codexDeviceAuth = nil
    }

    private func logoutStandaloneCodexVoice() {
        cancelCodexVoiceLogin()
        IOSCodexOAuthClient(providerId: DesktopCodexVoiceAuthSlot.providerId).logout()
        codexAuthFailed = false
        codexAuthStatus = "已退出登录"
        refreshVoiceAuthState()
    }
}

// MARK: - Cloud Voice Editor Sheet

private struct DesktopTTSEngineEditorSheet: View {
    let settings: DesktopSettings
    let initialProfile: TtsEngineProfile?
    let onSave: (TtsEngineProfile, String?) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var provider: TtsProviderKind
    @State private var baseUrl: String
    @State private var linkedProviderId: String
    @State private var apiKeyInput = ""
    @State private var groupId: String
    @State private var model: String
    @State private var voiceId: String
    @State private var speed: Double
    @State private var instructions: String
    @State private var pronunciationDictionary: String
    @State private var errorMessage: String?

    init(
        settings: DesktopSettings,
        initialProfile: TtsEngineProfile?,
        onSave: @escaping (TtsEngineProfile, String?) -> Bool
    ) {
        self.settings = settings
        self.initialProfile = initialProfile
        self.onSave = onSave
        let kind = (initialProfile?.provider == .system ? .openaiCompatible : initialProfile?.provider) ?? .openaiCompatible
        _name = State(initialValue: initialProfile?.name ?? kind.desktopShortLabel)
        _provider = State(initialValue: kind)
        _baseUrl = State(initialValue: initialProfile?.baseUrl ?? kind.defaultBaseUrl)
        _linkedProviderId = State(initialValue: initialProfile?.linkedChatProviderId ?? "")
        _groupId = State(initialValue: initialProfile?.groupId ?? "")
        _model = State(initialValue: initialProfile?.model ?? kind.defaultModel)
        _voiceId = State(initialValue: initialProfile?.voiceId ?? kind.defaultVoiceId)
        _speed = State(initialValue: initialProfile?.speed ?? 1.0)
        _instructions = State(initialValue: initialProfile?.instructions ?? "")
        _pronunciationDictionary = State(initialValue: initialProfile?.miniMaxPronunciationRules?.joined(separator: "\n") ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(initialProfile == nil ? "添加声音" : "编辑声音")
                .font(DesktopTheme.serif(size: 20, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)

            Form {
                TextField("名称", text: $name)
                Picker("服务商", selection: $provider) {
                    ForEach(TtsProviderKind.allCases.filter { $0 != .system }) { kind in
                        Text(kind.desktopShortLabel).tag(kind)
                    }
                }
                .onChange(of: provider) { previous, next in
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedName.isEmpty || trimmedName == previous.desktopShortLabel {
                        name = next.desktopShortLabel
                    }
                    if initialProfile == nil {
                        baseUrl = next.defaultBaseUrl
                        model = next.defaultModel
                    }
                    if voiceId == previous.defaultVoiceId {
                        voiceId = next.defaultVoiceId
                    }
                    if next != .openaiCompatible {
                        linkedProviderId = ""
                    }
                }

                if provider == .openaiCompatible {
                    let chatProviders = settings.availableOpenAICompatibleChatProviders()
                    if !chatProviders.isEmpty {
                        Picker("密钥来源", selection: $linkedProviderId) {
                            Text("手动填写").tag("")
                            ForEach(chatProviders) { p in
                                Text("使用 \(p.name)").tag(p.id)
                            }
                        }
                    }
                }

                if linkedProviderId.isEmpty {
                    TextField("接口地址", text: $baseUrl, prompt: Text(provider.defaultBaseUrl))
                    TextField(
                        "API Key",
                        text: $apiKeyInput,
                        prompt: Text(initialProfile?.matchesManualService(provider: provider, baseUrl: baseUrl) == true
                                     ? "留空保持不变" : "填写 API Key")
                    )
                    .privacySensitive()
                }

                if provider == .minimax {
                    TextField("Group ID（可选）", text: $groupId)
                }

                HStack {
                    TextField("模型", text: $model)
                    Menu("预设") {
                        ForEach(provider.modelPresets, id: \.self) { preset in
                            Button(preset) { model = preset }
                        }
                    }
                    .fixedSize()
                }

                HStack {
                    TextField("音色编号", text: $voiceId, prompt: Text("填写自定义编号，留空使用服务商默认音色"))
                    if !voiceId.isEmpty {
                        Button {
                            voiceId = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("清空音色编号")
                        .help("清空音色编号")
                    }
                    Menu("选预设") {
                        ForEach(provider.voicePresets, id: \.id) { preset in
                            Button(preset.label) { voiceId = preset.id }
                        }
                    }
                    .fixedSize()
                }

                HStack {
                    Text("语速")
                    Slider(value: $speed, in: 0.5...2.0, step: 0.05)
                    Text(String(format: "%.2f×", speed))
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }

                TextField(
                    provider == .minimax ? "情绪风格（可选）" : "语气风格（可选）",
                    text: $instructions
                )

                if provider == .minimax {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("发音词典")
                        TextEditor(text: $pronunciationDictionary)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 72)
                            .accessibilityLabel("发音词典")
                        Text("每行一条，例如「啥嘞/(sha4)(lei5)」。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
            }

            HStack {
                if let initialProfile {
                    Button("删除声音", role: .destructive) {
                        if settings.deleteTtsProfile(id: initialProfile.id) {
                            dismiss()
                        } else {
                            errorMessage = "暂时无法删除该声音，请稍后重试。"
                        }
                    }
                    .foregroundStyle(DesktopTheme.danger)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存") { save() }
                    .buttonStyle(.desktopProminent)
            }
        }
        .padding(20)
        .frame(width: 520, height: 500)
        .background(DesktopTheme.paper)
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "请先填写声音名称"
            return
        }
        let pronunciationRules = pronunciationDictionary
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if provider == .minimax, pronunciationRules.contains(where: { rule in
            let parts = rule.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count != 2 || parts.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        }) {
            errorMessage = "发音词典请每行填写「词语/读音」，例如「啥嘞/(sha4)(lei5)」。"
            return
        }
        let profile = TtsEngineProfile(
            id: initialProfile?.id ?? UUID().uuidString.lowercased(),
            name: trimmedName,
            provider: provider,
            baseUrl: baseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKeyRef: initialProfile?.apiKeyRef,
            linkedChatProviderId: linkedProviderId.isEmpty ? nil : linkedProviderId,
            groupId: groupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : groupId.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultModel : model.trimmingCharacters(in: .whitespacesAndNewlines),
            voiceId: voiceId.trimmingCharacters(in: .whitespacesAndNewlines),
            speed: speed,
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            streaming: true,
            miniMaxPronunciationRules: provider == .minimax && !pronunciationRules.isEmpty ? pronunciationRules : nil
        )
        let keyArg = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiKeyInput
        if linkedProviderId.isEmpty, keyArg == nil, let initialProfile,
           !initialProfile.matchesManualService(provider: provider, baseUrl: baseUrl) {
            errorMessage = "服务来源已更改，请重新填写 API Key"
            return
        }
        if onSave(profile, keyArg) {
            dismiss()
        } else {
            errorMessage = linkedProviderId.isEmpty
                ? "暂时无法保存密钥，请检查后重试"
                : "所选聊天服务缺少有效的接口地址或密钥"
        }
    }
}

// MARK: - Inline Shared Gemini API Key Fields

private struct DesktopRealtimeKeyFields: View {
    let settings: DesktopSettings
    let dashScope: Bool
    @State private var apiKey: String
    @State private var baseUrl: String
    @State private var editedKey = false
    @State private var editedAddress = false
    @State private var saveError: String?
    @State private var saveTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    init(settings: DesktopSettings, dashScope: Bool) {
        self.settings = settings
        self.dashScope = dashScope
        let config = dashScope ? settings.resolvedDashScopeRealtime() : settings.resolvedGeminiLiveConfiguration()
        let slot = dashScope ? IOSCredentialSideTable.dashScopeRealtimeCredentials : IOSCredentialSideTable.geminiLiveCredentials
        let dedicated = config?.providerId == slot
        _apiKey = State(initialValue: dedicated ? config?.apiKey ?? "" : "")
        let base = dashScope ? DashScopeRealtimeWire.defaultBase : GeminiLiveWireProtocol.defaultApiKeyBaseUrl
        _baseUrl = State(initialValue: dedicated ? config?.baseUrl ?? base : base)
    }

    var body: some View {
        let config = dashScope ? settings.resolvedDashScopeRealtime() : settings.resolvedGeminiLiveConfiguration()
        let slot = dashScope ? IOSCredentialSideTable.dashScopeRealtimeCredentials : IOSCredentialSideTable.geminiLiveCredentials
        let dedicated = config?.providerId == slot
        let hint = config != nil && !dedicated ? "复用「\(config?.providerName ?? "")」密钥" : "填写 API Key"
        TextField(dashScope ? "百炼 API Key" : "Gemini API Key", text: Binding(
            get: { apiKey }, set: { apiKey = $0; editedKey = true; scheduleSave() }
        ), prompt: Text(hint))
        .privacySensitive()
        .focused($focused)
        .onSubmit { save() }
        .onChange(of: focused) { _, active in if !active { save() } }
        .onDisappear { save() }
        DisclosureGroup("接口地址") {
            TextField("地址", text: Binding(get: { baseUrl }, set: { value in
                baseUrl = value
                editedAddress = true
                scheduleSave()
            })).onSubmit { save() }
            if dedicated {
                Button("清除专用密钥", role: .destructive) {
                    apiKey = ""
                    editedKey = true
                    save()
                }
            }
        }
        if let saveError { Text(saveError).foregroundStyle(DesktopTheme.danger) }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            save()
        }
    }

    private func save() {
        saveTask?.cancel()
        guard editedKey || editedAddress else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard editedKey else {
            saveError = "更换地址后，请重新填写 API Key"
            return
        }
        do {
            baseUrl = try settings.saveRealtimeKey(key, baseUrl: baseUrl, dashScope: dashScope)
            editedAddress = false
            editedKey = false
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Human-Readable Display Helpers

private extension DesktopCodexVoiceAccountSummary {
    var compactAccountLabel: String {
        if let email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return email.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return providerName
    }
}

private extension IOSVoiceCallInterruptMode {
    var desktopShortLabel: String {
        switch self {
        case .auto: "自动"
        case .headphonesOnly: "仅耳机"
        case .pushToTalk: "按住说话"
        }
    }
}

private extension IOSVoiceASRMode {
    var desktopShortLabel: String {
        switch self {
        case .onDevicePreferred: "系统识别"
        case .geminiTranscribeLive, .qwenAudio4ASR: title
        case .cloudOpenAI: "云端识别"
        }
    }
}

private extension TtsProviderKind {
    var desktopShortLabel: String {
        switch self {
        case .system: "系统声音"
        case .openaiCompatible: "OpenAI 兼容"
        case .minimax: "MiniMax"
        case .cosyvoice: "CosyVoice"
        }
    }
}

private extension TtsEngineProfile {
    var desktopVoiceLabel: String {
        if voiceId.isEmpty { return "默认音色" }
        if let match = provider.voicePresets.first(where: { $0.id == voiceId }) {
            return match.label
        }
        return voiceId
    }
}

// Model installation belongs to the app. Switching settings pages must retain the same cancel handle.
@MainActor @Observable final class DesktopTinyASRDownloads {
    static let shared = DesktopTinyASRDownloads()
    private(set) var installed: [DesktopTinyASR.Language] = []
    private(set) var downloading: DesktopTinyASR.Language?
    private(set) var error: String?
    @ObservationIgnored private(set) var operation: Task<Void, Never>?

    func refresh(using cli: DesktopTinyASR) async {
        guard operation == nil else { return }
        do {
            let languages = try await cli.installed()
            guard operation == nil, !Task.isCancelled else { return }
            installed = languages
            error = nil
        } catch {
            if operation == nil, !Task.isCancelled { self.error = "无法读取语言包。" }
        }
    }

    func start(_ language: DesktopTinyASR.Language, using cli: DesktopTinyASR) {
        guard operation == nil else { return }
        downloading = language
        error = nil
        operation = Task {
            defer { downloading = nil; operation = nil }
            do {
                try Task.checkCancellation()
                try await cli.download(language)
                installed = try await cli.installed()
            } catch {
                if !Task.isCancelled { self.error = "下载失败，请重试。" }
            }
        }
    }
}

private struct DesktopTinyASRSettings: View {
    private let downloads = DesktopTinyASRDownloads.shared

    var body: some View {
        Section("音视频离线转写 · TinyASR") {
            if let cli = DesktopTinyASR.local {
                ForEach(DesktopTinyASR.Language.allCases, id: \.rawValue) { language in
                    LabeledContent(language == .zh ? "中文" : "英语") {
                        if downloads.installed.contains(language) {
                            Text("已安装").foregroundStyle(.secondary)
                        } else if downloads.downloading == language {
                            ProgressView().controlSize(.small)
                            Button("取消") { downloads.operation?.cancel() }
                        } else {
                            Button(language == .zh ? "下载 · 约 42 MB" : "下载 · 约 38 MB") {
                                downloads.start(language, using: cli)
                            }
                            .disabled(downloads.downloading != nil)
                        }
                    }
                }
                if let error = downloads.error { Text(error).foregroundStyle(.secondary) }
                Text("本机识别按上方「音视频转写」的选择启用。")
                    .foregroundStyle(.secondary)
                    .task { await downloads.refresh(using: cli) }
            } else {
                Text("请先安装 tinyasr 命令行工具。").foregroundStyle(.secondary)
            }
        }
    }
}

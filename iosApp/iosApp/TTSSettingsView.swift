import SwiftUI
import AVFoundation

struct TTSSettingsView: View {
    let sharedSettings: IOSSharedSettingsStore

    @Environment(\.dismiss) private var dismiss
    @State private var ttsPlayer = IOSTTSPlayer()
    @AppStorage(IOSAppLanguagePreference.defaultsKey)
    private var appLanguage = IOSAppLanguage.system.rawValue

    @State private var editingProfile: TtsEngineProfile?
    @State private var isCreatingProfile = false
    @State private var profileDeletionFailed = false
    @State private var showCodexVoiceLoginSheet = false
    @State private var signedInCodexAccount: IOSCodexVoiceAccountSummary?
    @State private var signedInSiwcEmail: String?

    private var selectedLanguage: IOSAppLanguage {
        IOSAppLanguage(storedValue: appLanguage)
    }

    private var voiceSettings: IOSVoiceSettings {
        let _ = sharedSettings.revision
        return sharedSettings.voiceSettings
    }

    private var activeProfile: TtsEngineProfile {
        let _ = sharedSettings.revision
        return sharedSettings.activeTtsProfile()
    }

    private func refreshVoiceAuthState() {
        signedInCodexAccount = sharedSettings.signedInCodexVoiceAccount()
        signedInSiwcEmail = sharedSettings.signedInChatGptSiwcEmail()
    }

    private var previewLanguage: String {
        IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: selectedLanguage)
    }

    private var previewSpeechText: String {
        IOSAppLocalization.string(
            "你好，这是 Amber 的语音试听。现在聊天朗读和语音通话都会使用这套流式引擎。",
            defaultValue: "你好，这是 Amber 的语音试听。现在聊天朗读和语音通话都会使用这套流式引擎。",
            language: selectedLanguage
        )
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 0) {
                        intro
                        voiceCallModeSection
                        activeEngineSection
                        previewSection
                        cloudEnginesSection
                        voiceCallPreferencesSection
                        legacySavedSection
                    }
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            IOSTTSPlayer.shared.attachSettingsStore(sharedSettings)
            refreshVoiceAuthState()
        }
        .onChange(of: sharedSettings.revision) { _, _ in
            refreshVoiceAuthState()
        }
        .onDisappear {
            ttsPlayer.stop()
        }
        .sheet(isPresented: $showCodexVoiceLoginSheet, onDismiss: {
            refreshVoiceAuthState()
        }) {
            CodexLoginView(
                providerId: IOSCodexVoiceAuthSlot.providerId,
                navigationTitle: "ChatGPT 语音通道",
                headerTitle: "登录 ChatGPT 语音通道 (Codex)",
                headerSubtitle: "独立授权极速实时语音通道（WebRTC · gpt-live-1.1-codex），不影响你现有的官方 SIWC 或其他聊天服务商配置。",
                showsModelRefresh: false,
                onAuthModeChange: { _ in
                    refreshVoiceAuthState()
                },
                onModelsFetched: { _ in }
            )
        }
        .sheet(isPresented: $isCreatingProfile) {
            TTSEngineEditorSheet(
                sharedSettings: sharedSettings,
                initialProfile: nil
            ) { saved, apiKey in
                sharedSettings.upsertTtsProfile(saved, apiKey: apiKey, activate: true) != nil
            }
        }
        .sheet(item: $editingProfile) { profile in
            TTSEngineEditorSheet(
                sharedSettings: sharedSettings,
                initialProfile: profile
            ) { saved, apiKey in
                sharedSettings.upsertTtsProfile(saved, apiKey: apiKey, activate: false) != nil
            }
        }
        .alert("暂时无法删除语音引擎，请重试。", isPresented: $profileDeletionFailed) {
            Button("好", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(
                systemImage: "chevron.left",
                accessibilityLabel: IOSAppLocalization.string("返回设置", defaultValue: "返回设置"),
                size: 44,
                symbolSize: 20
            ) {
                dismiss()
            }

            Spacer()

            Text("语音与朗读")
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            Spacer()

            AmberGlassCircleButton(
                systemImage: "plus",
                accessibilityLabel: IOSAppLocalization.string("新增云端语音引擎", defaultValue: "新增云端语音引擎"),
                size: 44,
                symbolSize: 18
            ) {
                isCreatingProfile = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private var intro: some View {
        Text("统一管理聊天朗读与「给 Agent 打电话」的语音引擎。云端 TTS 异常或离线时会自动无感降级到系统语音，API Key 仅保存在本机钥匙串。")
            .font(.footnote)
            .foregroundStyle(AmberTheme.muted)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 2)
    }

    private var voiceCallModeSection: some View {
        let codexAccount = signedInCodexAccount
        let isCodexSelected = voiceSettings.callEngineMode == .codexRealtime

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "通话模式")

            AmberFormGroup {
                TTSSelectableEngineRow(
                    title: IOSVoiceCallEngineMode.cascaded.title,
                    subtitle: "兼容任意已配置模型与下方流式 TTS，直接沿用当前对话与完整工具链",
                    badge: !isCodexSelected ? "使用中" : nil,
                    isSelected: !isCodexSelected
                ) {
                    var updated = voiceSettings
                    updated.callEngineMode = .cascaded
                    sharedSettings.voiceSettings = updated
                }

                TTSSettingsDivider()

                TTSSelectableEngineRow(
                    title: IOSVoiceCallEngineMode.codexRealtime.title,
                    subtitle: codexAccount.map {
                        "已连接（\($0.displayLabel)）· WebRTC 直连 gpt-live-1.1-codex，低延迟全双工，遇工具自动委派 Amber 主脑"
                    } ?? "WebRTC 直连 gpt-live-1.1-codex，低延迟全双工；在下方授权 ChatGPT 语音通道即可使用",
                    badge: isCodexSelected ? "使用中" : (codexAccount != nil ? "已就绪" : "未登录"),
                    isSelected: isCodexSelected
                ) {
                    var updated = voiceSettings
                    updated.callEngineMode = .codexRealtime
                    sharedSettings.voiceSettings = updated
                }

                if isCodexSelected || codexAccount != nil {
                    TTSSettingsDivider()

                    TTSMenuRow(
                        title: "ChatGPT 极速音色",
                        value: voiceSettings.codexRealtimeVoice.displayName
                    ) {
                        ForEach(CodexRealtimeVoice.allCases) { voice in
                            Button(voice.displayName) {
                                var updated = voiceSettings
                                updated.codexRealtimeVoice = voice
                                sharedSettings.voiceSettings = updated
                            }
                        }
                    }
                }

                if codexAccount == nil {
                    TTSSettingsDivider()

                    Button {
                        showCodexVoiceLoginSheet = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.badge.key.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(AmberTheme.accent)
                            Text("登录 ChatGPT 语音通道 (Codex)")
                                .font(.subheadline.weight(.semibold))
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
                } else if let codexAccount, codexAccount.providerId == IOSCodexVoiceAuthSlot.providerId {
                    TTSSettingsDivider()

                    Button {
                        showCodexVoiceLoginSheet = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.crop.circle.badge.checkmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(AmberTheme.accent)
                            Text("管理语音账号")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                            Spacer()
                            Text(codexAccount.displayLabel)
                                .font(.footnote)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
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

            if isCodexSelected && codexAccount == nil {
                if let siwcEmail = signedInSiwcEmail {
                    TTSSettingsNote(
                        "已检测到官方 SIWC 聊天登录（\(siwcEmail)），极速语音走 Codex 实时通道，点上方按钮单独授权即可（不影响现有 SIWC 聊天）。",
                        tint: AmberTheme.accentAmber
                    )
                } else {
                    TTSSettingsNote(
                        "尚未授权 Codex 语音通道；点上方按钮登录或随时切回全能模式。",
                        tint: AmberTheme.accentRed
                    )
                }
            } else {
                TTSSettingsNote(voiceSettings.callEngineMode.detail + "。")
            }
        }
    }

    private var activeEngineSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "当前激活引擎")

            AmberFormGroup {
                TTSSelectableEngineRow(
                    title: "系统语音（离线兜底）",
                    subtitle: "iOS AVSpeechSynthesizer · 零延迟零费用",
                    badge: activeProfile.provider == .system ? "使用中" : nil,
                    isSelected: activeProfile.provider == .system
                ) {
                    sharedSettings.selectActiveTtsProfile(id: TtsEngineProfile.systemProfileId)
                }

                TTSSettingsDivider()

                TTSMenuRow(
                    title: "系统语速",
                    value: TTSSpeed.nearest(to: voiceSettings.systemSpeechSpeed).title
                ) {
                    ForEach(TTSSpeed.allCases) { speed in
                        Button(speed.title) {
                            sharedSettings.setSystemSpeechSpeed(speed.multiplier)
                        }
                    }
                }
            }
        }
    }

    private var previewSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "试听当前引擎")
            AmberFormGroup {
                Button {
                    if ttsPlayer.isSpeaking {
                        ttsPlayer.stop()
                    } else {
                        let profile = activeProfile
                        let key = sharedSettings.resolvedTtsApiKey(for: profile)
                        let baseUrl = sharedSettings.resolvedTtsBaseUrl(for: profile)
                        ttsPlayer.speak(
                            text: previewSpeechText,
                            profile: profile,
                            apiKey: key,
                            baseUrl: baseUrl,
                            language: previewLanguage,
                            manageAudioKeepAlive: true
                        )
                    }
                } label: {
                    TTSPreviewRow(
                        isSpeaking: ttsPlayer.isSpeaking,
                        engineLabel: activeProfile.provider == .system
                            ? "系统语音"
                            : "\(activeProfile.name) · \(activeProfile.model)"
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ttsPlayer.isSpeaking ? "停止试听" : "试听当前语音引擎")
            }

            if let notice = ttsPlayer.fallbackNotice ?? ttsPlayer.lastError, !notice.isEmpty {
                TTSSettingsNote(notice, tint: AmberTheme.accentRed)
            }
        }
    }

    private var cloudEnginesSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "云端流式 TTS")

            AmberFormGroup {
                if voiceSettings.profiles.isEmpty {
                    Button {
                        isCreatingProfile = true
                    } label: {
                        HStack(spacing: 12) {
                            TTSIcon(systemName: "waveform.badge.plus", tint: AmberTheme.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("添加云端语音引擎")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(AmberTheme.foreground)
                                Text("支持 OpenAI 兼容（可一键复用聊天 Key）、MiniMax Speech 与 CosyVoice")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AmberTheme.muted2)
                        }
                        .frame(minHeight: 64)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(Array(voiceSettings.profiles.enumerated()), id: \.element.id) { index, profile in
                        let isSelected = voiceSettings.activeTtsProfileId == profile.id
                        let hasKey = sharedSettings.hasStoredTtsApiKey(for: profile)
                        HStack(spacing: 10) {
                            Button {
                                sharedSettings.selectActiveTtsProfile(id: profile.id)
                            } label: {
                                HStack(spacing: 12) {
                                    TTSIcon(
                                        systemName: isSelected ? "checkmark.circle.fill" : "waveform",
                                        tint: isSelected ? AmberTheme.accentGreen : AmberTheme.accent
                                    )
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(profile.name)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(AmberTheme.foreground)
                                                .lineLimit(1)
                                            if !hasKey {
                                                Text("缺少 Key")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(AmberTheme.accentRed)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(AmberTheme.accentRed.opacity(0.12), in: Capsule())
                                            }
                                        }
                                        Text("\(profile.provider.displayName) · \(profile.model) · \(profile.voiceId)")
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                editingProfile = profile
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(AmberTheme.muted)
                                    .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("编辑 \(profile.name)")

                            Button {
                                profileDeletionFailed = !sharedSettings.deleteTtsProfile(id: profile.id)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(AmberTheme.accentRed)
                                    .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("删除 \(profile.name)")
                        }
                        .frame(minHeight: 60)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)

                        if index < voiceSettings.profiles.count - 1 {
                            TTSSettingsDivider()
                        }
                    }

                    TTSSettingsDivider()

                    Button {
                        isCreatingProfile = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 17))
                                .foregroundStyle(AmberTheme.accent)
                            Text("新增云端语音引擎")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AmberTheme.accent)
                            Spacer()
                        }
                        .frame(minHeight: 46)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var voiceCallPreferencesSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "语音通话设置")

            AmberFormGroup {
                TTSMenuRow(
                    title: "插话打断方式",
                    value: voiceSettings.callInterruptMode.title
                ) {
                    ForEach(IOSVoiceCallInterruptMode.allCases) { mode in
                        Button(mode.title) {
                            var updated = voiceSettings
                            updated.callInterruptMode = mode
                            sharedSettings.voiceSettings = updated
                        }
                    }
                }

                TTSSettingsDivider()

                TTSMenuRow(
                    title: "语音识别轨道",
                    value: voiceSettings.asrMode.title
                ) {
                    ForEach(IOSVoiceASRMode.allCases) { mode in
                        Button(mode.title) {
                            var updated = voiceSettings
                            updated.asrMode = mode
                            sharedSettings.voiceSettings = updated
                        }
                    }
                }

                TTSSettingsDivider()

                Toggle(isOn: Binding(
                    get: { voiceSettings.showLiveTranscriptInCall },
                    set: { newValue in
                        var updated = voiceSettings
                        updated.showLiveTranscriptInCall = newValue
                        sharedSettings.voiceSettings = updated
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("通话实时字幕")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                        Text("在声波球下方实时显示识别文字与当前播报句")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
                .tint(AmberTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            TTSSettingsNote(voiceSettings.callInterruptMode.detail + "；" + voiceSettings.asrMode.detail + "。")
        }
    }

    @ViewBuilder
    private var legacySavedSection: some View {
        let engines = sharedSettings.savedTtsEngines
        if !engines.isEmpty {
            VStack(spacing: 0) {
                AmberSectionLabel(text: "历史兼容记录")
                AmberFormGroup {
                    ForEach(Array(engines.enumerated()), id: \.offset) { index, engine in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(engine["name"] ?? "?").font(.body.weight(.semibold))
                                Text("\(engine["engineType"] ?? "?") · \(engine["model"] ?? "?")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(AmberTheme.muted2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                sharedSettings.removeTtsEngine(at: index)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(AmberTheme.accentRed)
                            }
                            .buttonStyle(.plain)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .frame(minHeight: 48)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        if index < engines.count - 1 { TTSSettingsDivider() }
                    }
                }
            }
        }
    }
}

// MARK: - Cloud TTS Profile Editor Sheet

private struct TTSEngineEditorSheet: View {
    let sharedSettings: IOSSharedSettingsStore
    let initialProfile: TtsEngineProfile?
    let onSave: (TtsEngineProfile, String?) -> Bool

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var provider: TtsProviderKind
    @State private var baseUrl: String
    @State private var apiKeyInput: String = ""
    @State private var linkedChatProviderId: String?
    @State private var groupId: String
    @State private var model: String
    @State private var voiceId: String
    @State private var speed: Double
    @State private var instructions: String
    @State private var validationMessage: String?

    private let existingId: String
    private let existingApiKeyRef: String?

    init(
        sharedSettings: IOSSharedSettingsStore,
        initialProfile: TtsEngineProfile?,
        onSave: @escaping (TtsEngineProfile, String?) -> Bool
    ) {
        self.sharedSettings = sharedSettings
        self.initialProfile = initialProfile
        self.onSave = onSave
        self.existingId = initialProfile?.id ?? UUID().uuidString
        self.existingApiKeyRef = initialProfile?.apiKeyRef
        let initialProvider = (initialProfile?.provider == .system ? .openaiCompatible : initialProfile?.provider) ?? .openaiCompatible
        _name = State(initialValue: initialProfile?.name ?? initialProvider.displayName)
        _provider = State(initialValue: initialProvider)
        _baseUrl = State(initialValue: initialProfile?.baseUrl ?? initialProvider.defaultBaseUrl)
        _linkedChatProviderId = State(initialValue: initialProfile?.linkedChatProviderId)
        _groupId = State(initialValue: initialProfile?.groupId ?? "")
        _model = State(initialValue: initialProfile?.model ?? initialProvider.defaultModel)
        _voiceId = State(initialValue: initialProfile?.voiceId ?? initialProvider.defaultVoiceId)
        _speed = State(initialValue: initialProfile?.clampedSpeed ?? 1.0)
        _instructions = State(initialValue: initialProfile?.instructions ?? "")
    }

    private var openAIChatProviders: [IOSOpenAICompatibleProviderSummary] {
        sharedSettings.availableOpenAICompatibleChatProviders()
    }

    private var hasExistingStoredKey: Bool {
        if let existing = initialProfile {
            return sharedSettings.hasStoredTtsApiKey(for: existing)
        }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("引擎类型") {
                    Picker("服务商", selection: $provider) {
                        ForEach([TtsProviderKind.openaiCompatible, .minimax, .cosyvoice]) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .onChange(of: provider) { _, newValue in
                        if newValue != .openaiCompatible {
                            linkedChatProviderId = nil
                        }
                        if initialProfile == nil {
                            name = newValue.displayName
                            baseUrl = newValue.defaultBaseUrl
                            model = newValue.defaultModel
                            voiceId = newValue.defaultVoiceId
                        }
                    }

                    TextField("显示名称", text: $name)
                        .autocorrectionDisabled()
                }

                if provider == .openaiCompatible && !openAIChatProviders.isEmpty {
                    Section("一键复用现有聊天服务商") {
                        Picker("复用配置", selection: Binding(
                            get: { linkedChatProviderId ?? "" },
                            set: { selected in
                                if selected.isEmpty {
                                    linkedChatProviderId = nil
                                } else {
                                    linkedChatProviderId = selected
                                    if let match = openAIChatProviders.first(where: { $0.id == selected }) {
                                        baseUrl = match.baseUrl
                                        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == TtsProviderKind.openaiCompatible.displayName {
                                            name = "\(match.name) TTS"
                                        }
                                    }
                                }
                            }
                        )) {
                            Text("手动填写 Base URL 与 Key").tag("")
                            ForEach(openAIChatProviders) { item in
                                Text("\(item.name)\(item.hasApiKey ? "（已有 Key）" : "")").tag(item.id)
                            }
                        }
                    }
                }

                Section("连接与凭据（Key 仅存入本机钥匙串）") {
                    if linkedChatProviderId == nil {
                        TextField("Base URL", text: $baseUrl)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField(
                            hasExistingStoredKey ? "已保存 Key（留空保持不变，可粘贴新 Key）" : "粘贴 API Key",
                            text: $apiKeyInput
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    } else {
                        LabeledContent("Base URL", value: openAIChatProviders.first { $0.id == linkedChatProviderId }?.baseUrl ?? baseUrl)
                        Text("将复用所选聊天服务商的地址和钥匙串 API Key。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if provider == .minimax {
                        TextField("GroupId（可选）", text: $groupId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("模型与音色") {
                    Picker("预设模型", selection: $model) {
                        ForEach(provider.modelPresets, id: \.self) { preset in
                            Text(preset).tag(preset)
                        }
                        if !provider.modelPresets.contains(model) && !model.isEmpty {
                            Text(model).tag(model)
                        }
                    }
                    TextField("自定义模型 ID", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("预设音色", selection: $voiceId) {
                        ForEach(provider.voicePresets, id: \.id) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                        if !provider.voicePresets.contains(where: { $0.id == voiceId }) && !voiceId.isEmpty {
                            Text(voiceId).tag(voiceId)
                        }
                    }
                    TextField("自定义 / 克隆音色 ID", text: $voiceId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        Text("语速")
                        Spacer()
                        Text(String(format: "%.2f×", speed))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $speed, in: 0.5...2.0, step: 0.05)

                    if provider == .openaiCompatible || provider == .minimax {
                        TextField(
                            provider == .minimax ? "情感标签（可选，如 happy / neutral）" : "语气指令（可选，如 温柔自然像朋友聊天）",
                            text: $instructions
                        )
                    }
                }

                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.accentRed)
                    }
                }
            }
            .navigationTitle(initialProfile == nil ? "新增云端语音" : "编辑云端语音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveProfile()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private func saveProfile() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUrl = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVoice = voiceId.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedName.isEmpty else {
            validationMessage = "请先填写引擎名称。"
            return
        }
        guard linkedChatProviderId != nil || CloudTTSClient.httpEndpoint(baseUrl: trimmedUrl, appending: "") != nil else {
            validationMessage = "请填写有效的 Base URL（例如 \(provider.defaultBaseUrl)）。"
            return
        }
        if linkedChatProviderId == nil && trimmedKey.isEmpty && !hasExistingStoredKey {
            validationMessage = "请粘贴 API Key，或选择复用现有 OpenAI 兼容聊天服务商。"
            return
        }

        let profile = TtsEngineProfile(
            id: existingId,
            name: trimmedName,
            provider: provider,
            baseUrl: trimmedUrl,
            apiKeyRef: existingApiKeyRef,
            linkedChatProviderId: linkedChatProviderId,
            groupId: groupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : groupId.trimmingCharacters(in: .whitespacesAndNewlines),
            model: trimmedModel.isEmpty ? provider.defaultModel : trimmedModel,
            voiceId: trimmedVoice.isEmpty ? provider.defaultVoiceId : trimmedVoice,
            speed: speed,
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            streaming: true
        )
        guard onSave(profile, trimmedKey.isEmpty ? nil : trimmedKey) else {
            validationMessage = "暂时无法保存语音引擎，请检查所选服务商或稍后重试。"
            return
        }
        dismiss()
    }
}

// MARK: - Supporting Components

private enum TTSSpeed: String, CaseIterable, Identifiable {
    case half
    case slow
    case normal
    case quick
    case fast
    case double

    var id: String { rawValue }

    var title: String {
        switch self {
        case .half: "0.5×"
        case .slow: "0.75×"
        case .normal: "1.0×"
        case .quick: "1.25×"
        case .fast: "1.5×"
        case .double: "2.0×"
        }
    }

    var multiplier: Double {
        switch self {
        case .half: 0.5
        case .slow: 0.75
        case .normal: 1.0
        case .quick: 1.25
        case .fast: 1.5
        case .double: 2.0
        }
    }

    static func nearest(to value: Double) -> TTSSpeed {
        allCases.min { abs($0.multiplier - value) < abs($1.multiplier - value) } ?? .normal
    }
}

private struct TTSSelectableEngineRow: View {
    let title: String
    let subtitle: String
    let badge: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                TTSIcon(
                    systemName: isSelected ? "checkmark.circle.fill" : "speaker.wave.2.fill",
                    tint: isSelected ? AmberTheme.accentGreen : AmberTheme.accent
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.accentGreen)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(AmberTheme.accentGreen.opacity(0.10), in: Capsule())
                }
            }
            .frame(minHeight: 64)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct TTSMenuRow<MenuContent: View>: View {
    let title: String
    let value: String
    @ViewBuilder let menuContent: MenuContent

    var body: some View {
        Menu {
            menuContent
        } label: {
            HStack(spacing: 10) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .frame(minHeight: 52)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
    }
}

private struct TTSSettingsDivider: View {
    var body: some View {
        Divider()
            .overlay(AmberTheme.borderSoft)
            .padding(.leading, 14)
    }
}

private struct TTSPreviewRow: View {
    let isSpeaking: Bool
    let engineLabel: String

    var body: some View {
        HStack(spacing: 12) {
            TTSIcon(
                systemName: isSpeaking ? "stop.fill" : "play.fill",
                tint: isSpeaking ? AmberTheme.accentRed : AmberTheme.accent
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(isSpeaking ? "停止试听" : "播放试听")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Text(isSpeaking ? "正在使用「\(engineLabel)」播放测试文本" : "使用当前引擎「\(engineLabel)」流式试听")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted2)
        }
        .frame(minHeight: 62)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct TTSIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(tint.opacity(0.13), lineWidth: 0.5)
            }
    }
}

private struct TTSSettingsNote: View {
    let text: String
    var tint: Color = AmberTheme.muted

    init(_ text: String, tint: Color = AmberTheme.muted) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(tint)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 7)
    }
}

#Preview {
    NavigationStack {
        TTSSettingsView(sharedSettings: IOSSharedSettingsStore())
    }
}

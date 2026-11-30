import AppKit
import SwiftUI

/// Dedicated macOS Settings tab for「语音与朗读」:
/// - Voice call engine mode (`全能模式` vs `ChatGPT 极速语音` + 9 official voices)
/// - Embedded standalone Codex voice OAuth slot (`__amber_codex_voice__`, isolated from SIWC chat providers)
/// - Unified TTS profiles (System `AVSpeechSynthesizer` + OpenAI-compatible / MiniMax / CosyVoice)
/// - Voice call interruption & ASR track preferences + one-click preview
struct DesktopVoiceSettingsView: View {
    @Bindable var settings: DesktopSettings
    let speech: DesktopSpeechPlayer?

    @State private var previewMessageID = UUID()
    @State private var isCreatingProfile = false
    @State private var editingProfile: TtsEngineProfile?
    @State private var deletionError: String?

    @State private var signedInCodexAccount: DesktopCodexVoiceAccountSummary?
    @State private var signedInSiwcEmail: String?
    @State private var codexDeviceAuth: IOSCodexDeviceAuthorization?
    @State private var codexAuthBusy = false
    @State private var codexAuthStatus: String?
    @State private var codexAuthFailed = false
    @State private var codexAuthTask: Task<Void, Never>?

    @State private var cloudAsrKeyDraft = ""
    @State private var cloudAsrKeySavedMessage: String?

    private var voiceSettings: DesktopVoiceSettings { settings.voiceSettings }
    private var activeProfile: TtsEngineProfile { settings.activeTtsProfile() }

    var body: some View {
        Form {
            callModeSection
            ttsEngineSection
            previewSection
            callPreferencesSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            refreshVoiceAuthState()
        }
        .onDisappear {
            cancelCodexVoiceLogin()
            if speech?.currentMessageID == previewMessageID {
                speech?.stop()
            }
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
        .alert("无法删除语音引擎", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("好", role: .cancel) { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
    }

    // MARK: - Section 1: Call Mode + Embedded Codex Voice Login

    private var callModeSection: some View {
        let isCodexSelected = voiceSettings.callEngineMode == .codexRealtime
        return Section("通话模式") {
            Picker("语音通话模式", selection: Binding(
                get: { settings.voiceSettings.callEngineMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.callEngineMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                ForEach(DesktopVoiceCallEngineMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Text(voiceSettings.callEngineMode.detail)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if isCodexSelected || signedInCodexAccount != nil {
                Picker("ChatGPT 极速音色", selection: Binding(
                    get: { settings.voiceSettings.codexRealtimeVoice },
                    set: { voice in
                        var updated = settings.voiceSettings
                        updated.codexRealtimeVoice = voice
                        settings.voiceSettings = updated
                    }
                )) {
                    ForEach(CodexRealtimeVoice.allCases) { voice in
                        Text(voice.displayName).tag(voice)
                    }
                }
            }

            codexVoiceAuthBlock(isCodexSelected: isCodexSelected)
        }
    }

    @ViewBuilder
    private func codexVoiceAuthBlock(isCodexSelected: Bool) -> some View {
        if let account = signedInCodexAccount {
            HStack(spacing: 8) {
                Label("已授权 ChatGPT 语音通道", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesktopTheme.accentInk)
                Spacer(minLength: 8)
                Text(account.displayLabel)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if account.providerId == DesktopCodexVoiceAuthSlot.providerId {
                    Button("退出语音授权") {
                        logoutStandaloneCodexVoice()
                    }
                    .disabled(codexAuthBusy)
                }
            }
            if account.providerId != DesktopCodexVoiceAuthSlot.providerId {
                Text("当前复用已登录的「\(account.providerName)」Codex 凭证，不会影响官方 SIWC 聊天服务商。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        } else {
            if isCodexSelected, let siwcEmail = signedInSiwcEmail {
                Label(
                    "已检测到官方 SIWC 聊天登录（\(siwcEmail)），极速语音走 Codex 实时通道，点下方按钮单独授权即可（不影响现有 SIWC 聊天）。",
                    systemImage: "info.circle.fill"
                )
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.accentInk)
                .fixedSize(horizontal: false, vertical: true)
            } else if isCodexSelected {
                Label(
                    "尚未授权 ChatGPT 语音通道（Codex）；点击下方按钮完成独立授权，或随时切回全能模式。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if codexAuthBusy {
                    ProgressView().controlSize(.small)
                    Button("取消授权") { cancelCodexVoiceLogin() }
                } else {
                    Button("授权 ChatGPT 语音通道（Codex）") {
                        startStandaloneCodexVoiceLogin()
                    }
                    .buttonStyle(.desktopProminent)
                }
                Text("独立存储于语音专用钥匙串槽位，不干扰聊天服务商。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }

            if let auth = codexDeviceAuth {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("一次性验证码：")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                        Text(auth.userCode)
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .foregroundStyle(DesktopTheme.ink)
                            .textSelection(.enabled)
                        Button("复制并打开浏览器") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(auth.userCode, forType: .string)
                            if let url = URL(string: auth.verificationUrl) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    Text("在浏览器输入上方验证码并登录 ChatGPT 账号，完成后此处会自动生效。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .padding(10)
                .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
            }
        }

        if let codexAuthStatus {
            Label(codexAuthStatus, systemImage: codexAuthFailed ? "exclamationmark.circle" : "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(codexAuthFailed ? DesktopTheme.danger : DesktopTheme.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Section 2: Unified Streaming TTS Engines

    private var ttsEngineSection: some View {
        Section("朗读与通话 TTS 引擎") {
            Picker("当前激活引擎", selection: Binding(
                get: { settings.voiceSettings.activeTtsProfileId },
                set: { settings.selectActiveTtsProfile(id: $0) }
            )) {
                Text("系统语音（离线兜底）").tag(TtsEngineProfile.systemProfileId)
                ForEach(voiceSettings.profiles) { profile in
                    Text("\(profile.name) · \(profile.provider.displayName)").tag(profile.id)
                }
            }

            if let speech {
                Picker("系统兜底声音", selection: $settings.speechVoiceIdentifier) {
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
                Text("系统语速")
                Text("慢").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                Slider(value: $settings.speechRate, in: 0.2...0.6, step: 0.05).frame(maxWidth: 240)
                Text("快").font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            }

            if !voiceSettings.profiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(voiceSettings.profiles) { profile in
                        HStack(spacing: 10) {
                            Image(systemName: activeProfile.id == profile.id ? "checkmark.circle.fill" : "waveform")
                                .foregroundStyle(activeProfile.id == profile.id ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(profile.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(DesktopTheme.ink)
                                    Text(profile.provider.displayName)
                                        .font(.system(size: 11))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(DesktopTheme.paperDeep, in: Capsule())
                                }
                                Text("\(profile.model) · \(profile.voiceId) · \(settings.hasStoredTtsApiKey(for: profile) ? "Key 已就绪" : "缺少 Key")")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                            }
                            Spacer()
                            if activeProfile.id != profile.id {
                                Button("启用") { settings.selectActiveTtsProfile(id: profile.id) }
                                    .buttonStyle(.borderless)
                            }
                            Button("编辑") { editingProfile = profile }
                                .buttonStyle(.borderless)
                            Button("删除", role: .destructive) {
                                if !settings.deleteTtsProfile(id: profile.id) {
                                    deletionError = "无法从系统钥匙串移除该引擎的 API Key，请解锁钥匙串后重试。"
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            HStack {
                Button("添加云端语音引擎…", systemImage: "plus") {
                    isCreatingProfile = true
                }
                Spacer()
                Text("支持 OpenAI 兼容 / MiniMax / CosyVoice，API Key 仅存于 macOS 钥匙串。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
    }

    // MARK: - Section 3: Preview

    private var previewSection: some View {
        Section("试听当前引擎") {
            HStack(spacing: 10) {
                Button {
                    guard let speech else { return }
                    if speech.isSpeaking {
                        speech.stop()
                    } else {
                        _ = speech.speak(
                            text: "你好，我是\(settings.assistantDisplayName)。现在聊天朗读和语音通话都会使用这套流式引擎。",
                            messageID: previewMessageID
                        )
                    }
                } label: {
                    Label(
                        speech?.isSpeaking == true ? "停止试听" : "试听（\(activeProfile.provider == .system ? "系统语音" : activeProfile.name)）",
                        systemImage: speech?.isSpeaking == true ? "stop.fill" : "play.fill"
                    )
                }
                .disabled(speech == nil)

                if speech?.isLoadingVoices == true {
                    ProgressView().controlSize(.small)
                }
            }
            if let notice = speech?.fallbackNotice ?? speech?.error, !notice.isEmpty {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.accentInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("云端 TTS 异常或离线时会自动分句无感降级到系统语音，不打断朗读与通话。")
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)
        }
    }

    // MARK: - Section 4: Call Preferences

    private var callPreferencesSection: some View {
        Section("全双工通话偏好") {
            Picker("打断策略", selection: Binding(
                get: { settings.voiceSettings.callInterruptMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.callInterruptMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                ForEach(IOSVoiceCallInterruptMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Text(voiceSettings.callInterruptMode.detail)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)

            Picker("语音识别（全能模式）", selection: Binding(
                get: { settings.voiceSettings.asrMode },
                set: { mode in
                    var updated = settings.voiceSettings
                    updated.asrMode = mode
                    settings.voiceSettings = updated
                }
            )) {
                ForEach(IOSVoiceASRMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Text(voiceSettings.asrMode.detail)
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)

            if voiceSettings.asrMode == .cloudOpenAI {
                let openAIProviders = settings.availableOpenAICompatibleChatProviders()
                if !openAIProviders.isEmpty {
                    Picker("复用服务商 Key", selection: Binding(
                        get: { settings.voiceSettings.cloudAsrLinkedProviderId ?? "" },
                        set: { value in
                            var updated = settings.voiceSettings
                            updated.cloudAsrLinkedProviderId = value.isEmpty ? nil : value
                            settings.voiceSettings = updated
                        }
                    )) {
                        Text("使用独立转写地址与 Key").tag("")
                        ForEach(openAIProviders) { provider in
                            Text("\(provider.name)（\(provider.hasApiKey ? "有 Key" : "无 Key")）").tag(provider.id)
                        }
                    }
                }
                if voiceSettings.cloudAsrLinkedProviderId == nil {
                    TextField("Whisper Base URL", text: Binding(
                        get: { settings.voiceSettings.cloudAsrBaseUrl },
                        set: { value in
                            var updated = settings.voiceSettings
                            updated.cloudAsrBaseUrl = value
                            settings.voiceSettings = updated
                        }
                    ), prompt: Text("https://api.openai.com/v1"))
                    HStack {
                        SecureField("独立 Whisper API Key", text: $cloudAsrKeyDraft, prompt: Text(voiceSettings.cloudAsrApiKeyRef != nil ? "已保存（输入新 Key 覆盖）" : "sk-…"))
                        Button("保存 Key") {
                            settings.setCloudAsrApiKey(cloudAsrKeyDraft)
                            cloudAsrKeyDraft = ""
                            cloudAsrKeySavedMessage = "云端转写 API Key 已更新至钥匙串。"
                        }
                    }
                    if let cloudAsrKeySavedMessage {
                        Text(cloudAsrKeySavedMessage).font(.system(size: 11.5)).foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                TextField("转写模型", text: Binding(
                    get: { settings.voiceSettings.cloudAsrModel },
                    set: { value in
                        var updated = settings.voiceSettings
                        updated.cloudAsrModel = value
                        settings.voiceSettings = updated
                    }
                ), prompt: Text("whisper-1"))
            }

            Toggle("通话时显示实时字幕", isOn: Binding(
                get: { settings.voiceSettings.showLiveTranscriptInCall },
                set: { show in
                    var updated = settings.voiceSettings
                    updated.showLiveTranscriptInCall = show
                    settings.voiceSettings = updated
                }
            ))
        }
    }

    // MARK: - Standalone Codex Voice Login Actions

    private func refreshVoiceAuthState() {
        signedInCodexAccount = settings.signedInCodexVoiceAccount()
        signedInSiwcEmail = settings.signedInChatGptSiwcEmail()
    }

    private func startStandaloneCodexVoiceLogin() {
        cancelCodexVoiceLogin()
        codexAuthBusy = true
        codexAuthFailed = false
        codexAuthStatus = "正在获取 ChatGPT 语音通道授权码…"

        codexAuthTask = Task { @MainActor in
            let client = IOSCodexOAuthClient(providerId: DesktopCodexVoiceAuthSlot.providerId)
            do {
                let auth = try await client.requestDeviceCode()
                guard !Task.isCancelled else { return }
                codexDeviceAuth = auth
                codexAuthStatus = "已生成验证码，请在浏览器完成 ChatGPT 授权。"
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
                codexAuthStatus = "ChatGPT 语音通道已授权并保存至钥匙串。"
                refreshVoiceAuthState()
            } catch is CancellationError {
                codexAuthBusy = false
            } catch {
                codexDeviceAuth = nil
                codexAuthBusy = false
                codexAuthFailed = true
                codexAuthStatus = "授权失败：\(error.localizedDescription)"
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
        codexAuthStatus = "已退出独立语音通道授权。"
        refreshVoiceAuthState()
    }
}

// MARK: - Cloud TTS Engine Editor Sheet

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
    @State private var errorMessage: String?

    init(
        settings: DesktopSettings,
        initialProfile: TtsEngineProfile?,
        onSave: @escaping (TtsEngineProfile, String?) -> Bool
    ) {
        self.settings = settings
        self.initialProfile = initialProfile
        self.onSave = onSave
        let kind = initialProfile?.provider ?? .openaiCompatible
        _name = State(initialValue: initialProfile?.name ?? kind.displayName)
        _provider = State(initialValue: kind == .system ? .openaiCompatible : kind)
        _baseUrl = State(initialValue: initialProfile?.baseUrl ?? kind.defaultBaseUrl)
        _linkedProviderId = State(initialValue: initialProfile?.linkedChatProviderId ?? "")
        _groupId = State(initialValue: initialProfile?.groupId ?? "")
        _model = State(initialValue: initialProfile?.model ?? kind.defaultModel)
        _voiceId = State(initialValue: initialProfile?.voiceId ?? kind.defaultVoiceId)
        _speed = State(initialValue: initialProfile?.speed ?? 1.0)
        _instructions = State(initialValue: initialProfile?.instructions ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(initialProfile == nil ? "新增云端语音引擎" : "编辑云端语音引擎")
                .font(DesktopTheme.serif(size: 20, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)

            Form {
                TextField("显示名称", text: $name)
                Picker("服务类型", selection: $provider) {
                    ForEach(TtsProviderKind.allCases.filter { $0 != .system }) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: provider) { _, next in
                    if initialProfile == nil {
                        name = next.displayName
                        baseUrl = next.defaultBaseUrl
                        model = next.defaultModel
                        voiceId = next.defaultVoiceId
                    }
                    if next != .openaiCompatible {
                        linkedProviderId = ""
                    }
                }

                if provider == .openaiCompatible {
                    let chatProviders = settings.availableOpenAICompatibleChatProviders()
                    if !chatProviders.isEmpty {
                        Picker("凭据来源", selection: $linkedProviderId) {
                            Text("独立地址与 API Key").tag("")
                            ForEach(chatProviders) { p in
                                Text("复用「\(p.name)」").tag(p.id)
                            }
                        }
                    }
                }

                if linkedProviderId.isEmpty {
                    TextField("Base URL", text: $baseUrl, prompt: Text(provider.defaultBaseUrl))
                    SecureField(
                        "API Key",
                        text: $apiKeyInput,
                        prompt: Text(initialProfile != nil ? "留空保持已存钥匙串 Key" : "sk-…")
                    )
                }

                if provider == .minimax {
                    TextField("GroupId（可选）", text: $groupId)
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
                    TextField("音色 ID", text: $voiceId)
                    Menu("预设") {
                        ForEach(provider.voicePresets, id: \.id) { preset in
                            Button(preset.label) { voiceId = preset.id }
                        }
                    }
                    .fixedSize()
                }

                HStack {
                    Text("语速")
                    Slider(value: $speed, in: 0.5...2.0, step: 0.05)
                    Text(String(format: "%.2fx", speed)).monospacedDigit().frame(width: 44, alignment: .trailing)
                }

                TextField(
                    provider == .minimax ? "情感标签（可选，如 happy / neutral）" : "风格指令（可选，如 温暖自然）",
                    text: $instructions
                )
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
            }

            HStack {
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
            errorMessage = "请填写语音引擎名称。"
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
            voiceId: voiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultVoiceId : voiceId.trimmingCharacters(in: .whitespacesAndNewlines),
            speed: speed,
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            streaming: true
        )
        let keyArg = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiKeyInput
        if onSave(profile, keyArg) {
            dismiss()
        } else {
            errorMessage = linkedProviderId.isEmpty
                ? "无法保存 API Key 到钥匙串，请检查 Key 并解锁钥匙串后重试。"
                : "所选聊天服务商缺少有效的 API Key 或 HTTPS 地址，无法复用。"
        }
    }
}

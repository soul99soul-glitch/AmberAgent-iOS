import SwiftUI
import AVFoundation
import CoreBluetooth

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
    @State private var customVoiceError: String?
    @State private var dashModelDraft: String?
    @FocusState private var editingDashModel: Bool
    @State private var qwenCredentialHint = ""
    @State private var isEditingInlineGeminiASRKey = false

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
    }

    private var previewLanguage: String {
        IOSTTSPlayer.resolvedAppLanguageCode(selectedLanguage: selectedLanguage)
    }

    private var previewSpeechText: String {
        IOSAppLocalization.string(
            "你好，这是 Amber 的语音试听。",
            defaultValue: "你好，这是 Amber 的语音试听。",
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
                        AutomaticReadoutSection()
                        voiceCallSection
                        readingVoiceSection
                        callPreferencesSection
                        IdeaRingSettingsSection()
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
                navigationTitle: "语音账号",
                headerTitle: "登录 ChatGPT 账号",
                headerSubtitle: "用于极速语音通话，不影响你的聊天服务配置",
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
        .alert("暂时无法删除该声音，请稍后重试。", isPresented: $profileDeletionFailed) {
            Button("好", role: .cancel) {}
        }
    }

    // MARK: - Header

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

            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    // MARK: - Group 1: 语音通话

    private var voiceCallSection: some View {
        let codexAccount = signedInCodexAccount
        let geminiConfig = sharedSettings.resolvedGeminiLiveConfiguration()
        let isRealtimeSelected = voiceSettings.callEngineMode.isRealtime
        let isGeminiSelected = voiceSettings.callEngineMode == .geminiLive
        let isDashScope = voiceSettings.callEngineMode == .dashscopeRealtime

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "语音通话")

            AmberFormGroup {
                TTSRadioRow(
                    title: "极速语音",
                    subtitle: "真人感实时对话",
                    isSelected: isRealtimeSelected
                ) {
                    var updated = voiceSettings
                    if !updated.callEngineMode.isRealtime {
                        if codexAccount != nil { updated.callEngineMode = .codexRealtime }
                        else if geminiConfig != nil { updated.callEngineMode = .geminiLive }
                        else if sharedSettings.resolvedDashScopeRealtime() != nil { updated.callEngineMode = .dashscopeRealtime }
                        else { updated.callEngineMode = .codexRealtime }
                        sharedSettings.voiceSettings = updated
                    }
                }

                TTSSettingsDivider()

                TTSRadioRow(
                    title: "标准语音",
                    subtitle: "使用当前对话模型与朗读声音",
                    isSelected: !isRealtimeSelected
                ) {
                    var updated = voiceSettings
                    updated.callEngineMode = .cascaded
                    sharedSettings.voiceSettings = updated
                }

                if isRealtimeSelected {
                    TTSSettingsDivider()

                    TTSMenuRow(
                        title: "实时引擎",
                        value: isDashScope ? "阿里云百炼" : (isGeminiSelected ? "Gemini Live" : "Codex Realtime")
                    ) {
                        Button {
                            var updated = voiceSettings
                            updated.callEngineMode = .codexRealtime
                            sharedSettings.voiceSettings = updated
                        } label: {
                            if voiceSettings.callEngineMode == .codexRealtime {
                                Label("Codex Realtime（ChatGPT）", systemImage: "checkmark")
                            } else {
                                Text("Codex Realtime（ChatGPT）")
                            }
                        }

                        Button {
                            var updated = voiceSettings
                            updated.callEngineMode = .geminiLive
                            sharedSettings.voiceSettings = updated
                        } label: {
                            if isGeminiSelected {
                                Label("Gemini Live", systemImage: "checkmark")
                            } else {
                                Text("Gemini Live")
                            }
                        }
                        Button {
                            var updated = voiceSettings
                            updated.callEngineMode = .dashscopeRealtime
                            sharedSettings.voiceSettings = updated
                        } label: {
                            if isDashScope { Label("阿里云百炼实时语音", systemImage: "checkmark") }
                            else { Text("阿里云百炼实时语音") }
                        }
                    }

                    TTSSettingsDivider()

                    if isDashScope {
                        dashScopeFields
                    } else if isGeminiSelected {
                        TTSMenuRow(
                            title: "音色",
                            value: voiceSettings.geminiLiveVoice.shortLabel
                        ) {
                            ForEach(GeminiLiveVoice.allCases) { voice in
                                Button {
                                    var updated = voiceSettings
                                    updated.geminiLiveVoice = voice
                                    do {
                                        try sharedSettings.saveGeminiLiveCustomVoice("")
                                        customVoiceError = nil
                                    } catch {
                                        customVoiceError = error.localizedDescription
                                        return
                                    }
                                    sharedSettings.voiceSettings = updated
                                } label: {
                                    if voiceSettings.geminiLiveVoice == voice {
                                        Label(voice.pickerLabel, systemImage: "checkmark")
                                    } else {
                                        Text(voice.pickerLabel)
                                    }
                                }
                            }
                        }

                        TTSSettingsDivider()

                        TTSMenuRow(
                            title: "模型",
                            value: voiceSettings.geminiLiveModel.shortLabel
                        ) {
                            ForEach(GeminiLiveModel.allCases) { model in
                                Button {
                                    var updated = voiceSettings
                                    updated.geminiLiveModel = model
                                    sharedSettings.voiceSettings = updated
                                } label: {
                                    if voiceSettings.geminiLiveModel == model {
                                        Label(model.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(model.displayName)
                                    }
                                }
                            }
                        }

                        TTSSettingsDivider()

                        if voiceSettings.geminiLiveModel == .duplex {
                            Text("英文优先 · 重叠全双工实验").font(.caption).foregroundStyle(AmberTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
                        }
                        TextField(voiceSettings.geminiLiveModel == .duplex ? "预设音色名（不支持复刻）" : "自定义音色名或复刻 ID",
                                  text: Binding(get: { sharedSettings.geminiLiveCustomVoice }, set: { value in
                            do {
                                try sharedSettings.saveGeminiLiveCustomVoice(value)
                                customVoiceError = nil
                            } catch { customVoiceError = error.localizedDescription }
                        }))
                        .privacySensitive().textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.subheadline).frame(minHeight: 46).padding(.horizontal, 16)
                        if let customVoiceError { Text(customVoiceError).font(.caption).foregroundStyle(AmberTheme.accentRed) }
                        TTSSettingsDivider()
                        GeminiLiveConnectionFields(sharedSettings: sharedSettings, configuration: geminiConfig)
                    } else {
                        TTSMenuRow(
                            title: "音色",
                            value: voiceSettings.codexRealtimeVoice.shortLabel
                        ) {
                            ForEach(CodexRealtimeVoice.Group.allCases, id: \.self) { group in
                                Section(group.rawValue) {
                                    ForEach(group.voices) { voice in
                                        Button {
                                            var updated = voiceSettings
                                            updated.codexRealtimeVoice = voice
                                            sharedSettings.voiceSettings = updated
                                        } label: {
                                            if voiceSettings.codexRealtimeVoice == voice {
                                                Label(voice.pickerLabel, systemImage: "checkmark")
                                            } else {
                                                Text(voice.pickerLabel)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .menuOrder(.fixed)

                        TTSSettingsDivider()

                        voiceAccountRow(codexAccount: codexAccount)
                    }
                }

                TTSSettingsDivider()
                TTSMenuRow(title: "陪伴拾音", value: voiceSettings.companionNearFieldMode.title) {
                    ForEach(CompanionNearFieldMode.allCases, id: \.self) { mode in
                        Button {
                            var updated = voiceSettings
                            updated.companionNearFieldMode = mode
                            sharedSettings.voiceSettings = updated
                        } label: {
                            if mode == voiceSettings.companionNearFieldMode {
                                Label(mode.title, systemImage: "checkmark")
                            } else {
                                Text(mode.title)
                            }
                        }
                        .disabled(mode == .voiceLock && VoiceLockSettings.shared.status?.ready != true)
                    }
                }
                .menuOrder(.fixed)
                TTSSettingsDivider()
                VoiceLockSettingsRow(settings: sharedSettings, activity: .shared,
                                     selected: voiceSettings.companionNearFieldMode == .voiceLock)
            }

        }
    }

    private func voiceInput(_ title: String, _ path: WritableKeyPath<IOSVoiceSettings, String>) -> some View {
        TextField(title, text: Binding(
            get: { voiceSettings[keyPath: path] },
            set: { value in
                var updated = voiceSettings
                updated[keyPath: path] = value
                sharedSettings.voiceSettings = updated
            }
        ))
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .font(.subheadline).frame(minHeight: 46).padding(.horizontal, 16)
    }

    private func commitDashModel() {
        guard let draft = dashModelDraft else { return }
        dashModelDraft = nil
        var updated = voiceSettings
        let id = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.dashScopeVoice.model = id.isEmpty ? DashScopeVoiceOptions.defaultModel : id
        sharedSettings.voiceSettings = updated
    }

    @ViewBuilder private var dashScopeFields: some View {
        let options = voiceSettings.dashScopeVoice
        TTSMenuRow(title: "模型", value: options.isLive ? "Qwen-Audio-4-Live" : options.modelID) {
            ForEach(DashScopeVoiceOptions.models, id: \.self) { model in
                Button(model == DashScopeVoiceOptions.liveModel ? "Qwen-Audio-4-Live · 原生全双工" : model) {
                    var updated = voiceSettings
                    dashModelDraft = nil
                    editingDashModel = false
                    updated.dashScopeVoice.model = model
                    sharedSettings.voiceSettings = updated
                }
            }
        }
        TextField("模型 ID", text: Binding(
            get: { dashModelDraft ?? options.modelID },
            set: { dashModelDraft = $0 }
        ))
        .focused($editingDashModel)
        .onSubmit { commitDashModel() }
        .onChange(of: editingDashModel) { _, editing in
            if !editing { commitDashModel() }
        }
        .onDisappear { commitDashModel() }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .font(.subheadline).frame(minHeight: 46).padding(.horizontal, 16)
        TTSSettingsDivider()
        TTSMenuRow(title: "音色", value: options.effectiveVoice) {
            ForEach(options.voices, id: \.self) { voice in
                Button(voice) {
                    var updated = voiceSettings
                    updated.dashScopeVoice.voice = voice
                    sharedSettings.voiceSettings = updated
                }
            }
        }
        voiceInput("音色名或复刻 ID", \.dashScopeVoice.voice)
        TTSSettingsDivider()
        if options.isLive || options.isOmni38 {
            TextField("工作空间 ID（已填专属地址可留空）", text: Binding(
                get: { voiceSettings.dashScopeVoice.workspaceID ?? "" },
                set: { value in
                    var updated = voiceSettings
                    updated.dashScopeVoice.workspaceID = value
                    sharedSettings.voiceSettings = updated
                }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.subheadline).frame(minHeight: 46).padding(.horizontal, 16)
            TTSMenuRow(title: "地域", value: options.region == .singapore ? "新加坡" : "北京") {
                ForEach(DashScopeVoiceOptions.Region.allCases, id: \.rawValue) { region in
                    Button(region == .singapore ? "新加坡" : "北京") {
                        var updated = voiceSettings
                        updated.dashScopeVoice.region = region
                        sharedSettings.voiceSettings = updated
                    }
                }
            }
            TTSSettingsDivider()
        }
        if !options.isLive {
            TTSMenuRow(title: "说话检测", value: options.vad == .semantic ? "语义优先" : "声音检测") {
                ForEach(DashScopeVAD.allCases, id: \.rawValue) { mode in
                    Button(mode == .semantic ? "语义优先" : "声音检测") {
                        var updated = voiceSettings
                        updated.dashScopeVoice.vad = mode
                        sharedSettings.voiceSettings = updated
                    }
                }
            }
            TTSSettingsDivider()
        }
        DashScopeConnectionFields(sharedSettings: sharedSettings)
    }

    @ViewBuilder
    private func voiceAccountRow(codexAccount: IOSCodexVoiceAccountSummary?) -> some View {
        if let codexAccount {
            let isStandaloneSlot = codexAccount.providerId == IOSCodexVoiceAuthSlot.providerId
            let label = codexAccount.compactAccountLabel
            if isStandaloneSlot {
                Button {
                    showCodexVoiceLoginSheet = true
                } label: {
                    TTSValueRowContent(
                        title: "账号",
                        value: label,
                        valueColor: AmberTheme.muted,
                        truncationMode: .middle,
                        showsChevron: true
                    )
                }
                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
            } else {
                TTSValueRowContent(
                    title: "账号",
                    value: label,
                    valueColor: AmberTheme.muted,
                    truncationMode: .middle,
                    showsChevron: false
                )
            }
        } else {
            Button {
                showCodexVoiceLoginSheet = true
            } label: {
                TTSValueRowContent(
                    title: "账号",
                    value: "去登录",
                    valueColor: AmberTheme.accent,
                    truncationMode: .tail,
                    showsChevron: true
                )
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
        }
    }

    // MARK: - Group 2: 朗读声音

    private var readingVoiceSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "朗读声音")

            AmberFormGroup {
                TTSRadioRow(
                    title: "系统声音",
                    subtitle: "本机自带",
                    isSelected: activeProfile.provider == .system
                ) {
                    sharedSettings.selectActiveTtsProfile(id: TtsEngineProfile.systemProfileId)
                }

                ForEach(voiceSettings.profiles) { profile in
                    TTSSettingsDivider()
                    cloudVoiceRow(profile)
                }

                TTSSettingsDivider()

                TTSMenuRow(
                    title: "语速",
                    value: TTSSpeed.nearest(to: activeSpeed).title,
                    usesMonospacedValue: true
                ) {
                    ForEach(TTSSpeed.allCases) { speed in
                        Button {
                            setActiveSpeed(speed.multiplier)
                        } label: {
                            if TTSSpeed.nearest(to: activeSpeed) == speed {
                                Label(speed.title, systemImage: "checkmark")
                            } else {
                                Text(speed.title)
                            }
                        }
                    }
                }

                TTSSettingsDivider()

                Button {
                    togglePreviewSpeech()
                } label: {
                    HStack(spacing: 12) {
                        Text(ttsPlayer.isSpeaking ? "停止试听" : "试听声音")
                            .font(.body)
                            .foregroundStyle(ttsPlayer.isSpeaking ? AmberTheme.accentRed : AmberTheme.foreground)
                            .lineLimit(1)

                        Spacer(minLength: 12)

                        Image(systemName: ttsPlayer.isSpeaking ? "stop.fill" : "play.fill")
                            .font(.subheadline)
                            .foregroundStyle(ttsPlayer.isSpeaking ? AmberTheme.accentRed : AmberTheme.accent)
                            .frame(width: 20, height: 20)
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
                .accessibilityLabel(ttsPlayer.isSpeaking ? "停止试听" : "试听声音")

                TTSSettingsDivider()

                Button {
                    isCreatingProfile = true
                } label: {
                    HStack(spacing: 12) {
                        Text("添加声音")
                            .font(.body)
                            .foregroundStyle(AmberTheme.accent)
                            .lineLimit(1)

                        Spacer(minLength: 12)

                        Image(systemName: "plus")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AmberTheme.accent)
                            .frame(width: 20, height: 20)
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
            }

            if let notice = ttsPlayer.fallbackNotice ?? ttsPlayer.lastError, !notice.isEmpty {
                TTSSettingsNote(notice, tint: AmberTheme.accentRed)
            }
        }
    }

    private func cloudVoiceRow(_ profile: TtsEngineProfile) -> some View {
        let isSelected = voiceSettings.activeTtsProfileId == profile.id
        let hasKey = sharedSettings.hasStoredTtsApiKey(for: profile)
        let subtitle = hasKey
            ? "\(profile.provider.shortLabel) · \(profile.voiceDisplayLabel)"
            : "未配置密钥"

        return HStack(spacing: 8) {
            Button {
                sharedSettings.selectActiveTtsProfile(id: profile.id)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(hasKey ? AmberTheme.muted : AmberTheme.accentRed)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(width: 20, height: 20)
                        .opacity(isSelected ? 1 : 0)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 60)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Menu {
                Button("编辑") {
                    editingProfile = profile
                }
                Button("删除", role: .destructive) {
                    profileDeletionFailed = !sharedSettings.deleteTtsProfile(id: profile.id)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.muted)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("管理 \(profile.name)")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 2)
    }

    private var activeSpeed: Double {
        activeProfile.provider == .system ? voiceSettings.systemSpeechSpeed : activeProfile.clampedSpeed
    }

    private func setActiveSpeed(_ multiplier: Double) {
        if activeProfile.provider == .system {
            sharedSettings.setSystemSpeechSpeed(multiplier)
        } else {
            var updated = voiceSettings
            if let idx = updated.profiles.firstIndex(where: { $0.id == activeProfile.id }) {
                updated.profiles[idx].speed = min(max(multiplier, 0.5), 2.0)
                sharedSettings.voiceSettings = updated
            }
        }
    }

    private func togglePreviewSpeech() {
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
    }

    // MARK: - Group 3: 通话偏好

    private var callPreferencesSection: some View {
        let geminiConfig = sharedSettings.resolvedGeminiLiveConfiguration()
        let showsTopGeminiKeyField = voiceSettings.callEngineMode == .geminiLive
        let isGeminiTranscribeSelected = voiceSettings.asrMode == .geminiTranscribeLive
        let showsInlineGeminiASRKey = isGeminiTranscribeSelected && !showsTopGeminiKeyField && (geminiConfig == nil || isEditingInlineGeminiASRKey)

        return VStack(spacing: 0) {
            AmberSectionLabel(text: "通话偏好")

            AmberFormGroup {
                if !voiceSettings.callEngineMode.isRealtime {
                    TTSMenuRow(
                        title: "打断方式",
                        value: voiceSettings.callInterruptMode.shortLabel
                    ) {
                        ForEach(IOSVoiceCallInterruptMode.allCases) { mode in
                            Button {
                                var updated = voiceSettings
                                updated.callInterruptMode = mode
                                sharedSettings.voiceSettings = updated
                            } label: {
                                if voiceSettings.callInterruptMode == mode {
                                    Label(mode.shortLabel, systemImage: "checkmark")
                                } else {
                                    Text(mode.shortLabel)
                                }
                            }
                        }
                    }

                    TTSSettingsDivider()
                }

                TTSMenuRow(title: "音视频转写", value: voiceSettings.mediaAsrMode.label) {
                    ForEach(MediaASRMode.allCases, id: \.self) { mode in
                        Button {
                            sharedSettings.voiceSettings.mediaAsrMode = mode
                        } label: {
                            if voiceSettings.mediaAsrMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Text(mode.label)
                            }
                        }
                    }
                }
                TTSSettingsDivider()

                TTSMenuRow(
                    title: "语音识别",
                    value: voiceSettings.asrMode.shortLabel
                ) {
                    ForEach(IOSVoiceASRMode.selectableCases(current: voiceSettings.asrMode)) { mode in
                        Button {
                            var updated = voiceSettings
                            updated.asrMode = mode
                            sharedSettings.voiceSettings = updated
                            if mode != .geminiTranscribeLive {
                                isEditingInlineGeminiASRKey = false
                            }
                        } label: {
                            if voiceSettings.asrMode == mode {
                                Label(mode.shortLabel, systemImage: "checkmark")
                            } else {
                                Text(mode.shortLabel)
                            }
                            Text(mode.detail)
                        }
                    }
                }

                if voiceSettings.asrMode == .qwenAudio4ASR {
                    Text(qwenCredentialHint)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                        .task(id: sharedSettings.revision) {
                            qwenCredentialHint = QwenAudio4ASRWireProtocol.credentialHint(
                                sharedSettings.resolvedDashScopeRealtime(), options: voiceSettings.dashScopeVoice)
                        }
                } else if showsInlineGeminiASRKey {
                    TTSSettingsDivider()
                    GeminiLiveConnectionFields(
                        sharedSettings: sharedSettings,
                        configuration: geminiConfig,
                        onEditingChanged: { editing in
                            isEditingInlineGeminiASRKey = editing
                        }
                    )
                } else if isGeminiTranscribeSelected, let geminiConfig {
                    Text(geminiKeyReuseHint(for: geminiConfig))
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                TTSSettingsDivider()

                HStack(spacing: 12) {
                    Text("实时字幕")
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)

                    Spacer(minLength: 12)

                    Toggle("", isOn: Binding(
                        get: { voiceSettings.showLiveTranscriptInCall },
                        set: { newValue in
                            var updated = voiceSettings
                            updated.showLiveTranscriptInCall = newValue
                            sharedSettings.voiceSettings = updated
                        }
                    ))
                    .labelsHidden()
                    .tint(AmberTheme.accent)
                }
                .frame(minHeight: 52)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
        }
    }

    private func geminiKeyReuseHint(for config: IOSGeminiLiveConfiguration) -> String {
        if config.providerId == IOSCredentialSideTable.geminiLiveCredentials {
            return "已复用 Gemini API Key"
        }
        return "已复用「\(config.providerName)」密钥"
    }

    // MARK: - Legacy Saved Records

    @ViewBuilder
    private var legacySavedSection: some View {
        let engines = sharedSettings.savedTtsEngines
        if !engines.isEmpty {
            VStack(spacing: 0) {
                AmberSectionLabel(text: "旧版记录")
                AmberFormGroup {
                    ForEach(Array(engines.enumerated()), id: \.offset) { index, engine in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(engine["name"] ?? "未命名")
                                    .font(.body)
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(1)
                                Text(engine["model"] ?? engine["engineType"] ?? "")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button(role: .destructive) {
                                sharedSettings.removeTtsEngine(at: index)
                            } label: {
                                Text("移除")
                                    .font(.subheadline)
                                    .foregroundStyle(AmberTheme.accentRed)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(minHeight: 52)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)

                        if index < engines.count - 1 {
                            TTSSettingsDivider()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Gemini Live Connection

private struct DashScopeConnectionFields: View {
    let sharedSettings: IOSSharedSettingsStore
    @State private var key = ""
    @State private var address = DashScopeRealtimeWire.defaultBase
    @State private var error: String?
    @State private var reuse: String?

    private func reload() {
        let config = sharedSettings.resolvedDashScopeRealtime()
        let dedicated = config?.providerId == IOSCredentialSideTable.dashScopeRealtimeCredentials
        key = dedicated ? config?.apiKey ?? "" : ""
        address = dedicated ? config?.baseUrl ?? DashScopeRealtimeWire.defaultBase : DashScopeRealtimeWire.defaultBase
        reuse = dedicated ? nil : config?.providerName
    }

    private func save(_ input: String, base: String) {
        do {
            try sharedSettings.saveDashScopeRealtime(apiKey: input, baseUrl: base)
            error = nil
            if input.isEmpty { reload() } else { reuse = nil }
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("API Key")
            TextField(reuse.map { "已复用「\($0)」密钥" } ?? "填写百炼 API Key", text: Binding(
                get: { key }, set: { key = $0; save($0, base: address) }
            ))
            .privacySensitive()
            .accessibilityIdentifier("voice.dashscopeRealtime.apiKey")
            DisclosureGroup("高级地址") {
                TextField("接口地址", text: Binding(get: { address }, set: {
                    address = $0
                    if !key.isEmpty { save(key, base: address) }
                })).keyboardType(.URL)
                if key.isEmpty { Text("自定义地址需填写专用密钥").font(.caption) }
            }
            if let error { Text(error).font(.caption).foregroundStyle(AmberTheme.accentRed) }
        }
        .font(.subheadline).textInputAutocapitalization(.never).autocorrectionDisabled()
        .padding(.horizontal, 16).padding(.vertical, 12).onAppear { reload() }
    }
}

private struct GeminiLiveConnectionFields: View {
    let sharedSettings: IOSSharedSettingsStore
    var onEditingChanged: ((Bool) -> Void)? = nil

    private enum Field: Hashable { case apiKey, endpoint }
    @FocusState private var focusedField: Field?
    @State private var apiKey: String
    @State private var baseUrl: String
    @State private var keyWasEdited = false
    @State private var showsAddress = false
    @State private var saveError: String?
    @State private var debounceSaveTask: Task<Void, Never>?

    init(
        sharedSettings: IOSSharedSettingsStore,
        configuration: IOSGeminiLiveConfiguration?,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self.sharedSettings = sharedSettings
        self.onEditingChanged = onEditingChanged
        _apiKey = State(initialValue: configuration?.apiKey ?? "")
        _baseUrl = State(initialValue: configuration?.baseUrl ?? IOSGeminiConstants.apiKeyDefaultBaseUrl)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("API Key")
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)

                TextField("填写 Gemini API Key", text: Binding(
                    get: { apiKey },
                    set: { value in
                        apiKey = value
                        keyWasEdited = true
                        onEditingChanged?(true)
                        debounceSaveTask?.cancel()
                        saveIfEdited()
                    }
                ))
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
                .foregroundStyle(AmberTheme.foreground)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: AmberTheme.radiusMedium))
                .privacySensitive()
                .focused($focusedField, equals: .apiKey)
                .submitLabel(.done)
                .accessibilityLabel("Gemini Live API Key")
                .accessibilityIdentifier("voice.geminiLive.apiKey")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            TTSSettingsDivider()

            DisclosureGroup("高级地址", isExpanded: $showsAddress) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("接口地址", text: Binding(
                        get: { baseUrl },
                        set: { value in
                            baseUrl = value
                            onEditingChanged?(true)
                            scheduleDebouncedSave()
                        }
                    ))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .foregroundStyle(AmberTheme.foreground)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: AmberTheme.radiusMedium))
                        .focused($focusedField, equals: .endpoint)
                        .submitLabel(.done)
                        .accessibilityLabel("Gemini Live 接口地址")
                        .accessibilityIdentifier("voice.geminiLive.endpoint")
                    Text("更换接口地址时，请填写对应的 API Key。")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                }
                .padding(.vertical, 6)
            }
            .tint(AmberTheme.muted)
            .foregroundStyle(AmberTheme.foreground)
            .frame(minHeight: 44)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.accentRed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
        .onSubmit {
            debounceSaveTask?.cancel()
            saveIfEdited()
            focusedField = nil
            onEditingChanged?(false)
        }
        .onChange(of: focusedField) { _, field in
            if field == nil {
                debounceSaveTask?.cancel()
                saveIfEdited()
                onEditingChanged?(false)
            } else {
                onEditingChanged?(true)
            }
        }
        .onChange(of: showsAddress) { _, expanded in
            if !expanded, focusedField == .endpoint { focusedField = nil }
        }
        .onDisappear {
            debounceSaveTask?.cancel()
            saveIfEdited()
            onEditingChanged?(false)
        }
    }

    private func scheduleDebouncedSave() {
        debounceSaveTask?.cancel()
        debounceSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            saveIfEdited()
        }
    }

    private func saveIfEdited() {
        let saved = sharedSettings.resolvedGeminiLiveConfiguration()
        let savedEndpoint = saved?.baseUrl ?? IOSGeminiConstants.apiKeyDefaultBaseUrl
        let endpoint = baseUrl.nilIfBlank ?? IOSGeminiConstants.apiKeyDefaultBaseUrl
        let input = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if keyWasEdited && input.isEmpty {
            do {
                try sharedSettings.clearGeminiLiveConfiguration()
                keyWasEdited = false
                saveError = nil
            } catch { saveError = error.localizedDescription }
            return
        }
        guard endpoint != savedEndpoint || (keyWasEdited && input != saved?.apiKey) else {
            if !keyWasEdited {
                apiKey = saved?.apiKey ?? ""
            }
            saveError = nil
            return
        }

        do {
            try sharedSettings.saveGeminiLiveConfiguration(apiKey: keyWasEdited ? input : "", baseUrl: endpoint)
            apiKey = input
            baseUrl = endpoint
            keyWasEdited = false
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Cloud Voice Editor Sheet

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
        _name = State(initialValue: initialProfile?.name ?? initialProvider.shortLabel)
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
                Section("声音服务") {
                    Picker("服务商", selection: $provider) {
                        ForEach([TtsProviderKind.openaiCompatible, .minimax, .cosyvoice]) { kind in
                            Text(kind.shortLabel).tag(kind)
                        }
                    }
                    .onChange(of: provider) { previous, newValue in
                        if newValue != .openaiCompatible {
                            linkedChatProviderId = nil
                        }
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedName.isEmpty || trimmedName == previous.shortLabel {
                            name = newValue.shortLabel
                        }
                        if initialProfile == nil {
                            baseUrl = newValue.defaultBaseUrl
                            model = newValue.defaultModel
                        }
                        if voiceId == previous.defaultVoiceId {
                            voiceId = newValue.defaultVoiceId
                        }
                    }

                    editableField("名称", text: $name, prompt: "给这个声音起个名字", capitalization: .sentences)
                }

                if provider == .openaiCompatible && !openAIChatProviders.isEmpty {
                    Section("连接方式") {
                        Picker("密钥来源", selection: Binding(
                            get: { linkedChatProviderId ?? "" },
                            set: { selected in
                                if selected.isEmpty {
                                    linkedChatProviderId = nil
                                } else {
                                    linkedChatProviderId = selected
                                    if let match = openAIChatProviders.first(where: { $0.id == selected }) {
                                        baseUrl = match.baseUrl
                                        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == TtsProviderKind.openaiCompatible.shortLabel {
                                            name = match.name
                                        }
                                    }
                                }
                            }
                        )) {
                            Text("手动填写").tag("")
                            ForEach(openAIChatProviders) { item in
                                Text("使用 \(item.name)").tag(item.id)
                            }
                        }
                    }
                }

                Section("服务配置") {
                    if linkedChatProviderId == nil {
                        editableField("接口地址", text: $baseUrl, prompt: provider.defaultBaseUrl, keyboard: .URL)
                        editableField(
                            "API Key",
                            text: $apiKeyInput,
                            prompt: hasExistingStoredKey ? "已保存密钥，留空保持不变" : "填写 API Key"
                        )
                        .privacySensitive()
                    } else {
                        LabeledContent("接口地址", value: openAIChatProviders.first { $0.id == linkedChatProviderId }?.baseUrl ?? baseUrl)
                        Text("将使用所选聊天服务的地址和密钥")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if provider == .minimax {
                        editableField("Group ID（可选）", text: $groupId)
                    }
                }

                Section("音色与语速") {
                    editableField("模型", text: $model, prompt: provider.defaultModel) {
                        Menu("选预设") {
                            ForEach(provider.modelPresets, id: \.self) { preset in
                                Button(preset) { model = preset }
                            }
                        }
                        .accessibilityLabel("选择模型预设")
                    }

                    editableField("音色编号", text: $voiceId, prompt: "填写自定义编号，留空用默认音色") {
                        Menu("选预设") {
                            ForEach(provider.voicePresets, id: \.id) { preset in
                                Button(preset.label) { voiceId = preset.id }
                            }
                        }
                        .accessibilityLabel("选择音色预设")
                    }

                    HStack {
                        Text("语速")
                        Spacer()
                        Text(String(format: "%.2f×", speed))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $speed, in: 0.5...2.0, step: 0.05)

                    if provider == .openaiCompatible || provider == .minimax {
                        editableField(
                            provider == .minimax ? "情绪风格（可选）" : "语气风格（可选）",
                            text: $instructions,
                            capitalization: .sentences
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
                if let initialProfile {
                    Section {
                        Button("删除声音", role: .destructive) {
                            if sharedSettings.deleteTtsProfile(id: initialProfile.id) {
                                dismiss()
                            } else {
                                validationMessage = "暂时无法删除该声音，请稍后重试。"
                            }
                        }
                    }
                }
            }
            .navigationTitle(initialProfile == nil ? "添加声音" : "编辑声音")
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

    private func editableField<Accessory: View>(
        _ title: String,
        text: Binding<String>,
        prompt: String = "",
        keyboard: UIKeyboardType = .default,
        capitalization: TextInputAutocapitalization = .never,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Spacer()
                accessory()
            }
            HStack {
                TextField(title, text: text, prompt: Text(prompt))
                    .keyboardType(keyboard)
                    .textInputAutocapitalization(capitalization)
                    .autocorrectionDisabled()
                if !text.wrappedValue.isEmpty {
                    Button {
                        text.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("清空\(title)")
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
            validationMessage = "请先填写声音名称"
            return
        }
        guard linkedChatProviderId != nil || CloudTTSClient.httpEndpoint(baseUrl: trimmedUrl, appending: "") != nil else {
            validationMessage = "请填写有效的接口地址"
            return
        }
        if linkedChatProviderId == nil && trimmedKey.isEmpty && !hasExistingStoredKey {
            validationMessage = "请填写 API Key，或选择已有聊天服务"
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
            voiceId: trimmedVoice,
            speed: speed,
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            streaming: true
        )
        guard onSave(profile, trimmedKey.isEmpty ? nil : trimmedKey) else {
            validationMessage = "暂时无法保存，请检查配置后重试"
            return
        }
        dismiss()
    }
}

// MARK: - Human-Readable Display Helpers

private extension GeminiLiveVoice {
    var shortLabel: String {
        rawValue
    }

    var pickerLabel: String {
        switch self {
        case .fola: "Fola · 默认"
        case .kore: "Kore · 沉稳清晰"
        case .puck: "Puck · 轻快活泼"
        case .charon: "Charon · 低沉稳重"
        case .fenrir: "Fenrir · 温暖有力"
        case .aoede: "Aoede · 清亮柔和"
        case .leda: "Leda · 温和知性"
        case .zephyr: "Zephyr · 清爽自然"
        case .orus: "Orus · 笃定从容"
        }
    }
}

private extension IOSCodexVoiceAccountSummary {
    var compactAccountLabel: String {
        if let email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return email.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return providerName
    }
}

private extension IOSVoiceCallInterruptMode {
    var shortLabel: String {
        switch self {
        case .auto: "自动"
        case .headphonesOnly: "仅耳机"
        case .pushToTalk: "按住说话"
        }
    }
}

private extension IOSVoiceASRMode {
    var shortLabel: String {
        switch self {
        case .onDevicePreferred: "系统识别"
        case .geminiTranscribeLive, .qwenAudio4ASR: title
        case .cloudOpenAI: "云端识别"
        }
    }
}

private extension TtsProviderKind {
    var shortLabel: String {
        switch self {
        case .system: "系统声音"
        case .openaiCompatible: "OpenAI 兼容"
        case .minimax: "MiniMax"
        case .cosyvoice: "CosyVoice"
        }
    }
}

private extension TtsEngineProfile {
    var voiceDisplayLabel: String {
        if voiceId.isEmpty { return "默认音色" }
        if let match = provider.voicePresets.first(where: { $0.id == voiceId }) {
            return match.label
        }
        return voiceId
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

private struct TTSRadioRow: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .frame(width: 20, height: 20)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 60)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "已选" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TTSValueRowContent: View {
    let title: String
    let value: String
    var valueColor: Color = AmberTheme.muted
    var usesMonospacedValue: Bool = false
    var truncationMode: Text.TruncationMode = .tail
    var showsChevron: Bool = true

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.body)
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 12)

            Text(value)
                .font(usesMonospacedValue ? .subheadline.monospacedDigit() : .subheadline)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .truncationMode(truncationMode)
                .multilineTextAlignment(.trailing)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.muted2)
            }
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private struct TTSMenuRow<MenuContent: View>: View {
    let title: String
    let value: String
    var usesMonospacedValue: Bool = false
    @ViewBuilder let menuContent: MenuContent

    var body: some View {
        Menu {
            menuContent
        } label: {
            TTSValueRowContent(
                title: title,
                value: value,
                valueColor: AmberTheme.muted,
                usesMonospacedValue: usesMonospacedValue,
                truncationMode: .tail,
                showsChevron: true
            )
        }
    }
}

private struct TTSSettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(AmberTheme.borderSoft)
            .frame(height: 0.5)
            .padding(.leading, 16)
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
            .padding(.top, 8)
    }
}

#Preview {
    NavigationStack {
        TTSSettingsView(sharedSettings: IOSSharedSettingsStore())
    }
}

private struct AutomaticReadoutSection: View {
    @AppStorage(RingSpeechPolicy.modeKey) private var readout = RingSpeechPolicy.Mode.full
    @AppStorage("ideaRing.readout.previousPrivacy") private var previousPrivacy = false

    var body: some View {
        AmberFormGroup {
            Toggle("自动播报", isOn: Binding(
                get: { readout != .off },
                set: { enabled in
                    if !enabled { previousPrivacy = readout == .privacy }
                    readout = .init(enabled: enabled, privacy: previousPrivacy)
                }
            ))
            .frame(minHeight: 56)
            .padding(.horizontal, 16)

            if readout != .off {
                TTSSettingsDivider()
                Toggle("外放隐私模式", isOn: Binding(
                    get: { readout == .privacy },
                    set: { readout = .init(enabled: true, privacy: $0) }
                ))
                .frame(minHeight: 52)
                .padding(.horizontal, 16)
            }
        }
        .foregroundStyle(AmberTheme.foreground)
        .tint(AmberTheme.accent)
        .padding(.top, 12)
        .onChange(of: readout) { _, _ in RingReadout.shared.newPress() }
    }
}

private struct IdeaRingSettingsSection: View {
    @AppStorage(RingSpeechPolicy.personaKey) private var persona = RingSpeechPolicy.Persona.headphones
    private let session = IdeaRingSession.shared

    private var status: String {
        if let message = session.message ?? session.dictation.error { return message }
        switch session.state {
        case .disconnected: return "未连接"
        case .scanning: return "扫描中"
        case .authorizing: return "等待语音授权"
        case .connecting: return "连接中"
        case .services: return "查找语音服务"
        case .characteristics: return "查找语音通道"
        case .subscribing: return "订阅语音"
        case .ready:
            switch session.dictation.phase {
            case .idle: return "已连接待机"
            case .listening: return "收音中"
            case .transcribing: return "转写中"
            }
        }
    }

    private func action(_ title: LocalizedStringKey, color: Color = AmberTheme.accent, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).foregroundStyle(color).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        @Bindable var dictation = session.dictation
        VStack(spacing: 0) {
            AmberSectionLabel(text: "其他设置")
            AmberFormGroup {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("IdeaRing 语音戒指")
                            if let percent = session.batteryPercent {
                                let color = percent <= 20 ? AmberTheme.accent : AmberTheme.muted
                                Text(verbatim: "\(percent)%")
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(color)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(color.opacity(0.09), in: Capsule())
                                    .fixedSize()
                                    .accessibilityLabel("剩余电量 \(percent)%")
                            }
                        }
                        Text(verbatim: status + (session.savedID.map { " · " + $0.uuidString.suffix(4) } ?? ""))
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                    }
                    Spacer()
                    switch session.state {
                    case .disconnected:
                        if session.savedID != nil {
                            HStack(spacing: 16) {
                                action("忘记", color: AmberTheme.muted, perform: session.forget)
                                action("重连", perform: session.start)
                            }
                        } else {
                            action("扫描", perform: session.start)
                        }
                    case .scanning, .authorizing, .connecting, .services, .characteristics, .subscribing:
                        action("取消", perform: session.disconnect)
                    case .ready:
                        action("断开", perform: session.disconnect)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .onAppear { session.refreshBatteryIfNeeded() }
                ForEach(session.devices, id: \.identifier) { device in
                    TTSSettingsDivider()
                    Button { session.connect(device) } label: {
                        HStack {
                            Text(verbatim: "IdeaRing · " + device.identifier.uuidString.suffix(4))
                            Spacer()
                            Text("连接")
                        }
                        .frame(minHeight: 48)
                        .padding(.horizontal, 16)
                    }
                }
                TTSSettingsDivider()
                HStack {
                    Text("语音模式收音")
                    Spacer()
                    Picker("语音模式收音", selection: $dictation.callInputPriority) {
                        Text("戒指优先").tag(IdeaRingDictation.CallInputPriority.ring)
                        Text("耳机优先").tag(IdeaRingDictation.CallInputPriority.headphones)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 184)
                }
                .frame(minHeight: 56)
                .padding(.horizontal, 16)
                TTSSettingsDivider()
                TTSMenuRow(title: "外放人设", value: persona.rawValue) {
                    Picker("外放人设", selection: $persona) {
                        ForEach(RingSpeechPolicy.Persona.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                TTSSettingsDivider()
                Toggle("松手后自动发送", isOn: $dictation.autoSend)
                    .frame(minHeight: 56)
                    .padding(.horizontal, 16)
            }
            .foregroundStyle(AmberTheme.foreground)
            .tint(AmberTheme.accent)
        }
    }
}

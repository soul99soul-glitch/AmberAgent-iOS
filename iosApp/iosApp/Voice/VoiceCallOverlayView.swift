import SwiftUI

enum VoiceCallBarPresentation {
    static let companionCycleSymbol = "arrow.triangle.2.circlepath"

    static func statusText(
        phase: VoiceCallPhase,
        isMuted: Bool,
        isCompanionModeActive: Bool,
        verboseMute: Bool = false
    ) -> String {
        if phase == .reconnecting { return phase.title }
        if isMuted { return verboseMute ? "麦克风已静音" : "已静音" }
        return phase.displayTitle(isCompanionModeActive: isCompanionModeActive)
    }

    static func showsCompanionCycleIcon(
        phase: VoiceCallPhase,
        isMuted: Bool,
        isCompanionModeActive: Bool
    ) -> Bool {
        isCompanionModeActive
            && !isMuted
            && phase != .reconnecting
            && phase != .failed
            && phase != .idle
            && phase != .ended
    }

    static func brandSymbol(
        phase: VoiceCallPhase,
        isMuted: Bool,
        isCompanionModeActive: Bool
    ) -> String {
        if showsCompanionCycleIcon(phase: phase, isMuted: isMuted, isCompanionModeActive: isCompanionModeActive) {
            return companionCycleSymbol
        }
        if phase == .reconnecting { return "arrow.triangle.2.circlepath" }
        if isMuted { return "mic.slash.fill" }
        switch phase {
        case .listening, .hearing: return "waveform"
        case .thinking: return "sparkles"
        case .acting: return "wrench.and.screwdriver.fill"
        case .speaking: return "waveform.circle.fill"
        case .interrupted: return "hand.raised.fill"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .connecting, .failed, .idle, .ended: return "phone.fill"
        }
    }
}

private struct VoiceCompanionCycleGlyphView: View {
    let size: CGFloat
    let opacity: Double
    let reduceMotion: Bool

    private static let cyclePeriodSeconds: TimeInterval = 3.6

    var body: some View {
        if reduceMotion {
            glyph(degrees: 0)
        } else {
            TimelineView(.animation) { timeline in
                let elapsed = timeline.date.timeIntervalSinceReferenceDate
                let progress = elapsed.truncatingRemainder(dividingBy: Self.cyclePeriodSeconds) / Self.cyclePeriodSeconds
                glyph(degrees: progress * 360)
            }
        }
    }

    private func glyph(degrees: Double) -> some View {
        Image(systemName: VoiceCallBarPresentation.companionCycleSymbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(.white.opacity(opacity))
            .rotationEffect(.degrees(degrees))
    }
}

// MARK: - Default In-Place Composer TalkBar (Poki PR #250 Inspired)

/// Replaces the chat input bar in-place while calling so the user stays directly inside
/// the main chat timeline (seeing messages, cards, images, and tool outputs live).
/// Includes 48pt brand orb badge (tap to expand immersive orb), 5 reactive waveform bars,
/// phase label + native `Text(since, style: .timer)`, speaking barge-in button, mute, and End pill.
struct VoiceCallTalkBarView: View {
    let session: VoiceCallSession
    let viewModel: ChatViewModel
    let onPickFile: () -> Void
    @State private var typing = false
    @State private var draft = ""
    @FocusState private var keyboardFocused: Bool
    let ttsLevelMeter: VoiceAudioLevelMeter
    var onTakePhoto: (() -> Void)? = nil
    var onPickPhoto: (() -> Void)? = nil
    var onConfigureGemini: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            // Optional live caption / 3s tool status / transient notice pill floating cleanly above the TalkBar.
            if let caption = floatingCaption, !caption.text.isEmpty, session.phase != .failed {
                HStack(spacing: 6) {
                    if caption.isNotice {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                    } else if caption.isStatus && (session.phase == .acting || session.phase == .thinking || session.phase == .reconnecting) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(AmberTheme.accent)
                    }
                    Text(caption.text)
                        .font(.caption)
                        .foregroundStyle(caption.isStatus && (session.phase == .acting || session.phase == .reconnecting) ? AmberTheme.accent : AmberTheme.foreground2)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .composerDockGlass(cornerRadius: 14)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let progress = session.reading.progress {
                Text(progress).font(.caption).foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(1).truncationMode(.middle)
            }
            if session.phase == .failed {
                failedTalkBarContent
            } else if typing {
                callInput
            } else {
                activeTalkBarContent
            }
        }
        .scaleEffect(session.phase == .interrupted && !reduceMotion ? 0.985 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.72), value: session.phase)
        .sensoryFeedback(.start, trigger: session.readyHapticToken)
        .sensoryFeedback(.impact(weight: .medium), trigger: session.interruptedHapticToken)
        .sensoryFeedback(.error, trigger: session.errorHapticToken)
        .onChange(of: viewModel.pendingSelectedFilePreview) { _, file in
            if file != nil { typing = true }
        }
        .accessibilityIdentifier("chat.voiceCall.talkBar")
    }

    @ViewBuilder private var attachmentActions: some View {
        Button(action: onPickFile) { Label("选文件（Markdown、TXT 等）", systemImage: "doc") }
        if let onTakePhoto {
            Button(action: onTakePhoto) { Label("随手拍给它看", systemImage: "camera") }
        }
        if let onPickPhoto {
            Button(action: onPickPhoto) { Label("从相册发图", systemImage: "photo.on.rectangle") }
        }
    }

    private var callInput: some View {
        HStack(spacing: 8) {
            Menu { attachmentActions } label: {
                Image(systemName: "plus").frame(width: 32, height: 42)
            }.accessibilityLabel("添加附件")
            TextField("通话中发消息", text: $draft, axis: .vertical)
                .lineLimit(1...4).focused($keyboardFocused)
                .onAppear { keyboardFocused = typing }
            Button {
                keyboardFocused = false
                typing = false
            } label: {
                Image(systemName: "waveform").frame(width: 32, height: 42)
            }.accessibilityLabel("返回通话栏")
            Button {
                if session.sendCallText(draft, file: viewModel.pendingSelectedFilePreview) {
                    draft = ""
                    keyboardFocused = false
                    typing = false
                }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title)
            }
            .disabled(session.phase == .connecting || session.phase == .reconnecting || viewModel.isAttachingSelectedFile ||
                (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && viewModel.pendingSelectedFilePreview == nil))
            .accessibilityLabel("发送给语音助手")
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .composerDockGlass(cornerRadius: 24)
        .tint(AmberTheme.accent)
    }

    private var activeTalkBarContent: some View {
        HStack(spacing: 6) {
            // 48pt brand circle orb badge — tap to expand optional immersive Amber Orb view.
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    session.presentationMode = .immersiveOrb
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    phaseAccentColor.opacity(0.95),
                                    phaseAccentColor.opacity(0.55)
                                ],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: 28
                            )
                        )
                        .frame(width: 48, height: 48)
                        .overlay {
                            Circle().stroke(.white.opacity(0.32), lineWidth: 0.8)
                        }
                        .shadow(color: phaseAccentColor.opacity(0.28), radius: 8, y: 3)

                    if showsCompanionCycleIcon {
                        VoiceCompanionCycleGlyphView(size: 18, opacity: 1.0, reduceMotion: reduceMotion)
                    } else {
                        Image(systemName: brandSymbol)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.92, haptic: .selection))
            .accessibilityLabel("展开全屏声波球")

            // 5 reactive bars + state label + native live timer
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    VoiceTalkBarFiveBars(
                        phase: session.phase,
                        isMuted: session.isMuted,
                        inputMeter: session.levelMeter,
                        outputMeter: ttsLevelMeter,
                        tint: phaseAccentColor,
                        reduceMotion: reduceMotion
                    )

                    Text(statusTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    if let startedAt = session.callStartedAt {
                        Text(startedAt, style: .timer)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AmberTheme.muted)
                    } else {
                        Text(session.formattedDuration)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AmberTheme.muted)
                    }

                    Text("·")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted2)

                    Text(session.executionTargetLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Push-to-talk trigger when in cascaded PTT mode
            if !session.isRealtimeFullDuplex && session.interruptMode == .pushToTalk {
                Button {
                    if session.isPushToTalkActive {
                        session.endPushToTalk()
                    } else {
                        session.beginPushToTalk()
                    }
                } label: {
                    Image(systemName: session.isPushToTalkActive ? "waveform" : "mic.badge.plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(session.isPushToTalkActive ? .white : AmberTheme.accent)
                        .frame(width: 36, height: 36)
                        .background(
                            session.isPushToTalkActive ? AmberTheme.accent : AmberTheme.accent.opacity(0.14),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.isPushToTalkActive ? "说完发送" : "点按说话")
            }

            // Speaking state pops up one-tap barge-in button (`hand.raised.fill`)
            if session.phase == .speaking {
                Button {
                    session.interruptAndListen()
                } label: {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(width: 36, height: 36)
                        .background(AmberTheme.accent.opacity(0.14), in: Circle())
                }
                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.90, haptic: .lightImpact))
                .transition(.scale(scale: 0.7).combined(with: .opacity))
                .accessibilityLabel("打断说话")
            }

            Button {
                typing = true
            } label: {
                Image(systemName: "keyboard").frame(width: 32, height: 36)
            }
            .accessibilityLabel("通话中打字")
            .accessibilityIdentifier("chat.voiceCall.keyboard")

            Menu {
                attachmentActions
            } label: {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AmberTheme.foreground2)
                    .frame(width: 36, height: 36)
                    .background(AmberTheme.surface2.opacity(0.75), in: Circle())
                    .overlay {
                        Circle().stroke(AmberTheme.borderSoft.opacity(0.75), lineWidth: 0.6)
                    }
            }
            .accessibilityLabel("通话中选择文件或图片")
            .accessibilityIdentifier("chat.voiceCall.visionPicker")

            // Mute toggle
            Button {
                AmberHaptics.trigger(.selection)
                session.toggleMute()
            } label: {
                Image(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(session.isMuted ? AmberTheme.accentRed : AmberTheme.foreground2)
                    .frame(width: 36, height: 36)
                    .background(
                        session.isMuted ? AmberTheme.accentRed.opacity(0.14) : AmberTheme.surface2.opacity(0.75),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isMuted ? "取消静音" : "静音")

            // Prominent End capsule
            Button {
                AmberHaptics.trigger(.mediumImpact)
                session.endCall()
            } label: {
                Text("End")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(AmberTheme.accentRed, in: Capsule())
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.94, haptic: .mediumImpact))
            .accessibilityLabel("挂断语音通话")
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .composerDockGlass(cornerRadius: 29)
    }

    private var failedTalkBarActionTitle: String {
        if session.requiresGeminiConfiguration, onConfigureGemini != nil { return "配置 Gemini" }
        return session.requiresSettingsRedirect ? "去设置" : "重试"
    }

    private var failedTalkBarContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(AmberTheme.accentRed)
                .frame(width: 34, height: 34)
                .background(AmberTheme.accentRed.opacity(0.12), in: Circle())

            Text(session.errorMessage ?? "语音通话未能接通")
                .font(.caption.weight(.medium))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(failedTalkBarActionTitle) {
                if session.requiresGeminiConfiguration, let onConfigureGemini {
                    onConfigureGemini()
                } else if session.requiresSettingsRedirect {
                    session.openSystemSettings()
                } else {
                    Task { await session.retryLastCall() }
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(AmberTheme.accent, in: Capsule())

            Button {
                session.dismissFailedState()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AmberTheme.muted)
                    .frame(width: 30, height: 30)
                    .background(AmberTheme.surface2.opacity(0.75), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .composerDockGlass(cornerRadius: 22)
    }

    private struct FloatingCaption: Equatable {
        let text: String
        let isStatus: Bool
        let isNotice: Bool
    }

    private var floatingCaption: FloatingCaption? {
        if let fallback = session.fallbackNotice, !fallback.isEmpty {
            return FloatingCaption(text: fallback, isStatus: false, isNotice: true)
        }
        if let status = session.activeStatusLine, !status.isEmpty {
            return FloatingCaption(text: status, isStatus: true, isNotice: false)
        }
        guard session.showLiveTranscript else { return nil }
        if session.phase == .speaking && !session.liveAgentCaption.isEmpty {
            return FloatingCaption(text: session.liveAgentCaption, isStatus: false, isNotice: false)
        }
        if !session.liveUserTranscript.isEmpty {
            return FloatingCaption(text: session.liveUserTranscript, isStatus: false, isNotice: false)
        }
        return nil
    }

    private var phaseAccentColor: Color {
        if session.phase == .reconnecting { return AmberTheme.accent }
        if session.isMuted { return AmberTheme.muted }
        switch session.phase {
        case .listening: return AmberTheme.accent
        case .hearing: return AmberTheme.accentGreen
        case .thinking, .acting, .reconnecting: return AmberTheme.accent
        case .speaking: return AmberTheme.accent
        case .interrupted: return AmberTheme.accentRed
        case .failed: return AmberTheme.accentRed
        case .connecting, .idle, .ended: return AmberTheme.muted
        }
    }

    private var statusTitle: String {
        VoiceCallBarPresentation.statusText(
            phase: session.phase,
            isMuted: session.isMuted,
            isCompanionModeActive: session.isCompanionModeActive
        )
    }

    private var showsCompanionCycleIcon: Bool {
        VoiceCallBarPresentation.showsCompanionCycleIcon(
            phase: session.phase,
            isMuted: session.isMuted,
            isCompanionModeActive: session.isCompanionModeActive
        )
    }

    private var brandSymbol: String {
        VoiceCallBarPresentation.brandSymbol(
            phase: session.phase,
            isMuted: session.isMuted,
            isCompanionModeActive: session.isCompanionModeActive
        )
    }
}

// MARK: - Subtle Reactive Bottom Edge Glow Over Main Chat Timeline

/// Soft bottom-edge ambient glow layered over the main chat timeline during an active call,
/// modulating opacity and hue smoothly by call phase without blocking touches.
struct VoiceCallTimelineBottomGlow: View {
    let phase: VoiceCallPhase
    let isMuted: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glowIntensity: Double {
        if phase == .reconnecting { return 0.16 }
        if isMuted { return 0.06 }
        switch phase {
        case .connecting: return 0.10
        case .reconnecting: return 0.16
        case .listening: return 0.14
        case .hearing: return 0.28
        case .thinking, .acting: return 0.22
        case .speaking: return 0.30
        case .interrupted: return 0.24
        case .failed: return 0.18
        case .idle, .ended: return 0
        }
    }

    private var glowColor: Color {
        if phase == .reconnecting { return AmberTheme.accent }
        if isMuted { return AmberTheme.muted }
        switch phase {
        case .hearing: return AmberTheme.accentGreen
        case .interrupted, .failed: return AmberTheme.accentRed
        default: return AmberTheme.accent
        }
    }

    var body: some View {
        LinearGradient(
            colors: [
                .clear,
                glowColor.opacity(glowIntensity * 0.45),
                glowColor.opacity(glowIntensity)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 112)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: phase)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isMuted)
    }
}

// MARK: - 5 Reactive Status Bars (Isolated Leaf View for High-Frequency Audio Levels)

private struct VoiceTalkBarFiveBars: View {
    let phase: VoiceCallPhase
    let isMuted: Bool
    let inputMeter: VoiceAudioLevelMeter
    let outputMeter: VoiceAudioLevelMeter
    let tint: Color
    let reduceMotion: Bool

    private let baseMultipliers: [CGFloat] = [0.45, 0.85, 1.0, 0.72, 0.50]

    private var liveLevel: CGFloat {
        if phase == .reconnecting { return 0.18 }
        if isMuted { return 0.05 }
        switch phase {
        case .listening: return max(0.18, CGFloat(inputMeter.inputLevel))
        case .hearing: return max(0.42, CGFloat(inputMeter.inputLevel) * 1.15)
        case .speaking: return max(0.38, max(CGFloat(inputMeter.outputLevel), CGFloat(outputMeter.outputLevel)))
        case .thinking, .acting: return 0.34
        case .interrupted: return 0.24
        case .reconnecting: return 0.18
        case .connecting, .failed, .idle, .ended: return 0.12
        }
    }

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { idx in
                let clamped = min(1.0, liveLevel * baseMultipliers[idx])
                let height = reduceMotion ? 8.0 : max(4.0, 4.0 + clamped * 14.0)
                Capsule()
                    .fill(tint)
                    .frame(width: 2.8, height: height)
            }
        }
        .frame(height: 18, alignment: .center)
        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.16, dampingFraction: 0.74), value: liveLevel)
    }
}

// MARK: - Optional Full-Screen Immersive Amber Voice Orb Overlay

struct VoiceCallImmersiveOverlayView: View {
    let session: VoiceCallSession
    let ttsLevelMeter: VoiceAudioLevelMeter
    var onTakePhoto: (() -> Void)? = nil
    var onPickPhoto: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffsetY: CGFloat = 0

    var body: some View {
        ZStack {
            AmberTheme.background
                .ignoresSafeArea()
                .overlay {
                    RadialGradient(
                        colors: [
                            AmberTheme.accent.opacity(0.16),
                            AmberTheme.accent.opacity(0.04),
                            .clear
                        ],
                        center: .center,
                        startRadius: 20,
                        endRadius: 340
                    )
                    .ignoresSafeArea()
                }

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 18)
                    .padding(.top, 12)

                Spacer(minLength: 20)

                AmberVoiceOrbView(
                    phase: session.phase,
                    isMuted: session.isMuted,
                    isCompanionModeActive: session.isCompanionModeActive,
                    inputMeter: session.levelMeter,
                    outputMeter: ttsLevelMeter,
                    reduceMotion: reduceMotion
                ) {
                    handleOrbTap()
                }
                .disabled(session.isRealtimeFullDuplex && !canInterrupt)

                Spacer(minLength: 20)

                statusAndCaptions
                    .padding(.horizontal, 24)

                Spacer(minLength: 24)

                if !session.isRealtimeFullDuplex && session.interruptMode == .pushToTalk {
                    pushToTalkButton
                        .padding(.bottom, 18)
                }

                bottomControls
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
            }
        }
        .offset(y: max(0, dragOffsetY))
        .gesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    if value.translation.height > 0 {
                        dragOffsetY = value.translation.height * 0.45
                    }
                }
                .onEnded { value in
                    if value.translation.height > 90 {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            dragOffsetY = 0
                            session.presentationMode = .inlineTalkBar
                        }
                    } else {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85)) {
                            dragOffsetY = 0
                        }
                    }
                }
        )
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.start, trigger: session.readyHapticToken)
        .sensoryFeedback(.impact(weight: .medium), trigger: session.interruptedHapticToken)
        .sensoryFeedback(.error, trigger: session.errorHapticToken)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            AmberGlassCircleButton(
                systemImage: "chevron.down",
                accessibilityLabel: "收起回到聊天通话条",
                size: 42,
                symbolSize: 17
            ) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    session.presentationMode = .inlineTalkBar
                }
            }

            Spacer()

            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    Text(session.agentDisplayName)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)

                    Text(session.executionTargetLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(AmberTheme.accent.opacity(0.12), in: Capsule())
                }

                if let startedAt = session.callStartedAt {
                    Text(startedAt, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                } else {
                    Text(session.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                }
            }

            Spacer()

            if !session.isRealtimeFullDuplex {
                Menu {
                    ForEach(IOSVoiceCallInterruptMode.allCases) { mode in
                        Button {
                            session.updateInterruptMode(mode)
                        } label: {
                            HStack {
                                Text(mode.title)
                                if session.interruptMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground2)
                        .frame(width: 42, height: 42)
                        .composerDockGlass(cornerRadius: 21)
                }
                .accessibilityLabel("切换通话打断模式")
            }
        }
    }

    private var statusAndCaptions: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(phaseIndicatorColor)
                    .frame(width: 7, height: 7)
                Text(VoiceCallBarPresentation.statusText(
                    phase: session.phase,
                    isMuted: session.isMuted,
                    isCompanionModeActive: session.isCompanionModeActive,
                    verboseMute: true
                ))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(AmberTheme.surface.opacity(0.9), in: Capsule())
            .overlay {
                Capsule().stroke(AmberTheme.borderSoft, lineWidth: 0.6)
            }

            if let statusLine = session.activeStatusLine, !statusLine.isEmpty {
                Text(statusLine)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AmberTheme.accent)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            if session.showLiveTranscript {
                if session.phase == .speaking, !session.liveAgentCaption.isEmpty {
                    Text(session.liveAgentCaption)
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.top, 2)
                } else if !session.liveUserTranscript.isEmpty {
                    Text(session.liveUserTranscript)
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground2)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.top, 2)
                } else if session.phase == .speaking && !VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(
                    mode: session.interruptMode,
                    route: session.audioRoute
                ) {
                    Text("轻点声波球随时打断")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                }
            }

            if let fallback = session.fallbackNotice, !fallback.isEmpty {
                Text(fallback)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            if let error = session.errorMessage, !error.isEmpty {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(AmberTheme.accentRed)
                        .multilineTextAlignment(.center)
                    if session.requiresSettingsRedirect {
                        Button("前往系统设置") {
                            session.openSystemSettings()
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AmberTheme.accent, in: Capsule())
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(minHeight: 84)
    }

    private var pushToTalkButton: some View {
        Button {
            if session.isPushToTalkActive {
                session.endPushToTalk()
            } else {
                session.beginPushToTalk()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: session.isPushToTalkActive ? "waveform" : "mic.fill")
                    .font(.system(size: 16, weight: .semibold))
                Text(session.isPushToTalkActive ? "说完点这里发送" : "点按说话")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(session.isPushToTalkActive ? .white : AmberTheme.foreground)
            .padding(.horizontal, 22)
            .frame(height: 46)
            .background(
                session.isPushToTalkActive ? AmberTheme.accent : AmberTheme.surface,
                in: Capsule()
            )
            .overlay {
                Capsule().stroke(AmberTheme.border, lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
    }

    private var bottomControls: some View {
        HStack(spacing: 12) {
            VoiceCallControlCircle(
                systemImage: session.isMuted ? "mic.slash.fill" : "mic.fill",
                label: session.isMuted ? "取消静音" : "静音",
                tint: session.isMuted ? AmberTheme.accentRed : AmberTheme.foreground2,
                fill: session.isMuted ? AmberTheme.accentRed.opacity(0.15) : nil
            ) {
                AmberHaptics.trigger(.selection)
                session.toggleMute()
            }

            if onTakePhoto != nil || onPickPhoto != nil {
                Menu {
                    if let onTakePhoto {
                        Button {
                            AmberHaptics.trigger(.selection)
                            session.presentationMode = .inlineTalkBar
                            onTakePhoto()
                        } label: {
                            Label("随手拍给它看", systemImage: "camera")
                        }
                    }
                    if let onPickPhoto {
                        Button {
                            AmberHaptics.trigger(.selection)
                            session.presentationMode = .inlineTalkBar
                            onPickPhoto()
                        } label: {
                            Label("从相册发图", systemImage: "photo.on.rectangle")
                        }
                    }
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(AmberTheme.foreground2)
                            .frame(width: 58, height: 58)
                            .composerDockGlass(cornerRadius: 29)
                        Text("看图")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AmberTheme.muted)
                    }
                }
                .accessibilityLabel("通话中拍照或选图")
            }

            VoiceCallControlCircle(
                systemImage: session.audioRoute.systemImage,
                label: session.audioRoute.title,
                tint: session.audioRoute == .speaker ? AmberTheme.accent : AmberTheme.foreground2,
                fill: session.audioRoute == .speaker ? AmberTheme.accent.opacity(0.14) : nil
            ) {
                AmberHaptics.trigger(.selection)
                session.toggleSpeakerRoute()
            }

            VoiceCallControlCircle(
                systemImage: session.showLiveTranscript ? "captions.bubble.fill" : "captions.bubble",
                label: session.showLiveTranscript ? "隐藏字幕" : "显示字幕",
                tint: session.showLiveTranscript ? AmberTheme.accent : AmberTheme.muted,
                fill: nil
            ) {
                AmberHaptics.trigger(.selection)
                session.toggleLiveTranscript()
            }

            VoiceCallControlCircle(
                systemImage: "phone.down.fill",
                label: "挂断",
                tint: .white,
                fill: AmberTheme.accentRed
            ) {
                AmberHaptics.trigger(.mediumImpact)
                session.endCall()
            }
        }
    }

    private var phaseIndicatorColor: Color {
        if session.phase == .reconnecting { return AmberTheme.accent }
        if session.isMuted { return AmberTheme.accentRed }
        switch session.phase {
        case .listening: return AmberTheme.accent
        case .hearing: return AmberTheme.accentGreen
        case .thinking, .acting, .reconnecting: return AmberTheme.accent
        case .speaking: return AmberTheme.accent
        case .interrupted, .failed: return AmberTheme.accentRed
        case .connecting, .idle, .ended: return AmberTheme.muted
        }
    }

    private var canInterrupt: Bool {
        session.phase == .speaking || session.phase == .thinking || session.phase == .acting
    }

    private func handleOrbTap() {
        if canInterrupt {
            session.interruptAndListen()
        } else if !session.isRealtimeFullDuplex && session.interruptMode == .pushToTalk {
            AmberHaptics.trigger(.lightImpact)
            if session.isPushToTalkActive {
                session.endPushToTalk()
            } else {
                session.beginPushToTalk()
            }
        }
    }
}

// MARK: - Reactive Amber Voice Orb (Isolated Leaf View for 60/120Hz Level Updates)

private struct AmberVoiceOrbView: View {
    let phase: VoiceCallPhase
    let isMuted: Bool
    let isCompanionModeActive: Bool
    let inputMeter: VoiceAudioLevelMeter
    let outputMeter: VoiceAudioLevelMeter
    let reduceMotion: Bool
    let onTap: () -> Void

    private var activeLevel: CGFloat {
        if phase == .reconnecting { return 0.12 }
        if isMuted { return 0 }
        switch phase {
        case .listening:
            return CGFloat(inputMeter.inputLevel)
        case .hearing:
            return max(0.32, CGFloat(inputMeter.inputLevel) * 1.15)
        case .speaking:
            return CGFloat(max(max(inputMeter.outputLevel, outputMeter.outputLevel), 0.22))
        case .thinking, .acting:
            return 0.18
        case .reconnecting:
            return 0.12
        case .connecting, .interrupted, .failed, .idle, .ended:
            return 0.08
        }
    }

    var body: some View {
        let scale = reduceMotion ? 1.0 : (1.0 + activeLevel * 0.24)
        let haloScale = reduceMotion ? 1.05 : (1.12 + activeLevel * 0.36)

        Button(action: onTap) {
            ZStack {
                Circle()
                    .fill(AmberTheme.accent.opacity(isMuted ? 0.06 : 0.14))
                    .frame(width: 212, height: 212)
                    .scaleEffect(haloScale)
                    .blur(radius: 18)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                AmberTheme.accent.opacity(isMuted ? 0.35 : 0.92),
                                AmberTheme.accent.opacity(isMuted ? 0.18 : 0.62),
                                AmberTheme.surface.opacity(0.45)
                            ],
                            center: .topLeading,
                            startRadius: 16,
                            endRadius: 112
                        )
                    )
                    .frame(width: 158, height: 158)
                    .scaleEffect(scale)
                    .overlay {
                        Circle()
                            .stroke(.white.opacity(0.35), lineWidth: 1.0)
                            .scaleEffect(scale)
                    }
                    .shadow(color: AmberTheme.accent.opacity(isMuted ? 0.12 : 0.36), radius: 26, y: 10)

                if VoiceCallBarPresentation.showsCompanionCycleIcon(
                    phase: phase,
                    isMuted: isMuted,
                    isCompanionModeActive: isCompanionModeActive
                ) {
                    VoiceCompanionCycleGlyphView(size: 34, opacity: 0.95, reduceMotion: reduceMotion)
                } else {
                    Image(systemName: centerSymbol)
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                }
            }
            .frame(width: 240, height: 240)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.72), value: activeLevel)
        .accessibilityLabel("Amber 语音声波球，当前\(statusTitle)")
    }

    private var statusTitle: String {
        VoiceCallBarPresentation.statusText(
            phase: phase, isMuted: isMuted, isCompanionModeActive: isCompanionModeActive, verboseMute: true
        )
    }

    private var centerSymbol: String {
        VoiceCallBarPresentation.brandSymbol(
            phase: phase,
            isMuted: isMuted,
            isCompanionModeActive: isCompanionModeActive
        )
    }
}

private struct VoiceCallControlCircle: View {
    let systemImage: String
    let label: String
    let tint: Color
    let fill: Color?
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: action) {
                Group {
                    if let fill {
                        Image(systemName: systemImage)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(tint)
                            .frame(width: 58, height: 58)
                            .background(fill, in: Circle())
                    } else {
                        Image(systemName: systemImage)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(tint)
                            .frame(width: 58, height: 58)
                            .composerDockGlass(cornerRadius: 29)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.92, haptic: .selection))

            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }
}

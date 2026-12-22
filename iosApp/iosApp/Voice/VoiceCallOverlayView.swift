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
    @Environment(\.scenePhase) private var scenePhase
    @State private var isSpinning = false

    private var shouldAnimate: Bool {
        !reduceMotion && scenePhase == .active
    }

    var body: some View {
        if !shouldAnimate {
            glyph(degrees: 0)
        } else {
            glyph(degrees: isSpinning ? 360 : 0)
                .animation(
                    .linear(duration: Self.cyclePeriodSeconds).repeatForever(autoreverses: false),
                    value: isSpinning
                )
                .onAppear { isSpinning = true }
                .onDisappear {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { isSpinning = false }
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
        if let onTakePhoto {
            Button(action: onTakePhoto) { Label("拍照", systemImage: "camera") }
        }
        if let onPickPhoto {
            Button(action: onPickPhoto) { Label("照片", systemImage: "photo.on.rectangle") }
        }
        Button(action: onPickFile) { Label("文件", systemImage: "doc") }
    }

    private var callInput: some View {
        HStack(spacing: 8) {
            Menu { attachmentActions } label: {
                Image(systemName: "plus").frame(width: 32, height: 42)
            }
            .menuOrder(.fixed)
            .accessibilityLabel("添加附件")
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
            .menuOrder(.fixed)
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
            return FloatingCaption(text: String(session.liveAgentCaption.suffix(120)), isStatus: false, isNotice: false)
        }
        if !session.liveUserTranscript.isEmpty {
            return FloatingCaption(text: String(session.liveUserTranscript.suffix(120)), isStatus: false, isNotice: false)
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
    let onPickFile: () -> Void
    var onTakePhoto: (() -> Void)? = nil
    var onPickPhoto: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private let sideInset: CGFloat = 20
    private let dockHeight: CGFloat = 60
    private let dockInset: CGFloat = 4
    @State private var focusPosition = VoiceLyricsFocus.centered
    @State private var returnRequest = 0
    @State private var dragOffsetY: CGFloat = 0

    var body: some View {
        ZStack {
            AmberTheme.background
                .overlay {
                    RadialGradient(
                        colors: [
                            AmberTheme.accent.opacity(0.12),
                            AmberTheme.accent.opacity(0.04),
                            .clear
                        ],
                        center: .topLeading,
                        startRadius: 20,
                        endRadius: 340
                    )
                }
                .overlay(alignment: .bottom) {
                    VoiceBottomAudioGlowView(
                        phase: session.phase, reading: session.reading.state,
                        isMuted: session.isMuted, callMeter: session.levelMeter, ttsMeter: ttsLevelMeter
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, sideInset)
                    .padding(.top, 12)
                    .contentShape(Rectangle())
                    .gesture(collapseGesture)

                ZStack {
                    if session.showLiveTranscript && (session.reading.state != .idle || !session.recentCaptions.isEmpty ||
                        !session.liveUserTranscript.isEmpty || !session.liveAgentCaption.isEmpty) {
                        VoiceCallLyricsView(session: session, focusPosition: $focusPosition, returnRequest: returnRequest)
                            .id(session.reading.title)
                            .overlay(alignment: .bottomTrailing) {
                                if session.reading.state != .idle {
                                    returnToCurrent.padding(.trailing, 64).padding(.bottom, 8)
                                }
                            }
                            .onDisappear { focusPosition = .centered }
                    } else {
                        AmberVoiceOrbView(
                            phase: session.phase, isMuted: session.isMuted,
                            isCompanionModeActive: session.isCompanionModeActive,
                            reduceMotion: reduceMotion, onTap: handleOrbTap
                        )
                        .disabled(session.isRealtimeFullDuplex && !canInterrupt)
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: session.showLiveTranscript)

                callStatus
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)

                if !session.isRealtimeFullDuplex && session.interruptMode == .pushToTalk {
                    pushToTalkButton
                        .padding(.bottom, 18)
                }

                bottomControls
                    .padding(.horizontal, sideInset)
                    .padding(.bottom, 12)
            }
        }
        .offset(y: max(0, dragOffsetY))
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.start, trigger: session.readyHapticToken)
        .sensoryFeedback(.impact(weight: .medium), trigger: session.interruptedHapticToken)
        .sensoryFeedback(.error, trigger: session.errorHapticToken)
    }

    private var collapseGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .onChanged { dragOffsetY = max(0, $0.translation.height * 0.45) }
            .onEnded { value in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    dragOffsetY = 0
                    if value.translation.height > 90 { session.presentationMode = .inlineTalkBar }
                }
            }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            AmberGlassCircleButton(
                systemImage: "chevron.down",
                accessibilityLabel: "收起回到聊天通话条",
                size: 44,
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
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .accessibilityLabel("切换通话打断模式")
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
    }

    @ViewBuilder private var returnToCurrent: some View {
        if focusPosition != .centered {
            Button {
                focusPosition = .centered
                returnRequest += 1
            } label: {
                Image(systemName: focusPosition == .above ? "arrow.up" : "arrow.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到当前")
        }
    }

    private var callStatus: some View {
        VStack(spacing: 10) {
            if session.reading.state == .idle {
                HStack(spacing: 6) {
                    Circle()
                        .fill(phaseIndicatorColor)
                        .frame(width: 6, height: 6)
                    Text(VoiceCallBarPresentation.statusText(
                        phase: session.phase,
                        isMuted: session.isMuted,
                        isCompanionModeActive: session.isCompanionModeActive,
                        verboseMute: true
                    ))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.primary.opacity(0.055), in: Capsule())
                .onTapGesture { if canInterrupt { handleOrbTap() } }
                .accessibilityHint(canInterrupt ? "轻点打断" : "")
                .padding(.horizontal, 54)
                .frame(maxWidth: 248, minHeight: 36)
                .overlay(alignment: .trailing) { returnToCurrent }
            }

            if let statusLine = session.activeStatusLine, !statusLine.isEmpty {
                Text(statusLine)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AmberTheme.accent)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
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
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 10) {
                if session.reading.state != .idle {
                    readingPlayer
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                HStack(spacing: 12) {
                    HStack(spacing: 0) {
                        Button(action: session.toggleMute) {
                            dockLabel(session.isMuted ? "mic.slash.fill" : "mic.fill",
                                      title: session.isMuted ? "已静音" : "静音", muted: session.isMuted)
                        }
                        .accessibilityLabel(session.isMuted ? "取消静音" : "静音")

                        Menu {
                            if let onTakePhoto {
                                Button("拍照", systemImage: "camera", action: onTakePhoto)
                            }
                            if let onPickPhoto {
                                Button("照片", systemImage: "photo.on.rectangle", action: onPickPhoto)
                            }
                            Button("文件", systemImage: "doc", action: onPickFile)
                        } label: { dockLabel("plus", title: "附件").imageScale(.large) }
                        .menuOrder(.fixed)
                        .accessibilityLabel("添加附件")

                        Button(action: session.toggleSpeakerRoute) {
                            dockLabel(session.audioRoute.systemImage,
                                      title: session.audioRoute.isHeadworn ? "耳机" : session.audioRoute.title,
                                      active: session.audioRoute == .speaker)
                        }
                        .accessibilityLabel(session.audioRoute.title)

                        Button(action: session.toggleLiveTranscript) {
                            dockLabel("captions.bubble", title: "字幕", active: session.showLiveTranscript)
                        }
                        .accessibilityLabel(session.showLiveTranscript ? "隐藏字幕" : "显示字幕")
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, dockInset)
                    .background(glassLight, in: Capsule())
                    .glassEffect(.regular, in: Capsule())

                    Button {
                        AmberHaptics.trigger(.mediumImpact)
                        session.endCall()
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: dockHeight, height: dockHeight)
                            .contentShape(Circle())
                    }
                    .glassEffect(.regular.tint(Color(red: 0.91, green: 0.19, blue: 0.22)).interactive(), in: Circle())
                    .overlay {
                        Circle().fill(.linearGradient(colors: [.white.opacity(0.12), .clear],
                                                      startPoint: .top, endPoint: .center))
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel("挂断")
                }
            }
            .buttonStyle(.plain)
            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: session.reading.state == .idle)
        }
    }

    private var glassLight: LinearGradient {
        LinearGradient(colors: [.white.opacity(0.065), .white.opacity(0.015)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func dockLabel(_ symbol: String, title: String, active: Bool = false, muted: Bool = false) -> some View {
        let ink: Color = colorScheme == .dark ? .white : .black
        let tint = muted ? AmberTheme.accentRed : AmberTheme.accent
        let labelColor = active || muted
            ? (colorScheme == .dark ? tint.mix(with: .white, by: 0.38) : tint)
            : ink.opacity(0.8)
        return VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: symbol == "plus" ? .semibold : .medium))
                .frame(height: 21)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .frame(height: dockHeight - 2 * dockInset)
        .foregroundStyle(labelColor)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
    }

    private var readingPlayer: some View {
        let reading = session.reading
        let playing = reading.state == .reading
        let status = playing ? "朗读中" : reading.state == .completed ? "已读完" : "已暂停"
        return HStack(spacing: 8) {
            Image(systemName: "doc.text.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(AmberTheme.foreground2)
                .frame(width: 36, height: 36)
                .background(.primary.opacity(0.08), in: .rect(cornerRadius: 10))
                .padding(.trailing, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(reading.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(reading.currentIndex + 1)/\(reading.chunks.count) · \(status)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: session.toggleReadingPlayback) {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(playing ? "暂停朗读" : reading.state == .completed ? "重新朗读" : "继续朗读")
            if !session.isRealtimeFullDuplex {
                Menu {
                    Picker("播放速度", selection: Binding(get: { session.readingRate }, set: session.setReadingRate)) {
                        ForEach([0.8, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { rate in
                            Text(rateLabel(rate)).tag(rate)
                        }
                    }
                } label: {
                    Text(rateLabel(session.readingRate))
                        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(AmberTheme.foreground2)
                        .frame(width: 52, height: 28)
                        .background(.primary.opacity(0.08), in: Capsule())
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .accessibilityLabel("播放速度")
                .accessibilityValue(rateLabel(session.readingRate))
            }
        }
        .foregroundStyle(AmberTheme.foreground)
        .frame(height: 52)
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .background(glassLight, in: Capsule())
        .glassEffect(.regular, in: Capsule())
    }

    private func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(1...2))) + "×"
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

// Only this background reads the rapidly changing levels in the full-screen call.
private struct VoiceBottomAudioGlowView: View {
    let phase: VoiceCallPhase
    let reading: VoiceReading.State
    let isMuted: Bool
    let callMeter: VoiceAudioLevelMeter
    let ttsMeter: VoiceAudioLevelMeter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var levels: (speech: Double, microphone: Double) {
        guard !reduceMotion, !isMuted, reading != .pausedManually else { return (0, 0) }
        if phase == .speaking || reading == .reading {
            let output = max(callMeter.outputLevel, ttsMeter.outputLevel)
            return (Double(min(1, max(0, output))).squareRoot(), 0)
        }
        if phase == .hearing || (phase == .listening && reading != .pausedForChat) {
            return (0, Double(min(1, max(0, callMeter.inputLevel))).squareRoot())
        }
        return (0, 0)
    }

    var body: some View {
        let (speech, microphone) = levels
        let strength = speech + microphone * 0.7
        let amber = Color(red: 1, green: 0.57, blue: 0.17)
        let vermilion = Color(red: 0.93, green: 0.21, blue: 0.1)
        let gold = colorScheme == .dark
            ? Color(red: 1, green: 0.87, blue: 0.63)
            : Color(red: 0.96, green: 0.69, blue: 0.3)

        ZStack {
            EllipticalGradient(colors: [amber, .clear], center: UnitPoint(x: 0.3, y: 1),
                               endRadiusFraction: 0.92)
                .opacity(0.06 + speech * 0.37)
            EllipticalGradient(colors: [vermilion, .clear], center: UnitPoint(x: 0.76, y: 1),
                               endRadiusFraction: 0.78)
                .opacity(speech * 0.44)
            EllipticalGradient(colors: [gold, .clear], center: .bottom, endRadiusFraction: 0.94)
                .opacity(microphone * 0.36)
        }
        .frame(height: 320)
        .scaleEffect(x: 1 + strength * 0.2, y: 0.35 + strength * 0.65, anchor: .bottom)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.94), value: speech)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.96), value: microphone)
    }
}

private struct AmberVoiceOrbView: View {
    let phase: VoiceCallPhase
    let isMuted: Bool
    let isCompanionModeActive: Bool
    let reduceMotion: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack {
                Circle()
                    .fill(AmberTheme.accent.opacity(isMuted ? 0.06 : 0.14))
                    .frame(width: 144, height: 144)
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
                    .frame(width: 114, height: 114)
                    .overlay {
                        Circle()
                            .stroke(.white.opacity(0.35), lineWidth: 1.0)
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
            .frame(width: 164, height: 164)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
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

enum VoiceLyricsFocus: Equatable {
    case above, centered, below

    // A long paragraph still counts as current while it spans the middle of the viewport.
    static func position(of row: CGRect, viewportHeight: CGFloat) -> Self {
        if row.maxY < viewportHeight * 0.4 { return .above }
        if row.minY > viewportHeight * 0.6 { return .below }
        return .centered
    }

    func updating(to position: Self, scrollPhase: ScrollPhase, overflows: Bool) -> Self {
        guard overflows, position != .centered else { return .centered }
        guard self != .centered || scrollPhase == .interacting || scrollPhase == .decelerating else {
            return .centered
        }
        return position
    }
}

private struct VoiceCallLyricsView: View {
    let session: VoiceCallSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title) private var currentSize: CGFloat = 26
    @ScaledMetric(relativeTo: .title2) private var surroundingSize: CGFloat = 21
    @Binding var focusPosition: VoiceLyricsFocus
    let returnRequest: Int
    @State private var scrollPhase = ScrollPhase.idle
    @State private var overflows = false

    private var browsing: Bool { focusPosition != .centered }

    var body: some View {
        let isFile = session.reading.state != .idle
        let lyrics = session.lyrics
        let lines = lyrics.lines
        let focus = lyrics.focus
        GeometryReader { bounds in
            let viewportHeight = bounds.size.height
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(lines.indices, id: \.self) { index in
                            let active = index == focus
                            let line = Text(verbatim: lines[index])
                                .font(.system(size: active ? currentSize : surroundingSize,
                                              weight: active ? .bold : .semibold))
                                .lineSpacing(6)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(AmberTheme.foreground.opacity(active ? 1 : 0.32))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            Group {
                                if isFile {
                                    Button {
                                        focusPosition = .centered
                                        session.jumpToReadingChunk(at: index)
                                        follow(index, proxy, animated: true)
                                    } label: { line }
                                    .buttonStyle(.plain)
                                    .accessibilityHint("从这一段朗读")
                                    .accessibilityAddTraits(active ? .isSelected : [])
                                } else {
                                    line
                                }
                            }
                            .background {
                                if active {
                                    Color.clear.onGeometryChange(for: VoiceLyricsFocus.self) { row in
                                        VoiceLyricsFocus.position(of: row.frame(in: .scrollView),
                                                                  viewportHeight: viewportHeight)
                                    } action: { position in
                                        focusPosition = focusPosition.updating(
                                            to: position, scrollPhase: scrollPhase, overflows: overflows
                                        )
                                    }
                                }
                            }
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: active)
                            .id(index)
                        }
                    }
                    // Measure the text before adding the two half-screen centering insets.
                    .onGeometryChange(for: Bool.self) { $0.size.height > viewportHeight } action: { value in
                        overflows = value
                        if !value { focusPosition = .centered }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, viewportHeight / 2)
                }
                .scrollIndicators(.hidden)
                .onScrollPhaseChange { _, phase in scrollPhase = phase }
                .onChange(of: session.isActive) { _, active in
                    if !active { focusPosition = .centered }
                }
                .onChange(of: isFile) { focusPosition = .centered }
                .onChange(of: focus, initial: true) { old, next in
                    if !browsing { follow(next, proxy, animated: old != next) }
                }
                .onChange(of: returnRequest) {
                    follow(focus, proxy, animated: true)
                }
                .onChange(of: !isFile && lines.indices.contains(focus) ? lines[focus] : nil) {
                    if !browsing { follow(focus, proxy, animated: true) }
                }
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0), .init(color: .black, location: 0.13),
                    .init(color: .black, location: 0.86), .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom))
            }
        }
    }

    private func follow(_ index: Int, _ proxy: ScrollViewProxy, animated: Bool) {
        guard index >= 0 else { return }
        withAnimation(animated && !reduceMotion ? .easeOut(duration: 0.38) : nil) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

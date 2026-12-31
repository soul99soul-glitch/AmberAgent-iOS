import SwiftUI

/// In-place macOS composer TalkBar for full-duplex voice calls.
/// Morphs directly inside the composer dock while keeping the live chat timeline visible above.
struct DesktopVoiceCallTalkBar: View {
    let session: DesktopVoiceCallSession
    let ttsLevelMeter: VoiceAudioLevelMeter
    let shortcut: DesktopSendShortcut
    var pendingDocument: DesktopImportedDocument? = nil
    var isPickingDocument: Bool = false
    var onPickFile: (() -> Void)? = nil
    var onClearPendingDocument: (() -> Void)? = nil

    @State private var typing = false
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let caption = floatingCaption, !caption.text.isEmpty, session.phase != .failed {
                HStack(spacing: 8) {
                    if caption.isNotice {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DesktopTheme.accentInk)
                    } else if caption.isStatus && (session.phase == .acting || session.phase == .thinking) {
                        ProgressView().controlSize(.mini)
                    }
                    Text(caption.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(caption.isStatus && session.phase == .acting ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .desktopGlass(cornerRadius: 14)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let progress = session.reading.progress {
                HStack(spacing: 8) {
                    Image(systemName: "book.pages")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
                    Text(progress)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("停止") {
                        session.stopReading()
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .buttonStyle(.plain)
                    .accessibilityLabel("停止朗读")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .desktopGlass(cornerRadius: 12)
                .accessibilityIdentifier("desktop-voice-call-reading-progress")
            }

            if session.phase == .failed {
                failedBar
            } else if typing {
                callInputBar
            } else {
                activeBar
            }
        }
        .scaleEffect(session.phase == .interrupted && !reduceMotion ? 0.99 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78), value: session.phase)
        .onChange(of: pendingDocument) { _, newDoc in
            if newDoc != nil {
                typing = true
                inputFocused = true
            }
        }
        .accessibilityIdentifier("desktop-voice-call-talkbar")
    }

    private var canSubmitCallInput: Bool {
        session.phase != .connecting && session.phase != .reconnecting && !isPickingDocument &&
            (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingDocument != nil)
    }

    private func submitCallInput() {
        guard canSubmitCallInput else { return }
        if session.sendCallText(draft, document: pendingDocument) {
            draft = ""
            onClearPendingDocument?()
            inputFocused = false
            typing = false
        }
    }

    private var callInputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let doc = pendingDocument {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
                    Text(doc.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        onClearPendingDocument?()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("移除附件")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(DesktopTheme.paperDeep, in: Capsule())
            }

            HStack(spacing: 8) {
                if let onPickFile {
                    Button(action: onPickFile) {
                        Image(systemName: "plus")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .frame(width: 32, height: 32)
                            .background(DesktopTheme.paperDeep, in: Circle())
                    }
                    .buttonStyle(DesktopPressButtonStyle())
                    .help("选择 Markdown 或 TXT 文件朗读")
                    .accessibilityLabel("添加附件")
                }

                TextField("通话中发消息", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($inputFocused)
                    .onAppear { inputFocused = typing }
                    .chatSendShortcut(shortcut, submit: submitCallInput)
                    .help("\(shortcut.sendLabel) 发送 · \(shortcut.newlineLabel) 换行")
                    .accessibilityIdentifier("desktop-voice-call-text-input")

                Button {
                    inputFocused = false
                    typing = false
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .frame(width: 32, height: 32)
                        .background(DesktopTheme.paperDeep, in: Circle())
                }
                .buttonStyle(DesktopPressButtonStyle())
                .help("返回语音通话栏")
                .accessibilityLabel("返回通话栏")

                Button(action: submitCallInput) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(canSubmitCallInput ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitCallInput)
                .help("发送给语音助手 \(shortcut.sendLabel)")
                .accessibilityLabel("发送给语音助手")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .desktopGlass(cornerRadius: 22, highlighted: true)
    }

    private var activeBar: some View {
        HStack(spacing: 12) {
            // Brand orb badge
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [phaseAccentColor.opacity(0.95), phaseAccentColor.opacity(0.55)],
                            center: .topLeading,
                            startRadius: 3,
                            endRadius: 24
                        )
                    )
                    .frame(width: 40, height: 40)
                    .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.8))
                    .shadow(color: phaseAccentColor.opacity(0.25), radius: 6, y: 2)

                Image(systemName: brandSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }

            // 5 reactive waveform bars + fine-grained phase title + live timer + mode badge
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    DesktopVoiceFiveBars(
                        phase: session.phase,
                        isMuted: session.isMuted,
                        inputMeter: session.levelMeter,
                        outputMeter: ttsLevelMeter,
                        tint: phaseAccentColor,
                        reduceMotion: reduceMotion
                    )

                    Text(session.isMuted ? "已静音" : session.phase.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    if let startedAt = session.callStartedAt {
                        Text(startedAt, style: .timer)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    } else {
                        Text(session.formattedDuration)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }

                    Text("·")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)

                    Text(session.executionTargetLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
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
                    HStack(spacing: 5) {
                        Image(systemName: session.isPushToTalkActive ? "waveform" : "mic.badge.plus")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(session.isPushToTalkActive ? "说完发送" : "点按说话")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(session.isPushToTalkActive ? .white : DesktopTheme.accentInk)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(
                        session.isPushToTalkActive ? DesktopTheme.accent : DesktopTheme.honeySoft,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }

            // One-click barge-in during speaking
            if session.phase == .speaking {
                Button {
                    session.interruptAndListen()
                } label: {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.accentInk)
                        .frame(width: 34, height: 34)
                        .background(DesktopTheme.honeySoft, in: Circle())
                }
                .buttonStyle(DesktopPressButtonStyle())
                .help("打断当前说话")
                .accessibilityLabel("打断说话")
                .transition(.scale(scale: 0.7).combined(with: .opacity))
            }

            // Mid-call text input toggle
            Button {
                typing = true
                inputFocused = true
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(width: 34, height: 34)
                    .background(DesktopTheme.paperDeep, in: Circle())
            }
            .buttonStyle(DesktopPressButtonStyle())
            .help("通话中打字发消息")
            .accessibilityLabel("通话中打字")
            .accessibilityIdentifier("desktop-voice-call-keyboard")

            // Pick .md / .txt file for segmented reading
            if let onPickFile {
                Button(action: onPickFile) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .frame(width: 34, height: 34)
                        .background(DesktopTheme.paperDeep, in: Circle())
                }
                .buttonStyle(DesktopPressButtonStyle())
                .help("选择 Markdown / TXT 文件朗读")
                .accessibilityLabel("通话中选择文件")
                .accessibilityIdentifier("desktop-voice-call-file-picker")
            }

            // Mute toggle
            Button {
                session.toggleMute()
            } label: {
                Image(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(session.isMuted ? DesktopTheme.danger : DesktopTheme.inkSecondary)
                    .frame(width: 34, height: 34)
                    .background(
                        session.isMuted ? DesktopTheme.danger.opacity(0.12) : DesktopTheme.paperDeep,
                        in: Circle()
                    )
            }
            .buttonStyle(DesktopPressButtonStyle())
            .help(session.isMuted ? "取消静音" : "静音麦克风")
            .accessibilityLabel(session.isMuted ? "取消静音" : "静音")

            // Hang up pill
            Button {
                session.endCall()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 11.5, weight: .bold))
                    Text("挂断")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(DesktopTheme.danger, in: Capsule())
            }
            .buttonStyle(DesktopPressButtonStyle())
            .help("结束语音通话")
            .accessibilityLabel("挂断语音通话")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .desktopGlass(cornerRadius: 22, highlighted: true)
    }

    private var failedBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DesktopTheme.danger)
                .frame(width: 32, height: 32)
                .background(DesktopTheme.danger.opacity(0.12), in: Circle())

            Text(session.errorMessage ?? "语音通话未能接通")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if session.requiresSettingsRedirect {
                Button("去系统设置") {
                    session.openSystemSettings()
                }
                .buttonStyle(.desktopProminent)
            } else {
                Button("重试") {
                    Task { await session.retryLastCall() }
                }
                .buttonStyle(.desktopProminent)
            }

            Button {
                session.dismissFailedState()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .frame(width: 28, height: 28)
                    .background(DesktopTheme.paperDeep, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .desktopGlass(cornerRadius: 20)
    }

    private struct FloatingCaption: Equatable {
        let text: String
        let isStatus: Bool
        let isNotice: Bool
    }

    private var floatingCaption: FloatingCaption? {
        if let status = session.activeStatusLine, !status.isEmpty {
            return FloatingCaption(text: status, isStatus: true, isNotice: false)
        }
        if let fallback = session.fallbackNotice, !fallback.isEmpty {
            return FloatingCaption(text: fallback, isStatus: false, isNotice: true)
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
        if session.isMuted { return DesktopTheme.inkTertiary }
        switch session.phase {
        case .listening: return DesktopTheme.accent
        case .hearing: return Color.green
        case .thinking, .acting, .speaking, .reconnecting: return DesktopTheme.accent
        case .interrupted, .failed: return DesktopTheme.danger
        case .connecting, .idle, .ended: return DesktopTheme.inkTertiary
        }
    }

    private var brandSymbol: String {
        if session.isMuted { return "mic.slash.fill" }
        switch session.phase {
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

/// 5 reactive waveform bars isolated as a leaf view so high-frequency audio level updates
/// never trigger re-renders of the parent transcript or composer container.
private struct DesktopVoiceFiveBars: View {
    let phase: VoiceCallPhase
    let isMuted: Bool
    let inputMeter: VoiceAudioLevelMeter
    let outputMeter: VoiceAudioLevelMeter
    let tint: Color
    let reduceMotion: Bool

    private let baseMultipliers: [CGFloat] = [0.45, 0.85, 1.0, 0.72, 0.50]

    private var liveLevel: CGFloat {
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

/// Subtle ambient bottom glow behind the call bar while a voice call is active.
struct DesktopVoiceCallBottomGlow: View {
    let phase: VoiceCallPhase
    let isMuted: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glowIntensity: Double {
        if isMuted { return 0.05 }
        switch phase {
        case .connecting: return 0.08
        case .reconnecting: return 0.14
        case .listening: return 0.12
        case .hearing: return 0.24
        case .thinking, .acting: return 0.18
        case .speaking: return 0.26
        case .interrupted: return 0.20
        case .failed: return 0.14
        case .idle, .ended: return 0
        }
    }

    private var glowColor: Color {
        if isMuted { return DesktopTheme.inkTertiary }
        switch phase {
        case .hearing: return Color.green
        case .interrupted, .failed: return DesktopTheme.danger
        default: return DesktopTheme.accent
        }
    }

    var body: some View {
        LinearGradient(
            colors: [.clear, glowColor.opacity(glowIntensity * 0.4), glowColor.opacity(glowIntensity)],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 136)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: phase)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isMuted)
    }
}

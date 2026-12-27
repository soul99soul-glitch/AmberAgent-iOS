import SwiftUI

struct DisplayFontSettingsView: View {
    let sharedSettings: IOSSharedSettingsStore

    @Environment(\.dismiss) private var dismiss

    @AppStorage(IOSDisplayPreferenceKeys.pasteLongTextAsFile) private var pasteLongTextAsFile = false
    @AppStorage(IOSDisplayPreferenceKeys.pasteLongTextThreshold) private var pasteLongTextThreshold = IOSChatRenderPreferences.defaultTextThreshold
    @AppStorage(IOSDisplayPreferenceKeys.fontScale) private var fontScale = 1.0
    @AppStorage(IOSDisplayPreferenceKeys.chatFont) private var chatFont = IOSChatFont.default.rawValue
    @AppStorage(IOSDisplayPreferenceKeys.agentName) private var agentName = true
    @AppStorage(IOSDisplayPreferenceKeys.autoExpandThinking) private var autoExpandThinking = true
    @AppStorage(IOSDisplayPreferenceKeys.followGeneration) private var followGeneration = true
    @AppStorage(IOSDisplayPreferenceKeys.activityIslandEdgeGlow) private var activityIslandEdgeGlow = false
    @AppStorage(IOSDisplayPreferenceKeys.completionHaptic) private var completionHaptic = true
    @AppStorage(IOSDisplayPreferenceKeys.replyDeliveryMode) private var replyDeliveryMode = IOSChatReplyDeliveryMode.default.rawValue
    private var selectedFont: IOSChatFont {
        IOSChatFont(rawValue: chatFont) ?? .default
    }

    private var selectedReplyDeliveryMode: IOSChatReplyDeliveryMode {
        IOSChatReplyDeliveryMode(rawValue: replyDeliveryMode) ?? .default
    }

    private var isSegmentedReplyDelivery: Bool {
        selectedReplyDeliveryMode == .segmentedBlocks
    }

    private var effectiveAutoExpandThinking: Bool {
        IOSChatRenderPreferences.effectiveAutoExpandThinking(
            replyDeliveryMode: selectedReplyDeliveryMode,
            autoExpandThinking: autoExpandThinking
        )
    }

    static func applyReplyDeliveryModeSelection(
        _ mode: IOSChatReplyDeliveryMode,
        replyDeliveryMode: inout String,
        autoExpandThinking: inout Bool
    ) {
        replyDeliveryMode = mode.rawValue
        if mode == .segmentedBlocks {
            autoExpandThinking = false
        }
    }

    private var fontScaleLabel: String {
        switch fontScale {
        case ..<0.95: "较小"
        case 0.95..<1.08: "标准"
        case 1.08..<1.20: "较大"
        default: "特大"
        }
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    header
                    fontSection
                    messageSection
                    activitySection
                    interactionSection
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: replyDeliveryMode, initial: true) { _, _ in
            if isSegmentedReplyDelivery && autoExpandThinking {
                autoExpandThinking = false
            }
        }
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回设置", size: 44, symbolSize: 20) {
                dismiss()
            }

            Spacer()

            Text("显示与字体")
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

    private var fontSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "字体")
            AmberFormGroup {
                VStack(spacing: 12) {
                    HStack {
                        Text("聊天字体大小")
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.foreground)
                        Spacer()
                        Text(fontScaleLabel)
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.muted)
                    }

                    HStack(spacing: 12) {
                        Text("A")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted2)
                        Slider(value: $fontScale, in: 0.88...1.25, step: 0.01)
                            .tint(AmberTheme.accent)
                        Text("A")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(AmberTheme.muted)
                    }

                    Button {
                        fontScale = 1.0
                    } label: {
                        Label("重置为默认", systemImage: "arrow.counterclockwise")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(fontScale == 1.0 ? AmberTheme.muted2 : AmberTheme.accent)
                    .disabled(fontScale == 1.0)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("chat-font-size-reset")
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 13)

                DisplayDivider()

                Menu {
                    ForEach(IOSChatFont.allCases) { font in
                        Button(font.title) {
                            chatFont = font.rawValue
                        }
                    }
                } label: {
                    DisplayValueRow(title: "聊天字体", value: selectedFont.title)
                }
            }

            FontPreviewCard(font: selectedFont, scale: fontScale)
                .padding(.top, 10)

            Group {
                if selectedFont == .monospace {
                    Text("等宽字体用于英文与数字，中文使用系统字体。")
                } else {
                    Text("预览展示当前字号与字体在聊天正文中的效果。")
                }
            }
                .font(.caption)
                .foregroundStyle(AmberTheme.muted2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 7)
        }
    }

    private var messageSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "消息显示")
            AmberFormGroup {
                Menu {
                    ForEach(IOSChatReplyDeliveryMode.allCases) { mode in
                        Button(mode.title) {
                            Self.applyReplyDeliveryModeSelection(
                                mode,
                                replyDeliveryMode: &replyDeliveryMode,
                                autoExpandThinking: &autoExpandThinking
                            )
                        }
                    }
                } label: {
                    DisplayValueRow(title: "回复呈现方式", value: selectedReplyDeliveryMode.title)
                }

                DisplayDivider()

                DisplayToggleRow(title: "长文本转为附件", isOn: pasteLongTextAsFile) { pasteLongTextAsFile.toggle() }
                if pasteLongTextAsFile {
                    VStack(spacing: 6) {
                        HStack {
                            Text("字数阈值")
                            Spacer()
                            Text("\(pasteLongTextThreshold) 字").monospacedDigit().foregroundStyle(AmberTheme.muted)
                        }
                        .font(.subheadline)
                        Slider(value: Binding(get: { Double(pasteLongTextThreshold) },
                                              set: { pasteLongTextThreshold = Int($0.rounded()) }),
                               in: Double(IOSChatRenderPreferences.textThresholds.lowerBound)...Double(IOSChatRenderPreferences.textThresholds.upperBound),
                               step: Double(IOSChatRenderPreferences.textThresholdStep))
                            .tint(AmberTheme.accent)
                            .accessibilityLabel("字数阈值")
                            .accessibilityValue("\(pasteLongTextThreshold) 字")
                    }
                    .foregroundStyle(AmberTheme.foreground)
                    .padding(.horizontal, 15)
                    .padding(.bottom, 10)
                }
                DisplayDivider()

                DisplayToggleRow(title: "显示 Agent 名字", isOn: agentName) { agentName.toggle() }

                DisplayDivider()

                DisplayToggleRow(
                    title: "自动展开思考内容",
                    subtitle: isSegmentedReplyDelivery
                        ? "分段呈现模式下思考过程默认收起，切换回流式呈现后可开启。"
                        : "关闭后默认折叠，仍可点击查看思考内容。",
                    isOn: effectiveAutoExpandThinking,
                    isDisabled: isSegmentedReplyDelivery
                ) {
                    guard !isSegmentedReplyDelivery else { return }
                    autoExpandThinking.toggle()
                }

                DisplayDivider()

                DisplayToggleRow(
                    title: "生成完成振动",
                    subtitle: "回复生成完成时轻触一次。",
                    isOn: completionHaptic
                ) {
                    completionHaptic.toggle()
                    Task {
                        try? await IOSLocalNotificationService.shared.refreshTaskCompletionSound()
                    }
                }
            }
        }
    }

    private var activitySection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "活动状态")
            AmberFormGroup {
                DisplayToggleRow(
                    title: "彩色边缘辉光",
                    subtitle: "在顶部活动状态周围显示随状态变化的彩色边光。关闭后仍保留状态图形和文字动画。",
                    isOn: activityIslandEdgeGlow
                ) {
                    activityIslandEdgeGlow.toggle()
                }
            }
        }
    }

    private var interactionSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "滚动")
            AmberFormGroup {
                DisplayToggleRow(title: "生成时跟随滚动", isOn: followGeneration) { followGeneration.toggle() }
            }
        }
    }

}

private struct DisplayDivider: View {
    var body: some View {
        Rectangle()
            .fill(AmberTheme.borderSoft)
            .frame(height: 0.5)
            .padding(.leading, 14)
    }
}

private struct FontPreviewCard: View {
    let font: IOSChatFont
    let scale: Double
    @ScaledMetric(relativeTo: .body) private var scaledBodyPointSize: CGFloat = IOSChatFont.defaultBodyPointSize

    private var boundedScale: Double {
        IOSChatFont.clampedScale(scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("多年以后，面对行刑队，奥雷里亚诺·布恩迪亚上校将会回想起父亲带他去见识冰块的那个遥远的下午。")
            Text(verbatim: "Aa Bb Cc · 0123456789")
                .foregroundStyle(AmberTheme.muted)
        }
            .font(font.font(size: scaledBodyPointSize * boundedScale))
            .foregroundStyle(AmberTheme.foreground2)
            .lineSpacing(3.2 * boundedScale)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(15)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AmberTheme.radiusXLarge, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 0.5)
            }
            .padding(.horizontal, 16)
    }
}

private struct DisplayValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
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
    }
}

private struct DisplayToggleRow: View {
    let title: String
    var subtitle: String?
    let isOn: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(AmberTheme.foreground)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                DisplaySwitch(isOn: isOn)
            }
            .frame(minHeight: subtitle == nil ? 52 : 64)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .opacity(isDisabled ? 0.5 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

private struct DisplaySwitch: View {
    let isOn: Bool

    var body: some View {
        Capsule()
            .fill(isOn ? AmberTheme.accent : AmberTheme.surface2)
            .frame(width: 48, height: 28)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 24, height: 24)
                    .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                    .padding(2)
            }
            .animation(.snappy(duration: 0.18), value: isOn)
    }
}

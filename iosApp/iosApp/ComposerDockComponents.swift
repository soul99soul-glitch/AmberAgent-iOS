import SwiftUI
import UIKit
import Shared

extension View {
    /// 原生 Liquid Glass 输入胶囊:`.regular` 提供半透折射,`.interactive()` 提供触控时的
    /// HDR 高光/透镜响应。低于 iOS 26 时回退到 `.thinMaterial`。
    /// 内部可见(非 private),以便模型议会等其他页面复用同一套原生输入胶囊样式。
    ///
    /// 垫一层与首页同源的轻量半透材质底（`.ultraThinMaterial` + `homeGlassTop`），
    /// 既防止网格/深色画布折射发脏，也保证从后台切回前台首帧（`CABackdropLayer` 异步重绑窗口期）
    /// 玻璃胶囊与边框始终连续可见，不出现约 1 秒的无材质空窗。
    @ViewBuilder
    func composerDockGlass(cornerRadius: CGFloat) -> some View {
        let cornerRadius = AmberTheme.controlRadius(cornerRadius)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let pad: Double = {
            switch AmberThemeRuntime.shared.glassChrome {
            case .standard: 0.24
            case .quieter: 0.20
            case .solid: 0.52
            }
        }()
        let borderWidth = max(0.5, AmberTheme.designBorderWidth)
        if #available(iOS 26.0, *) {
            // 输入框胶囊不启用 `.interactive()`，避免长按输入框时产生轻微放大形变并被父级边界裁切。
            // 单层 Liquid Glass + 轻色垫底，避免叠加 .ultraThinMaterial 导致双 CABackdropLayer 实时采样。
            background(AmberTheme.homeGlassTop.opacity(pad), in: shape)
                .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
                .overlay {
                    shape
                        .strokeBorder(AmberTheme.border.opacity(0.38), lineWidth: borderWidth)
                        .allowsHitTesting(false)
                }
        } else {
            background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.stroke(AmberTheme.border.opacity(0.42), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
        }
    }
}

/// 「回到底部」悬浮玻璃圆键 —— 上滑看历史时浮现在输入框正上方,点击跳回最新消息。
/// 复用 composer 的原生 Liquid Glass 圆形样式,保持视觉统一。
struct ChatScrollToBottomButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(AmberTheme.foreground2)
                .frame(width: 38, height: 38)
                .modifier(ComposerDockCircleGlass())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Circle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.9, haptic: .selection))
        .accessibilityLabel("回到最新消息")
    }
}

/// Apple Music dock 风格的独立圆形发送/停止键 —— 与输入胶囊分离的原生 Liquid Glass。
/// 可发送时显示强调色圆底和白色箭头，生成时在半透玻璃底上显示红色方块，禁用时显示灰色箭头。
/// 内部可见(非 private),以便模型议会等其他页面复用同一颗原生发送键。
struct ComposerDockSendButton: View {
    var isLoading: Bool
    var isStopping: Bool = false
    var sendEnabled: Bool
    var diameter: CGFloat = 54
    let onSend: () -> Void
    let onStop: () -> Void

    private var isActionable: Bool { isLoading || sendEnabled }

    var body: some View {
        Button {
            if isStopping { return }
            AmberHaptics.trigger(isLoading ? .mediumImpact : .lightImpact)
            if isLoading { onStop() } else { onSend() }
        } label: {
            ZStack {
                Image(systemName: isLoading ? "stop.fill" : "arrow.up")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .opacity(isStopping ? 0 : 1)
                // 只在停止中挂载：透明的 ProgressView 仍会持续动画并逐帧重绘玻璃按钮。
                if isStopping {
                    ProgressView()
                        .controlSize(.small)
                        .tint(AmberTheme.muted)
                }
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .modifier(ComposerDockCircleGlass(
                interactive: false,
                tint: !isLoading && sendEnabled ? AmberTheme.accent : nil
            ))
        }
        .buttonStyle(.plain)
        .disabled(!isActionable)
        .disabled(isStopping)
        .accessibilityLabel(isStopping ? "正在停止生成" : (isLoading ? "停止生成" : "发送消息"))
    }

    private var iconColor: Color {
        if isLoading { return AmberTheme.accentRed }
        return sendEnabled ? .white : AmberTheme.muted
    }
}

@MainActor
final class ComposerInputController {
    weak var textView: UITextView?

    func currentText() -> String? {
        textView?.text
    }

    func committedText() -> String? {
        guard let textView else { return nil }
        textView.unmarkText()
        return textView.text
    }

    @discardableResult
    func resignFirstResponderIfNeeded() -> Bool {
        ChatRenderProbe.record("keyboard-resign")
        return ChatRenderProbe.measureUs("us:keyboard-resign") {
            if let textView, textView.isFirstResponder {
                return textView.resignFirstResponder()
            }
            return UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
            )
        }
    }
}

struct ComposerPlaceholderText: View {
    let text: String
    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }
    @ScaledMetric(relativeTo: .body) private var scaledBodyPointSize: CGFloat = IOSChatFont.defaultBodyPointSize

    private var selectedFont: IOSChatFont {
        IOSChatFont(rawValue: chatFont) ?? .default
    }

    var body: some View {
        Text(text)
            .font(selectedFont.font(size: scaledBodyPointSize * IOSChatFont.clampedScale(fontScale)))
            .foregroundStyle(AmberTheme.muted2)
            .lineLimit(1)
            .allowsHitTesting(false)
    }
}

struct ComposerExternalDraftToken: Equatable {
    let runStateID: ObjectIdentifier
    let revision: UInt64
}

struct ComposerInputTextView: UIViewRepresentable {
    private enum DraftChannel {
        case binding(Binding<String>)
        case external(
            token: ComposerExternalDraftToken,
            read: @MainActor () -> String,
            write: @MainActor (String) -> Void
        )
    }

    private let draftChannel: DraftChannel
    private var attachLongText: (@MainActor (String) -> Bool)?
    @Binding var height: CGFloat
    var isFocused: Binding<Bool>
    var isEnabled: Bool
    var sendOnEnter: Bool
    var controller: ComposerInputController
    var onSubmit: () -> Void

    init(
        text: Binding<String>,
        height: Binding<CGFloat>,
        isFocused: Binding<Bool>,
        isEnabled: Bool,
        sendOnEnter: Bool,
        controller: ComposerInputController,
        onSubmit: @escaping () -> Void
    ) {
        self.draftChannel = .binding(text)
        self._height = height
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.sendOnEnter = sendOnEnter
        self.controller = controller
        self.onSubmit = onSubmit
    }

    init(
        externalDraftToken: ComposerExternalDraftToken,
        readDraft: @escaping @MainActor () -> String,
        writeDraft: @escaping @MainActor (String) -> Void,
        height: Binding<CGFloat>,
        isFocused: Binding<Bool>,
        isEnabled: Bool,
        sendOnEnter: Bool,
        controller: ComposerInputController,
        attachLongText: (@MainActor (String) -> Bool)? = nil,
        onSubmit: @escaping () -> Void
    ) {
        self.attachLongText = attachLongText
        self.draftChannel = .external(token: externalDraftToken, read: readDraft, write: writeDraft)
        self._height = height
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.sendOnEnter = sendOnEnter
        self.controller = controller
        self.onSubmit = onSubmit
    }

    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }

    private let minHeight: CGFloat = 40
    private let maxLines: CGFloat = 5

    @MainActor
    private func currentDraftText() -> String {
        switch draftChannel {
        case .binding(let binding):
            return binding.wrappedValue
        case .external(_, let read, _):
            return read()
        }
    }

    @MainActor
    private func writeDraftText(_ newText: String) {
        switch draftChannel {
        case .binding(let binding):
            if binding.wrappedValue != newText {
                binding.wrappedValue = newText
            }
        case .external(_, _, let write):
            write(newText)
        }
    }

    private var externalDraftToken: ComposerExternalDraftToken? {
        if case .external(let token, _, _) = draftChannel { return token }
        return nil
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        controller.textView = textView
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.font = context.coordinator.resolvedFont(
            chatFont: chatFont,
            fontScale: fontScale,
            contentSizeCategory: textView.traitCollection.preferredContentSizeCategory
        )
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = .label
        textView.tintColor = UIColor(AmberTheme.accent)
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.isScrollEnabled = false
        textView.keyboardDismissMode = .interactive
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let initialText = currentDraftText()
        if !initialText.isEmpty {
            textView.text = initialText
        }
        context.coordinator.lastSyncedExternalDraftToken = externalDraftToken
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        controller.textView = textView
        let targetFont = context.coordinator.resolvedFont(
            chatFont: chatFont,
            fontScale: fontScale,
            contentSizeCategory: textView.traitCollection.preferredContentSizeCategory
        )
        if textView.font != targetFont {
            textView.font = targetFont
        }
        switch draftChannel {
        case .binding(let binding):
            if textView.markedTextRange == nil, textView.text != binding.wrappedValue {
                textView.text = binding.wrappedValue
            }
        case .external:
            context.coordinator.applyExternalDraftIfNeeded(to: textView)
        }
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        textView.returnKeyType = sendOnEnter ? .send : .default
        context.coordinator.updateFocus(for: textView)
        context.coordinator.updateHeight(for: textView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        if coordinator.controller.textView === uiView {
            coordinator.controller.textView = nil
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private struct CachedFontKey: Equatable {
            let chatFont: String
            let clampedScale: Double
            let contentSizeCategory: UIContentSizeCategory
        }

        var parent: ComposerInputTextView
        let controller: ComposerInputController
        var lastSyncedExternalDraftToken: ComposerExternalDraftToken?
        private var cachedFontKey: CachedFontKey?
        private var cachedUIFont: UIFont?
        private var lastMeasuredText: String?
        private var lastMeasuredWidth: CGFloat = 0
        private var lastMeasuredFont: UIFont?
        private var lastMeasuredInsets: UIEdgeInsets = .zero
        private var measurementRevision = 0
        private var focusUpdateScheduled = false

        init(parent: ComposerInputTextView) {
            self.parent = parent
            self.controller = parent.controller
        }

        @MainActor
        func resolvedFont(
            chatFont: String,
            fontScale: Double,
            contentSizeCategory: UIContentSizeCategory
        ) -> UIFont {
            let clamped = IOSChatFont.clampedScale(fontScale)
            let key = CachedFontKey(
                chatFont: chatFont,
                clampedScale: clamped,
                contentSizeCategory: contentSizeCategory
            )
            if let cachedUIFont, cachedFontKey == key {
                return cachedUIFont
            }
            let baseScaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: IOSChatFont.defaultBodyPointSize)
            let pointSize = baseScaled * clamped
            let selectedFont = IOSChatFont(rawValue: chatFont) ?? .default
            let resolved = selectedFont.uiFont(size: pointSize, weight: .regular)
            cachedFontKey = key
            cachedUIFont = resolved
            return resolved
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            ChatRenderProbe.record("keyboard:begin-editing")
            ChatRenderProbe.beginScene("keyboard-show", ttlSeconds: 2.5, restart: false)
            ChatRenderProbe.measureUs("us:keyboard-editing-delegate") {
                parent.isFocused.wrappedValue = true
            }
        }

        // Ending composition may synchronously call the delegate. Never send the old marked
        // span back through the replacement draft's binding.
        private var applyingExternalDraft = false
        @discardableResult
        func applyExternalDraftIfNeeded(to textView: UITextView) -> Bool {
            guard let token = parent.externalDraftToken, lastSyncedExternalDraftToken != token else { return false }
            guard !applyingExternalDraft else { return true }
            applyingExternalDraft = true
            defer { applyingExternalDraft = false }
            if textView.markedTextRange != nil { textView.unmarkText() }
            lastSyncedExternalDraftToken = token
            textView.text = parent.currentDraftText()
            updateHeight(for: textView)
            return true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            applyExternalDraftIfNeeded(to: textView)
            ChatRenderProbe.record("keyboard:end-editing")
            ChatRenderProbe.beginScene("keyboard-hide", ttlSeconds: 2.5, restart: false)
            ChatRenderProbe.measureUs("us:keyboard-editing-delegate") {
                parent.isFocused.wrappedValue = false
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            if !applyExternalDraftIfNeeded(to: textView) {
                parent.writeDraftText(textView.text)
            }
            updateHeight(for: textView)
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText replacement: String
        ) -> Bool {
            if textView.markedTextRange == nil, parent.isEnabled,
               replacement.utf8.count > IOSChatRenderPreferences.textThresholds.lowerBound,
               parent.attachLongText?(replacement) == true {
                return false
            }
            guard replacement == "\n", parent.sendOnEnter else { return true }
            if textView.markedTextRange != nil {
                return true
            }
            parent.onSubmit()
            return false
        }

        func updateFocus(for textView: UITextView) {
            let needsFocus = parent.isEnabled && parent.isFocused.wrappedValue && !textView.isFirstResponder
            let needsResign = (!parent.isEnabled || !parent.isFocused.wrappedValue) && textView.isFirstResponder
            guard needsFocus || needsResign, !focusUpdateScheduled else { return }
            focusUpdateScheduled = true
            // UIKit changes the responder chain synchronously. Doing that inside
            // updateUIView re-enters SwiftUI's AttributeGraph update on device.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.focusUpdateScheduled = false
                guard let textView, self.controller.textView === textView,
                      textView.window != nil else { return }
                if (!self.parent.isEnabled || !self.parent.isFocused.wrappedValue), textView.isFirstResponder {
                    ChatRenderProbe.record("keyboard-resign")
                    _ = ChatRenderProbe.measureUs("us:keyboard-resign") {
                        textView.resignFirstResponder()
                    }
                } else if self.parent.isEnabled, self.parent.isFocused.wrappedValue,
                          !textView.isFirstResponder {
                    ChatRenderProbe.record("keyboard-become")
                    _ = ChatRenderProbe.measureUs("us:keyboard-become") {
                        textView.becomeFirstResponder()
                    }
                }
            }
        }

        func updateHeight(for textView: UITextView) {
            let width = textView.bounds.width
            guard width > 0 else { return }
            let font = textView.font ?? .preferredFont(forTextStyle: .body)
            guard lastMeasuredText != textView.text || lastMeasuredWidth != width ||
                    lastMeasuredFont != font || lastMeasuredInsets != textView.textContainerInset else { return }
            lastMeasuredText = textView.text
            lastMeasuredWidth = width
            lastMeasuredFont = font
            lastMeasuredInsets = textView.textContainerInset
            measurementRevision &+= 1
            let revision = measurementRevision
            let fittingSize = textView.sizeThatFits(
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            )
            let maxHeight = ceil(font.lineHeight * parent.maxLines)
                + textView.textContainerInset.top
                + textView.textContainerInset.bottom
            let nextHeight = min(max(parent.minHeight, ceil(fittingSize.height)), maxHeight)
            let shouldScroll = fittingSize.height > maxHeight + 0.5
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, self.measurementRevision == revision,
                      self.controller.textView === textView else { return }
                if abs(self.parent.height - nextHeight) > 0.5 {
                    self.parent.height = nextHeight
                }
                if textView.isScrollEnabled != shouldScroll {
                    textView.isScrollEnabled = shouldScroll
                }
            }
        }
    }
}

struct ComposerDockCircleGlass: ViewModifier {
    var interactive: Bool = true
    var tint: Color? = nil

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .background(tint?.opacity(0.88) ?? AmberTheme.glass.opacity(0.16), in: Circle())
                .glassEffect(.regular.interactive(interactive), in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder((tint ?? AmberTheme.border).opacity(tint == nil ? 0.36 : 0.48), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            content
                .background {
                    if let tint {
                        Circle().fill(tint)
                    } else {
                        Circle().fill(.ultraThinMaterial)
                    }
                }
                .overlay {
                    Circle().stroke(AmberTheme.border.opacity(0.42), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
        }
    }
}

struct ContextRingButton: View {
    let snapshot: ChatContextSnapshot
    let compactState: ChatContextCompactState
    let action: () -> Void
    @State private var rotates = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented

    /// 0.5% 步进（18pt 环上约 0.28pt，肉眼不可辨）：流式每拍的占用增长不再
    /// 各自触发一段 0.3s 动画，避免环与玻璃按钮在整段流式中逐帧重算。
    private var displayedFillFraction: CGFloat {
        (snapshot.contextFillFraction * 200).rounded() / 200
    }

    private var shouldRotate: Bool {
        compactState.isActive && !reduceMotion && scenePhase == .active && !isUnderlyingSheetPresented
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                if compactState.isActive {
                    Circle()
                        .stroke(Color.blue.opacity(0.16), lineWidth: 3)
                    Circle()
                        .trim(from: 0.05, to: 0.78)
                        .stroke(Color.blue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(shouldRotate && rotates ? 360 : 0))
                        .animation(
                            shouldRotate ? .linear(duration: 1.0).repeatForever(autoreverses: false) : nil,
                            value: rotates
                        )
                    Image(systemName: "shippingbox")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.blue)
                } else {
                    // 轨道:强调色(用户可调的主题色,不一定是琥珀)的「很浅」版本,由 mix 混白得到。
                    // 不能用 accent.opacity(...):半透明强调色会和背后的玻璃混色,深色玻璃会把它压暗,
                    // 所以调透明度看着都一样。mix(with:.white) 才是真正把强调色调浅成不透明、背景无关的浅色。
                    Circle()
                        .stroke(AmberTheme.accent.mix(with: .white, by: 0.82), lineWidth: 3)
                    // 进度:随上下文增长用强调色覆盖填充,呈现增长效果。填充上限按模型真实
                    // contextWindow 计算(见 snapshot.contextFillFraction)。
                    Circle()
                        .trim(from: 0, to: displayedFillFraction)
                        .stroke(AmberTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: displayedFillFraction)
                }
            }
            .frame(width: 18, height: 18)
            .frame(width: 34, height: 34)
            .modifier(ComposerDockCircleGlass())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.9, haptic: .selection))
        .onChange(of: shouldRotate, initial: true) { _, active in
            rotates = active
        }
        .accessibilityLabel("上下文统计")
        .accessibilityValue(compactState.isActive ? "正在压缩上下文" : snapshot.occupancyText)
    }
}

struct ComposerContextPanel: View {
    let snapshot: ChatContextSnapshot
    let jevRunSummary: IOSJevRunSummary?

    init(
        snapshot: ChatContextSnapshot,
        jevRunSummary: IOSJevRunSummary? = nil
    ) {
        self.snapshot = snapshot
        self.jevRunSummary = jevRunSummary
    }

    var body: some View {
        ComposerPopoverSurface(width: popoverWidth) {
            VStack(spacing: 14) {
                HStack(spacing: 14) {
                    VStack {
                        ZStack {
                            Circle()
                                .stroke(AmberTheme.surface2, lineWidth: 8)
                            Circle()
                                // 下一轮预计装载量 / 模型窗口。0 时空环。
                                .trim(from: 0, to: snapshot.contextFillFraction)
                                .stroke(
                                    AmberTheme.accent,
                                    style: StrokeStyle(lineWidth: 8, lineCap: .round)
                                )
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 52, height: 52)
                    }
                    .frame(width: 68)

                    VStack(spacing: 8) {
                        ComposerContextCompactStatRow(
                            label: "总消息数",
                            value: "\(snapshot.messageCount)"
                        )
                        ComposerContextCompactStatRow(
                            label: "上下文",
                            value: snapshot.occupancyText
                        )
                        ComposerContextCompactStatRow(label: "速度", value: snapshot.speedText)
                        ComposerContextCompactStatRow(label: "缓存命中率", value: snapshot.cacheHitRateText)
                    }
                    .frame(maxWidth: .infinity)
                }

                if let jevRunSummary, jevRunSummary.decisions > 0 {
                    Divider()
                    ComposerJevRunSummaryDetails(summary: jevRunSummary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 18)
        }
    }

    private var popoverWidth: CGFloat {
        (jevRunSummary?.decisions ?? 0) > 0 ? 300 : 248
    }
}

private struct ComposerJevRunSummaryDetails: View {
    let summary: IOSJevRunSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(IOSAppLocalization.string("本轮快速判断", defaultValue: "本轮快速判断"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)

            ComposerContextCompactStatRow(
                label: "判断次数",
                value: formattedCount(summary.decisions, unit: "次")
            )
            ComposerContextCompactStatRow(
                label: "记忆选中",
                value: summary.memorySelected.map { formattedCount($0, unit: "条") } ?? missingValue
            )
            ComposerContextCompactStatRow(
                label: "注入筛查命中",
                value: summary.memoryInjectionHits.map { formattedCount($0, unit: "条") } ?? missingValue
            )
            ComposerContextCompactStatRow(
                label: "隐藏字符",
                value: summary.hiddenCharacters.map { formattedCount($0, unit: "字") } ?? missingValue
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(IOSAppLocalization.string("所选模型 ID", defaultValue: "所选模型 ID"))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                Text(summary.selectedModelId ?? missingValue)
                    .font(.caption.monospaced())
                    .foregroundStyle(summary.selectedModelId == nil ? AmberTheme.muted : AmberTheme.foreground)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var missingValue: String {
        IOSAppLocalization.string("暂无数据", defaultValue: "暂无数据")
    }

    private func formattedCount(_ count: Int, unit: String) -> String {
        let number = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
        return "\(number) \(IOSAppLocalization.string(unit, defaultValue: unit))"
    }
}

struct ComposerContextCompactStatRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(IOSAppLocalization.string(label, defaultValue: label))
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)

            Spacer(minLength: 10)

            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
    }
}

struct ComposerPopoverDivider: View {
    let index: Int
    var leadingInset: CGFloat = 44

    var body: some View {
        if index > 0 {
            Divider()
                .overlay(AmberTheme.borderSoft)
                .padding(.leading, leadingInset)
        }
    }
}

struct ComposerPopoverSurface<Content: View>: View {
    let width: CGFloat
    let content: Content

    init(width: CGFloat, @ViewBuilder content: () -> Content) {
        self.width = width
        self.content = content()
    }

    var body: some View {
        content
            .frame(width: width)
            .amberGlass(cornerRadius: 14, interactive: false)
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AmberTheme.border.opacity(0.75), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.12), radius: 22, y: 5)
    }
}

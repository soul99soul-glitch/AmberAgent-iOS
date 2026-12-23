import ImageIO
import SwiftUI
import UIKit
import Shared

/// UIKit 驱动的 variableColor SF Symbol 动画(等价 SwiftUI
/// `.symbolEffect(.variableColor.iterative.reversing, isActive:)`)。
/// 动画运行在 CA/UIKit 层,不占用 SwiftUI ViewGraph 的每帧更新预算——
/// 这是"隔离常驻指示动画"的标准做法,不是动画降级。
struct ChatUIKitVariableColorSymbol: UIViewRepresentable {
    let systemName: String
    let pointSize: CGFloat
    let weight: UIFont.Weight
    let tint: UIColor
    let isActive: Bool

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: pointSize,
            weight: symbolWeight
        )
        view.image = UIImage(systemName: systemName)
        view.tintColor = tint
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        applyEffect(to: view, active: isActive)
        context.coordinator.effectActive = isActive
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.tintColor = tint
        if context.coordinator.effectActive != isActive {
            applyEffect(to: view, active: isActive)
            context.coordinator.effectActive = isActive
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var effectActive = false
    }

    private var symbolWeight: UIImage.SymbolWeight {
        switch weight {
        case .bold: return .bold
        case .medium: return .medium
        case .regular: return .regular
        default: return .semibold
        }
    }

    private func applyEffect(to view: UIImageView, active: Bool) {
        if active {
            view.addSymbolEffect(.variableColor.iterative.reversing)
        } else {
            view.removeAllSymbolEffects()
        }
    }
}

struct ChatReasoningCard: View {
    let bodyText: String
    private let hasBodyText: Bool
    var isThinking: Bool = false
    var startedAt: Date? = nil
    var finishedSeconds: Double? = nil
    var levelLabel: String? = nil
    var autoCloseThinking: Bool = true
    var autoExpandThinking: Bool = true
    @State private var isExpanded: Bool
    @State private var userToggled = false
    /// Reduce Motion 下的自动收起跳过动画（collection 终态即刻重测，动画会错相位）。
    /// 用户手动 toggle 与思考开始展开前复位。
    @State private var suppressesShowsBodyAnimation = false
    /// 终态软收起：高度上限逐帧 ramp 到 0，cell 逐帧重测、滚动逐帧钉底，
    /// 上方内容平滑上移——替代单帧砍掉 100+pt 的跳变。收起期间 body 保持挂载。
    @State private var isCollapsingAtTerminal = false
    @State private var collapseHeightLimit: CGFloat? = nil
    @State private var collapseToken = UUID()
    /// 思考正文是否被高度上限裁切——驱动 mask 底部渐变（未裁切不洗淡短正文）。
    @State private var bodyIsClipped = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented

    /// 正文可见 = 已展开，或终态软收起进行中（高度已 ramp 到 0 但尚未卸载）。
    private var bodyPresent: Bool { showsBody || isCollapsingAtTerminal }

    /// 正文高度上限：软收起期间用 ramp 值，否则思考中 180 / 完成后 260。
    private var bodyHeightLimit: CGFloat {
        collapseHeightLimit ?? (isThinking ? 180 : 260)
    }

    private var effectiveAutoExpandThinking: Bool {
        !IOSChatRenderPreferences.shared.isSegmentedReplyDelivery && autoExpandThinking
    }

    init(
        bodyText: String,
        isThinking: Bool = false,
        startedAt: Date? = nil,
        finishedSeconds: Double? = nil,
        levelLabel: String? = nil,
        autoCloseThinking: Bool = true,
        autoExpandThinking: Bool = true
    ) {
        self.bodyText = bodyText
        self.isThinking = isThinking
        self.startedAt = startedAt
        self.finishedSeconds = finishedSeconds
        self.levelLabel = levelLabel
        self.autoCloseThinking = autoCloseThinking
        self.autoExpandThinking = autoExpandThinking
        let hasInitialBodyText = Self.hasVisibleText(bodyText)
        self.hasBodyText = hasInitialBodyText
        let effectiveInitialAutoExpand = !IOSChatRenderPreferences.shared.isSegmentedReplyDelivery && autoExpandThinking
        self._isExpanded = State(initialValue: hasInitialBodyText && effectiveInitialAutoExpand && (isThinking || !autoCloseThinking))
    }

    /// 推理正文是否含可见字符。
    ///
    /// 不用 `trimmingCharacters(in:).isEmpty`:它的成本取决于首字符是否为空白。
    /// 首字符非空白时 Foundation 走零拷贝快路径(1M 字符实测 ~2µs);一旦正文以
    /// 空白或换行开头(模型 thinking 很常见),它会真的分配一份全文副本——同规模
    /// 实测 ~90µs/次。可见性现在只在输入快照初始化时计算一次，
    /// 圆角、chevron、高度和展开状态观察都复用这个 Bool。
    /// `contains` 在首个非空白字符处返回,与首字符形态无关,恒为亚微秒。
    static func hasVisibleText(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    static func animatesStreamingBody(isThinking: Bool, reduceMotion: Bool) -> Bool {
        isThinking && !reduceMotion
    }

    private var levelSuffix: String {
        guard let levelLabel, !levelLabel.isEmpty else { return "" }
        return " · \(levelLabel)"
    }

    private var showsBody: Bool {
        isExpanded && hasBodyText
    }

    private func setExpanded(_ expanded: Bool, duration: Double) {
        guard isExpanded != expanded else { return }
        ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        if reduceMotion {
            isExpanded = expanded
        } else {
            withAnimation(.easeInOut(duration: duration)) {
                isExpanded = expanded
            }
        }
    }

    /// 终态软收起：高度上限从思考期上限逐帧 ramp 到 0（0.2s easeOut），
    /// representable 每帧按新上限重测、collection 高度连续变化，滚动逐帧钉底——
    /// 上方内容平滑上移，替代旧方案单帧砍掉百余 pt 的跳变。ramp 结束后再真正
    /// 卸载正文（此刻高度已为 0，卸载不再产生任何尺寸变化）。
    private func collapseSoftlyAtTerminal() {
        ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        guard showsBody else {
            isExpanded = false
            return
        }
        let token = UUID()
        collapseToken = token
        isCollapsingAtTerminal = true
        // ramp 已驱动全部视觉运动；卸载时的 showsBody 翻转（chevron/圆角）
        // 不再走 0.28s 动画，避免内容收口后的「二次动作」。
        suppressesShowsBodyAnimation = true
        collapseHeightLimit = 180
        withAnimation(.easeOut(duration: 0.2)) {
            collapseHeightLimit = 0
        }
        // 0.3s：easeOut 0.2s + 完成瞬间重帧叠加的余量（旧 0.26s 偏紧）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard collapseToken == token else { return }
            isExpanded = false
            isCollapsingAtTerminal = false
            collapseHeightLimit = nil
        }
    }

    private func cancelPendingCollapse() {
        collapseToken = UUID()
        isCollapsingAtTerminal = false
        collapseHeightLimit = nil
    }

    private var capsuleFill: Color {
        AmberTheme.accent.opacity(isThinking ? 0.10 : 0.08)
    }

    private var capsuleStroke: Color {
        AmberTheme.accent.opacity(isThinking ? 0.20 : 0.16)
    }

    /// 思考内容顶部底部的渐变模糊 mask。
    /// 顶部 0→1(前 band 淡出),中间全不透明；底部渐变只在内容被裁切时启用——
    /// 短正文（≤2 行）时固定 12pt 双渐变会把整段洗灰、末行「追光」。
    /// band 随高度自适应 min(12, h/3)。
    private func reasoningFadeMask(isClipped: Bool) -> some View {
        GeometryReader { geo in
            let band = min(12, geo.size.height * 0.33)
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: band)
                Rectangle()
                if isClipped {
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: band)
                }
            }
        }
    }

    private func titleText(elapsed: Int?) -> String {
        if isThinking {
            if let elapsed {
                return IOSAppLocalization.formatted(
                    "思考中 %lld 秒%@",
                    defaultValue: "思考中 %lld 秒%@",
                    arguments: [Int64(elapsed), levelSuffix]
                )
            }
            return IOSAppLocalization.formatted(
                "思考中%@",
                defaultValue: "思考中%@",
                arguments: [levelSuffix]
            )
        }
        if let finishedSeconds {
            return IOSAppLocalization.formatted(
                "思考了 %@ 秒%@",
                defaultValue: "思考了 %@ 秒%@",
                arguments: [Self.formatFinishedSeconds(finishedSeconds), levelSuffix]
            )
        }
        return IOSAppLocalization.formatted(
            "思考过程%@",
            defaultValue: "思考过程%@",
            arguments: [levelSuffix]
        )
    }

    /// 不足 1 秒按 0.1 精度显示(最小 0.1,避免「0 秒」/「0.0 秒」);≥1 秒显示整数。
    private static func formatFinishedSeconds(_ seconds: Double) -> String {
        let rounded = (seconds * 10).rounded() / 10
        if rounded >= 1 { return "\(Int(rounded.rounded()))" }
        return String(
            format: "%.1f",
            locale: IOSAppLanguagePreference.selected().resolvedLocale(),
            max(0.1, rounded)
        )
    }

    @ViewBuilder
    private var titleLabel: some View {
        if isThinking, let startedAt {
            if isUnderlyingSheetPresented || scenePhase != .active {
                Text(titleText(elapsed: Int(max(0, Date().timeIntervalSince(startedAt)))))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground2)
            } else {
                // Live ticking elapsed counter driven by the shared 1Hz UIKit label
                // (zero SwiftUI TimelineView / ViewGraph ticks per second).
                AmberLiveElapsedLabel(
                    textStyle: .footnote,
                    weight: .medium,
                    design: .default,
                    monospacedDigits: true,
                    color: AmberTheme.foreground2,
                    isLive: true,
                    compressesHorizontally: false,
                    formatText: { date in
                        titleText(elapsed: Int(max(0, date.timeIntervalSince(startedAt))))
                    }
                )
            }
        } else {
            Text(titleText(elapsed: nil))
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.foreground2)
        }
    }

    // Compact cream pill: thought-cloud + "思考中 N 秒 · Auto" (live) / "思考了 N 秒 · Auto" (done) +
    // chevron. Expands to a height-capped, auto-scrolling view of the streaming reasoning text.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                // 软收起进行中忽略点击（0.2s 窗口），避免与 ramp 互相打架。
                guard hasBodyText, !isCollapsingAtTerminal else { return }
                userToggled = true
                suppressesShowsBodyAnimation = false
                setExpanded(!isExpanded, duration: 0.22)
            } label: {
                HStack(spacing: 7) {
                    // Koboyo 实心思维泡：一眼是「在想」，小尺寸仍饱满；进行中轻呼吸。
                    ChatKoboyoSpinningIcon(
                        mark: .solidThoughtCloud,
                        pointSize: 14,
                        tint: UIColor(AmberTheme.accentAmber),
                        isActive: isThinking && !reduceMotion
                    )

                    titleLabel

                    // Collapsed: hug content (chevron sits right after the title). Expanded: push
                    // the chevron to the right edge, matching the full-width reading area below.
                    if bodyPresent { Spacer(minLength: 6) }

                    if hasBodyText {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted)
                            .rotationEffect(.degrees(bodyPresent ? 180 : 0))
                    }
                }
                .frame(minHeight: 18)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(AmberPressFeedbackStyle(pressedScale: hasBodyText ? 0.98 : 1, haptic: hasBodyText ? .selection : nil))
            // 与工具胶囊同款 hug 高度（勿再钉 44pt，否则奶油壳被撑高一截）。
            .contentShape(Rectangle())
            .accessibilityValue(hasBodyText ? (showsBody ? "已展开" : "已折叠") : "无思考正文")

            if bodyPresent {
                // 推理正文增长不再经 SwiftUI ScrollViewReader 逐 chunk 重排并回写
                // scrollTo。UITextView 自己维护文本与滚动位置，外层只接收真实高度。
                ChatReasoningBodyTextView(
                    text: bodyText,
                    maxHeight: bodyHeightLimit,
                    followsBottomOnFirstPresentation: isThinking,
                    animatesNewWords: Self.animatesStreamingBody(
                        isThinking: isThinking,
                        reduceMotion: reduceMotion
                    ),
                    onClippedChanged: { bodyIsClipped = $0 }
                )
                .frame(maxHeight: bodyHeightLimit)
                .mask(reasoningFadeMask(isClipped: bodyIsClipped))
                // 从底部滑入/滑出:展开时从下往上出现,收回时从上往下消失(底部先收)。
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(
            capsuleFill,
            in: RoundedRectangle(cornerRadius: bodyPresent ? AmberTheme.radiusLarge : 17, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: bodyPresent ? AmberTheme.radiusLarge : 17, style: .continuous)
                .stroke(capsuleStroke, lineWidth: 0.7)
        }
        // Clip to the capsule so the collapsing content can never render outside / through it.
        .clipShape(RoundedRectangle(cornerRadius: bodyPresent ? AmberTheme.radiusLarge : 17, style: .continuous))
        // 与工具行保持相同占位，透明留白不撑大胶囊外壳。
        .frame(minHeight: 44, alignment: .leading)
        // 统一驱动所有依赖 showsBody/isExpanded 的视觉变化(圆角、chevron、高度增删),
        // 覆盖自动展开/收回路径(它们不经过 withAnimation)和用户 toggle 路径。
        .animation(
            reduceMotion || suppressesShowsBodyAnimation ? nil : .easeInOut(duration: 0.28),
            value: showsBody
        )
        .onChange(of: hasBodyText) { _, newValue in
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
            guard effectiveAutoExpandThinking, isThinking, !userToggled else { return }
            if newValue {
                setExpanded(true, duration: 0.28)
            }
        }
        .onChange(of: bodyText.count) { _, _ in
            if bodyPresent {
                ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
            }
        }
        .onChange(of: showsBody) { _, _ in
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        .onChange(of: isCollapsingAtTerminal) { _, _ in
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        .onChange(of: isThinking) { _, nowThinking in
            guard !userToggled else { return }
            if nowThinking {
                suppressesShowsBodyAnimation = false
                cancelPendingCollapse()
                setExpanded(effectiveAutoExpandThinking && hasBodyText, duration: 0.28)
            } else if autoCloseThinking {
                if reduceMotion {
                    // Reduce Motion：跳过动画，单次 layout 直接落到最终高度。
                    suppressesShowsBodyAnimation = true
                    isExpanded = false
                } else {
                    collapseSoftlyAtTerminal()
                }
            }
        }
        .onChange(of: effectiveAutoExpandThinking) { _, enabled in
            guard !userToggled else { return }
            cancelPendingCollapse()
            suppressesShowsBodyAnimation = false
            setExpanded(enabled && hasBodyText && (isThinking || !autoCloseThinking), duration: 0.28)
        }
    }

}

private struct ChatReasoningBodyTextView: UIViewRepresentable {
    let text: String
    let maxHeight: CGFloat
    let followsBottomOnFirstPresentation: Bool
    let animatesNewWords: Bool
    var onClippedChanged: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> ChatReasoningTextView {
        let storage = NSTextStorage()
        let layoutManager = ChatReasoningLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: ChatReasoningTextView.unboundedMeasuringHeight))
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        let textView = ChatReasoningTextView(frame: .zero, textContainer: container)
        container.heightTracksTextView = false
        container.size.height = ChatReasoningTextView.unboundedMeasuringHeight
        textView.onClippedChanged = onClippedChanged
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        // isScrollEnabled = true:保持可滚动(超长内容可查看),且不覆盖标题(VStack 布局正常)。
        // 短文本在固定 frame 内上方对齐(textContainerInset 控制留白)。
        textView.isScrollEnabled = true
        textView.showsVerticalScrollIndicator = false
        textView.textContainerInset = UIEdgeInsets(top: 2, left: 12, bottom: 10, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: textView.traitCollection)
        textView.textColor = UIColor(AmberTheme.muted)
        textView.adjustsFontForContentSizeCategory = true
        textView.alwaysBounceVertical = false
        // The live window is bounded. Use exact line positions; viewport-only
        // estimates would move the scroll extent as fading glyphs redraw.
        layoutManager.allowsNonContiguousLayout = false
        textView.accessibilityIdentifier = "chat.reasoning.body"
        return textView
    }

    func updateUIView(_ textView: ChatReasoningTextView, context: Context) {
        textView.onClippedChanged = onClippedChanged
        textView.apply(
            text: text,
            font: UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: textView.traitCollection),
            color: UIColor(AmberTheme.muted),
            followsBottomOnFirstPresentation: followsBottomOnFirstPresentation,
            animatesNewWords: animatesNewWords
        )
    }

    static func dismantleUIView(_ uiView: ChatReasoningTextView, coordinator: Void) {
        uiView.prepareForRemoval()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ChatReasoningTextView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        // Same contract as Chat `ParagraphUIView`: never call UITextView.sizeThatFits
        // with an unbounded height. That path mutates the container and relayouts
        // the whole document on every 48ms thinking beat.
        return uiView.fittingSize(forWidth: width, maxHeight: maxHeight)
    }
}

/// Fade glyph drawing without editing attributed text on every display frame.
/// TextKit keeps the authoritative color, selection and layout; overlapping
/// character ranges share the lowest alpha when they map to the same glyph.
final class ChatReasoningLayoutManager: NSLayoutManager {
    struct OpacityRange {
        let range: NSRange
        let alpha: CGFloat
    }

    private(set) var opacityRanges: [OpacityRange] = []

    func setOpacityRanges(_ ranges: [OpacityRange]) {
        let dirtyRanges = opacityRanges + ranges
        opacityRanges = ranges
        let documentRange = NSRange(location: 0, length: textStorage?.length ?? 0)
        for item in dirtyRanges {
            let range = NSIntersectionRange(item.range, documentRange)
            if range.length > 0 { invalidateDisplay(forCharacterRange: range) }
        }
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        guard !opacityRanges.isEmpty, let context = UIGraphicsGetCurrentContext() else {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
            return
        }
        let documentRange = NSRange(location: 0, length: textStorage?.length ?? 0)
        let visibleFades = opacityRanges.compactMap { item -> OpacityRange? in
            let characters = NSIntersectionRange(item.range, documentRange)
            guard characters.length > 0 else { return nil }
            let glyphs = NSIntersectionRange(
                glyphRange(forCharacterRange: characters, actualCharacterRange: nil), glyphsToShow
            )
            return glyphs.length > 0 ? OpacityRange(range: glyphs, alpha: item.alpha) : nil
        }
        guard !visibleFades.isEmpty else {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
            return
        }
        let boundaries = Set([glyphsToShow.location, NSMaxRange(glyphsToShow)] +
            visibleFades.flatMap { [$0.range.location, NSMaxRange($0.range)] }).sorted()
        for (start, end) in zip(boundaries, boundaries.dropFirst()) where end > start {
            let alpha = visibleFades.filter { NSLocationInRange(start, $0.range) }.map(\.alpha).min() ?? 1
            context.saveGState()
            context.setAlpha(alpha)
            super.drawGlyphs(forGlyphRange: NSRange(location: start, length: end - start), at: origin)
            context.restoreGState()
        }
    }
}

@MainActor
private final class ChatReasoningTextView: UITextView, UITextViewDelegate {
    private struct WordFade {
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let range: NSRange
    }

    /// Finite stand-in for "unbounded". `.greatestFiniteMagnitude` makes
    /// TextKit line-fragment math pathologically slow (Chat `ParagraphUIView`).
    static let unboundedMeasuringHeight: CGFloat = 10_000_000
    // Keep the same bounded window during streaming, manual scrolling, and
    // completion. Restoring full text here would reintroduce the layout stall.

    private static let wordFadeDuration: CFTimeInterval = 0.5

    /// 尾段淡入时长与正文 ParagraphUIView.unitFadeDuration 同构（0.5×12/N，
    /// 地板 1/30s）：快流/排空期正文墨迹快干时，思考框尾段不再独自拖 0.5s
    /// 渐隐——两处「墨量×时长 ≈ 6 字·秒」恒定，观感同速收干。
    private static func tailFadeDuration(forAppendedLength length: Int) -> CFTimeInterval {
        guard length > 12 else { return wordFadeDuration }
        return max(1.0 / 30.0, wordFadeDuration * 12.0 / CFTimeInterval(length))
    }
    private static let bottomTolerance: CGFloat = 8
    /// 跟随滑动：由渲染进程插值（主线程卡一帧也不顿）。至少滑 0.28s，
    /// 大段追赶时限速 540pt/s，保持单帧步进 ≤10pt 的节奏契约。
    private static let followGlideMinimumDuration: CFTimeInterval = 0.28
    private static let followSpeed: CGFloat = 540
    private static let glideKey = "amber.reasoning.glide"

    private var renderedText = ""
    private var textWindow = ChatTextWindow()
    private var renderedOmissionNotice: String?
    private var storageText = ""
    private var renderedFont: UIFont?
    private var renderedColor: UIColor?
    private var activeWordFades: [WordFade] = []
    private var displayLink: CADisplayLink?
    private var followsBottom = false
    private var hasAppliedContent = false
    private var smoothsFollowing = true
    private var lastClipped: Bool?
    private var lastUnconstrainedHeight: CGFloat = 0
    private var lastMeasureWidth: CGFloat = 0
    private var lastFittingMaxHeight: CGFloat = 0

    /// 内容是否被高度上限裁切——供卡片决定 mask 底部渐变（短正文不洗淡）。
    var onClippedChanged: ((Bool) -> Void)?

    override func layoutSubviews() {
        if bounds.width > 0 { synchronizeTextContainer(forWidth: bounds.width) }
        super.layoutSubviews()
        glideToBottomIfFollowing()
        let clipped = contentSize.height > bounds.height + 1
        if clipped != lastClipped {
            lastClipped = clipped
            onClippedChanged?(clipped)
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            finishWordFades()
            stopDisplayLink()
        }
    }

    func prepareForRemoval() {
        finishWordFades()
        stopDisplayLink()
    }

    func fittingSize(forWidth width: CGFloat, maxHeight: CGFloat) -> CGSize {
        lastFittingMaxHeight = maxHeight
        if abs(width - lastMeasureWidth) < 0.5, lastUnconstrainedHeight >= maxHeight {
            return CGSize(width: width, height: maxHeight)
        }
        // UITextView.sizeThatFits temporarily changes the TextKit container.
        // Read its actual laid-out glyphs at a stable width instead, so measuring
        // a clipped card cannot transiently change the document's scroll extent.
        synchronizeTextContainer(forWidth: width)
        _ = layoutManager.glyphRange(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let height = ceil(used.height + textContainerInset.top + textContainerInset.bottom)
        lastUnconstrainedHeight = height
        lastMeasureWidth = width
        return CGSize(width: width, height: min(maxHeight, height))
    }

    private func synchronizeTextContainer(forWidth width: CGFloat) {
        let textWidth = max(1, width - textContainerInset.left - textContainerInset.right)
        guard abs(textContainer.size.width - textWidth) >= 0.5 ||
                textContainer.size.height != Self.unboundedMeasuringHeight else { return }
        textContainer.size = CGSize(width: textWidth, height: Self.unboundedMeasuringHeight)
        layoutManager.invalidateLayout(forCharacterRange: NSRange(location: 0, length: textStorage.length),
            actualCharacterRange: nil)
        lastMeasureWidth = 0
    }

    func apply(
        text newText: String,
        font newFont: UIFont,
        color newColor: UIColor,
        followsBottomOnFirstPresentation: Bool,
        animatesNewWords: Bool
    ) {
        // 同 ChatTextWindow.update：外来字符串先原生化，下面的相等/前缀比较才不随思考长度变慢。
        var newText = newText
        newText.makeContiguousUTF8()
        if hasAppliedContent {
            updateFollowOwnership()
        } else {
            followsBottom = followsBottomOnFirstPresentation
            hasAppliedContent = true
        }
        smoothsFollowing = animatesNewWords

        let resolvedColor = newColor.resolvedColor(with: traitCollection)
        let styleChanged = renderedFont?.isEqual(newFont) != true ||
            renderedColor?.isEqual(resolvedColor) != true
        renderedFont = newFont
        renderedColor = resolvedColor
        if styleChanged {
            font = newFont
            textColor = resolvedColor
            lastUnconstrainedHeight = 0
            lastMeasureWidth = 0
        }

        if newText == renderedText, !styleChanged,
           textWindow.omissionNotice == renderedOmissionNotice {
            if !animatesNewWords {
                finishWordFades()
            }
            requestBottomFollow()
            return
        }

        let oldText = renderedText
        let previousWindowText = textWindow.text
        let sourceAppended = textWindow.update(newText)
        let isLogicalAppend = !styleChanged && sourceAppended
        let targetStorage = textWindow.displayText
        let attributes: [NSAttributedString.Key: Any] = [
            .font: newFont,
            .foregroundColor: resolvedColor,
        ]
        if !styleChanged, targetStorage.hasPrefix(storageText),
           (targetStorage as NSString).length > (storageText as NSString).length,
           !storageText.isEmpty {
            let oldLength = (storageText as NSString).length
            let suffix = (targetStorage as NSString).substring(from: oldLength)
            textStorage.append(NSAttributedString(string: suffix, attributes: attributes))
            if animatesNewWords {
                appendTailFade(in: NSRange(
                    location: oldLength,
                    length: (targetStorage as NSString).length - oldLength
                ))
            } else {
                finishWordFades()
            }
        } else if isLogicalAppend, slideWindow(
            from: previousWindowText,
            addedLength: newText.utf16.count - oldText.utf16.count,
            attributes: attributes,
            animatesNewWords: animatesNewWords
        ) {
            // Retained glyphs keep their in-flight fade as the prefix leaves.
        } else if targetStorage != storageText || styleChanged {
            finishWordFades()
            attributedText = NSAttributedString(string: targetStorage, attributes: attributes)
            lastUnconstrainedHeight = 0
            lastMeasureWidth = 0
            if animatesNewWords, !targetStorage.isEmpty,
               isLogicalAppend || storageText.isEmpty {
                let addedLength = isLogicalAppend
                    ? max(0, newText.utf16.count - oldText.utf16.count)
                    : textStorage.length
                let fadeLength = min(addedLength, textWindow.text.utf16.count)
                appendTailFade(in: NSRange(
                    location: textStorage.length - fadeLength,
                    length: fadeLength
                ))
            }
        } else if !animatesNewWords {
            finishWordFades()
        }
        renderedText = newText
        renderedOmissionNotice = textWindow.omissionNotice
        storageText = targetStorage

        accessibilityLabel = targetStorage
        requestBottomFollow()
    }

    private func slideWindow(
        from oldBody: String,
        addedLength: Int,
        attributes: [NSAttributedString.Key: Any],
        animatesNewWords: Bool
    ) -> Bool {
        let body = textWindow.text as NSString
        let retainedLength = body.length - addedLength
        let old = oldBody as NSString
        guard addedLength > 0, retainedLength > 0, retainedLength <= old.length,
              body.substring(to: retainedLength) == old.substring(from: old.length - retainedLength)
        else { return false }

        let removedLength = textStorage.length - retainedLength
        let notice = textWindow.omissionNotice.map { $0 + "\n" } ?? ""
        let noticeLength = notice.utf16.count
        let retainedRange = NSRange(location: removedLength, length: retainedLength)
        activeWordFades = activeWordFades.compactMap { fade in
            let overlap = NSIntersectionRange(fade.range, retainedRange)
            guard overlap.length > 0 else { return nil }
            return WordFade(
                startTime: fade.startTime,
                duration: fade.duration,
                range: NSRange(location: overlap.location - removedLength + noticeLength,
                               length: overlap.length)
            )
        }
        // The top-replace below shifts every retained line up in the
        // document. Pin the visible text by measuring the retained region's
        // start before/after the edit and compensating contentOffset by the
        // same delta; a following glide then continues from the pinned spot.
        stopGlide()
        let beforeY = lineFragmentY(atCharacterIndex: removedLength)
        textStorage.beginEditing()
        textStorage.replaceCharacters(
            in: NSRange(location: 0, length: removedLength),
            with: NSAttributedString(string: notice, attributes: attributes)
        )
        textStorage.append(NSAttributedString(
            string: body.substring(from: retainedLength), attributes: attributes
        ))
        textStorage.endEditing()
        lastUnconstrainedHeight = 0
        lastMeasureWidth = 0
        let delta = beforeY - lineFragmentY(atCharacterIndex: noticeLength)
        let newY = max(-adjustedContentInset.top, contentOffset.y - delta)
        setContentOffset(CGPoint(x: contentOffset.x, y: newY), animated: false)
        if animatesNewWords {
            appendTailFade(in: NSRange(location: noticeLength + retainedLength, length: addedLength))
        } else {
            finishWordFades()
        }
        return true
    }

    /// Document-space y of the line fragment containing `index`, used to
    /// measure how far a retained line moves when `slideWindow` edits
    /// `textStorage` (see call site).
    private func lineFragmentY(atCharacterIndex index: Int) -> CGFloat {
        // UITextView lays out non-contiguously; force the prefix so the y is exact, not estimated.
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: index + 1))
        let glyphIndex = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil
        ).location
        return layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil).origin.y
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        stopGlide()
        followsBottom = false
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // The pan reads contentOffset as its origin; land the model on what
        // is on screen first so grabbing mid-glide does not jump.
        if gestureRecognizer === panGestureRecognizer { stopGlide() }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private func updateFollowOwnership() {
        if isTracking || isDragging || isDecelerating {
            followsBottom = false
        } else if isAtBottom {
            followsBottom = true
        }
    }

    private func glideToBottomIfFollowing() {
        guard followsBottom, !isTracking, !isDragging, !isDecelerating else { return }
        // 卡片还在长高（未到高度上限）时内容本该完整可见；新行先于卡片高度到达
        // 的那一瞬间不能当成要滚动，否则每长一行都会上下晃一次。
        guard bounds.height >= lastFittingMaxHeight - 0.5 else { return }
        let targetY = bottomOffsetY
        guard abs(contentOffset.y - targetY) > 0.5 else { return }
        guard smoothsFollowing, window != nil else {
            stopGlide()
            contentOffset.y = targetY
            return
        }
        // 模型直接落到目标；屏幕上从当前可见位置用一段叠加动画滑过去（合并掉
        // 未滑完的旧段），位置连续，且整体速度不超过 followSpeed。
        // presentation 是上一帧的画面：只有滑动进行中它才代表屏幕位置；否则
        // 模型值可能刚被改过（窗口前移补偿），以模型为准。
        let visibleY = layer.animation(forKey: Self.glideKey) != nil
            ? (layer.presentation()?.bounds.origin.y ?? contentOffset.y)
            : contentOffset.y
        removeGlides()
        UIView.performWithoutAnimation {
            contentOffset = CGPoint(x: contentOffset.x, y: targetY)
        }
        let remaining = visibleY - targetY
        guard abs(remaining) > 0.5 else { return }
        let glide = CABasicAnimation(keyPath: "bounds.origin.y")
        glide.fromValue = remaining
        glide.toValue = 0
        glide.isAdditive = true
        glide.duration = max(Self.followGlideMinimumDuration, Double(abs(remaining) / Self.followSpeed))
        glide.timingFunction = CAMediaTimingFunction(name: .linear)
        layer.add(glide, forKey: Self.glideKey)
    }

    private func removeGlides() {
        layer.removeAnimation(forKey: Self.glideKey)
    }

    private func stopGlide() {
        guard layer.animation(forKey: Self.glideKey) != nil else { return }
        let visibleY = layer.presentation()?.bounds.origin.y ?? contentOffset.y
        removeGlides()
        contentOffset.y = visibleY
    }

    private var bottomOffsetY: CGFloat {
        max(
            -adjustedContentInset.top,
            contentSize.height - bounds.height + adjustedContentInset.bottom
        )
    }

    private var isAtBottom: Bool {
        contentSize.height <= bounds.height + 1 ||
            contentOffset.y >= bottomOffsetY - Self.bottomTolerance
    }

    private func requestBottomFollow() {
        guard followsBottom else { return }
        setNeedsLayout()
    }

    /// 每拍只记录一个尾段淡入范围。Display link 更新绘制透明度，
    /// 不再通过文本属性编辑触发 TextKit 的处理和重排版。
    private func appendTailFade(in range: NSRange) {
        guard range.length > 0 else { return }
        activeWordFades.append(WordFade(
            startTime: CACurrentMediaTime(),
            duration: Self.tailFadeDuration(forAppendedLength: range.length),
            range: range
        ))
        updateWordFades(at: CACurrentMediaTime())
        startDisplayLink()
    }

    private func finishWordFades() {
        activeWordFades.removeAll()
        (layoutManager as? ChatReasoningLayoutManager)?.setOpacityRanges([])
        stopDisplayLinkIfIdle()
    }

    @objc private func displayLinkTick(_ displayLink: CADisplayLink) {
        updateWordFades(at: CACurrentMediaTime())
        stopDisplayLinkIfIdle()
    }

    private func updateWordFades(at currentTime: CFTimeInterval) {
        guard !activeWordFades.isEmpty else { return }
        activeWordFades.removeAll { currentTime - $0.startTime >= $0.duration }
        let ranges = activeWordFades.compactMap { fade -> ChatReasoningLayoutManager.OpacityRange? in
            guard NSMaxRange(fade.range) <= textStorage.length else { return nil }
            let elapsed = currentTime - fade.startTime
            let progress = min(max(elapsed / max(fade.duration, 0.001), 0), 1)
            return ChatReasoningLayoutManager.OpacityRange(range: fade.range, alpha: Self.easeOut(CGFloat(progress)))
        }
        (layoutManager as? ChatReasoningLayoutManager)?.setOpacityRanges(ranges)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let displayLink = CADisplayLink(target: self, selector: #selector(displayLinkTick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        displayLink.add(to: .main, forMode: .common)
        self.displayLink = displayLink
    }

    private func stopDisplayLinkIfIdle() {
        if activeWordFades.isEmpty { stopDisplayLink() }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private static func easeOut(_ progress: CGFloat) -> CGFloat {
        let squared = progress * progress
        let cubed = squared * progress
        let remaining = 1 - progress
        return 3 * remaining * remaining * progress * 0.1 +
            3 * remaining * squared + cubed
    }
}

struct ChatEmptyState: View {
    @State private var prompt = Self.randomPrompt()

    var body: some View {
        VStack(spacing: 18) {
            AmberEmptyStateMark()
                .padding(.bottom, 2)

            VStack(spacing: 7) {
                Text("今天想聊点什么？")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)

                Text(prompt)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 34)
        .padding(.top, 104)
    }

    private static func randomPrompt() -> String {
        [
            "先随便说一句也可以。",
            "有个念头的话，直接丢给我。",
            "想写、想查、想整理，都可以从一句话开始。",
            "要解决问题也行，只是聊聊也行。",
            "不知道从哪开始的话，先说现在卡在哪。"
        ].randomElement() ?? "先随便说一句也可以。"
    }
}

private struct AmberEmptyStateMark: View {
    private static let markDiameter: CGFloat = 56
    private static let orbitDiameter: CGFloat = 62
    private static let orbitLineWidth: CGFloat = 1
    private static let dotDiameter: CGFloat = 5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.scenePhase) private var scenePhase

    private var isOrbitPaused: Bool {
        reduceMotion || isUnderlyingSheetPresented || scenePhase != .active
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            AmberTheme.surface.opacity(0.94),
                            AmberTheme.accent.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: Self.markDiameter, height: Self.markDiameter)
                .overlay {
                    Circle()
                        .stroke(AmberTheme.borderSoft.opacity(0.9), lineWidth: 0.7)
                }
                .shadow(color: AmberTheme.accent.opacity(0.10), radius: 9, x: 0, y: 5)

            Circle()
                .stroke(AmberTheme.accent.opacity(0.22), lineWidth: Self.orbitLineWidth)
                .frame(width: Self.orbitDiameter, height: Self.orbitDiameter)
                .opacity(reduceMotion ? 0.12 : 1)

            Text("A")
                .font(.system(size: 30, weight: .semibold, design: .serif))
                .foregroundStyle(AmberTheme.foreground)
                .offset(y: -1)

            AmberEmptyStateOrbitDotView(
                orbitDiameter: Self.orbitDiameter,
                dotDiameter: Self.dotDiameter,
                accentColor: AmberTheme.accent,
                paused: isOrbitPaused
            )
            .frame(width: 76, height: 76)
            .allowsHitTesting(false)
        }
        .frame(width: 76, height: 76)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-empty-state-mark")
    }
}

/// CoreAnimation-driven 5pt orbit dot capped at 24-30Hz so the static mark and "A" glyph never rebuild on SwiftUI ticks.
private struct AmberEmptyStateOrbitDotView: UIViewRepresentable {
    let orbitDiameter: CGFloat
    let dotDiameter: CGFloat
    let accentColor: Color
    let paused: Bool

    func makeUIView(context: Context) -> AmberEmptyStateOrbitDotLayerView {
        AmberEmptyStateOrbitDotLayerView()
    }

    func updateUIView(_ view: AmberEmptyStateOrbitDotLayerView, context: Context) {
        view.configure(
            orbitDiameter: orbitDiameter,
            dotDiameter: dotDiameter,
            accentColor: UIColor(accentColor),
            paused: paused
        )
    }
}

private final class AmberEmptyStateOrbitDotLayerView: UIView {
    private static let orbitKey = "amberEmptyStateOrbit"
    private let rotatorLayer = CALayer()
    private let dotLayer = CAShapeLayer()
    private var orbitDiameter: CGFloat = 62
    private var dotDiameter: CGFloat = 5
    private var accentUIColor: UIColor = .systemOrange
    private var externalPaused = false
    private var isSceneBackgrounded = false
    private var animationPaused = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.addSublayer(rotatorLayer)
        rotatorLayer.addSublayer(dotLayer)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func configure(orbitDiameter: CGFloat, dotDiameter: CGFloat, accentColor: UIColor, paused: Bool) {
        self.orbitDiameter = orbitDiameter
        self.dotDiameter = dotDiameter
        self.accentUIColor = accentColor
        self.externalPaused = paused
        applyDotAppearance()
        ensureOrbitAnimation()
        syncEffectivePauseState()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotatorLayer.bounds = bounds
        rotatorLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.bounds = CGRect(x: 0, y: 0, width: dotDiameter, height: dotDiameter)
        dotLayer.path = CGPath(ellipseIn: dotLayer.bounds, transform: nil)
        dotLayer.contentsScale = traitCollection.displayScale
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY - orbitDiameter / 2)
        applyDotAppearance()
        CATransaction.commit()
        ensureOrbitAnimation()
        syncEffectivePauseState()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIScene.willEnterForegroundNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSceneDidEnterBackground(_:)),
                name: UIScene.didEnterBackgroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSceneWillEnterForeground(_:)),
                name: UIScene.willEnterForegroundNotification,
                object: nil
            )
            isSceneBackgrounded = window.windowScene?.activationState == .background
        }
        syncEffectivePauseState()
    }

    @objc private func handleSceneDidEnterBackground(_ notification: Notification) {
        isSceneBackgrounded = true
        syncEffectivePauseState()
    }

    @objc private func handleSceneWillEnterForeground(_ notification: Notification) {
        isSceneBackgrounded = false
        syncEffectivePauseState()
    }

    private func applyDotAppearance() {
        let resolved = accentUIColor.resolvedColor(with: traitCollection)
        dotLayer.fillColor = resolved.cgColor
        dotLayer.opacity = 0.9
        dotLayer.shadowColor = resolved.withAlphaComponent(0.45).cgColor
        dotLayer.shadowOpacity = 1
        dotLayer.shadowRadius = 5
        dotLayer.shadowOffset = .zero
        dotLayer.shadowPath = dotLayer.path
    }

    private func ensureOrbitAnimation() {
        guard rotatorLayer.animation(forKey: Self.orbitKey) == nil else { return }
        let animation = CABasicAnimation(keyPath: "transform.rotation.z")
        animation.fromValue = 0.0
        animation.toValue = Double.pi * 2.0
        animation.duration = 7.2
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        animation.isRemovedOnCompletion = false
        rotatorLayer.add(animation, forKey: Self.orbitKey)
    }

    private func syncEffectivePauseState() {
        let shouldPause = externalPaused || isSceneBackgrounded || window == nil
        guard shouldPause != animationPaused else { return }
        animationPaused = shouldPause
        if shouldPause {
            let time = rotatorLayer.convertTime(CACurrentMediaTime(), from: nil)
            rotatorLayer.speed = 0
            rotatorLayer.timeOffset = time
        } else {
            let time = rotatorLayer.timeOffset
            rotatorLayer.speed = 1
            rotatorLayer.timeOffset = 0
            rotatorLayer.beginTime = 0
            rotatorLayer.beginTime = rotatorLayer.convertTime(CACurrentMediaTime(), from: nil) - time
        }
    }
}

// MARK: - Image attachment helpers

// UIImage 不可变；后台任务只读取此实例以完成编码。
private struct ChatImageEncodingInput: @unchecked Sendable {
    let image: UIImage
}

/// Bounds concurrent ImageIO downsample + encode work during multi-photo imports
/// so large photo batches cannot stack peak decoded bitmaps simultaneously.
private actor ChatImageDecodeConcurrencyGate {
    private let limit: Int
    private var activeCount = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func withPermit<T: Sendable>(_ operation: () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        if activeCount < limit {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        await withCheckedContinuation { continuation in
            waiters.append((id: waiterID, continuation: continuation))
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

/// Compresses an image into a self-contained `data:` URL (sent to the model) plus a small
/// JPEG used only for the composer thumbnail. Downscaling keeps the persisted payload small.
enum ChatImageEncoder {
    static let maxSendDimension: CGFloat = 1536
    static let maxThumbnailDimension: CGFloat = 160
    static let maxConcurrentDecodes = 2

    private static let decodeGate = ChatImageDecodeConcurrencyGate(limit: maxConcurrentDecodes)

    /// Downsamples raw encoded image data via ImageIO without allocating a full-resolution bitmap.
    /// Applies EXIF orientation (`kCGImageSourceCreateThumbnailWithTransform: true`) and preserves alpha.
    static func downsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsampledImage(from: source, maxPixelSize: maxPixelSize)
    }

    /// Downsamples an image file URL via ImageIO without loading or decoding a full-resolution bitmap.
    /// Applies EXIF orientation (`kCGImageSourceCreateThumbnailWithTransform: true`) and preserves alpha.
    static func downsampledImage(from url: URL, maxPixelSize: Int) -> UIImage? {
        guard maxPixelSize > 0 else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsampledImage(from: source, maxPixelSize: maxPixelSize)
    }

    private static func downsampledImage(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    static func encode(_ image: UIImage) -> (dataUrl: String, previewData: Data)? {
        guard let jpeg = sendJPEGData(image) else { return nil }
        let dataUrl = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        let thumb = downscaled(image, maxDimension: maxThumbnailDimension)
        let previewData = thumb.jpegData(compressionQuality: 0.6) ?? jpeg
        return (dataUrl, previewData)
    }

    static func encode(data: Data) -> (dataUrl: String, previewData: Data)? {
        guard let image = downsampledImage(from: data, maxPixelSize: Int(maxSendDimension)) else {
            return nil
        }
        return encode(image)
    }

    static func decodeAndEncodeOffMain(_ data: Data) async -> (dataUrl: String, previewData: Data)? {
        await decodeGate.withPermit {
            await Task.detached(priority: .userInitiated) {
                encode(data: data)
            }.value
        }
    }

    static func decodeJPEGOffMain(from data: Data) async -> Data? {
        await decodeGate.withPermit {
            await Task.detached(priority: .userInitiated) {
                sendJPEGData(from: data)
            }.value
        }
    }

    static func downsampleOffMain(from data: Data, maxPixelSize: Int) async -> UIImage? {
        await decodeGate.withPermit {
            await Task.detached(priority: .userInitiated) {
                downsampledImage(from: data, maxPixelSize: maxPixelSize)
            }.value
        }
    }

    static func decodeJPEGOffMain(contentsOf url: URL) async -> Data? {
        await decodeGate.withPermit {
            await Task.detached(priority: .userInitiated) {
                sendJPEGData(contentsOf: url)
            }.value
        }
    }

    static func encodeOffMain(_ image: UIImage) async -> (dataUrl: String, previewData: Data)? {
        let input = ChatImageEncodingInput(image: image)
        return await decodeGate.withPermit {
            await Task.detached(priority: .userInitiated) {
                encode(input.image)
            }.value
        }
    }

    static func sendJPEGData(_ image: UIImage) -> Data? {
        downscaled(image, maxDimension: maxSendDimension).jpegData(compressionQuality: 0.7)
    }

    static func sendJPEGData(from data: Data) -> Data? {
        guard let image = downsampledImage(from: data, maxPixelSize: Int(maxSendDimension)) else {
            return nil
        }
        return image.jpegData(compressionQuality: 0.7)
    }

    static func sendJPEGData(contentsOf url: URL) -> Data? {
        guard let image = downsampledImage(from: url, maxPixelSize: Int(maxSendDimension)) else {
            return nil
        }
        return image.jpegData(compressionQuality: 0.7)
    }

    private static func downscaled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Right-aligned "visual recognition in progress" indicator shown on the user side while
/// the OCR-fallback vision model reads the image, with a breathing animation.
struct VisionRecognitionIndicator: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .scaleEffect(reduceMotion ? 1 : (pulse ? 1.18 : 0.86))
                    .opacity(reduceMotion ? 1 : (pulse ? 1.0 : 0.55))
                Text("视觉识别中…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AmberTheme.surface, in: Capsule())
            .overlay(Capsule().stroke(AmberTheme.borderSoft, lineWidth: 1))
        }
        .onAppear {
            startPulseIfNeeded()
        }
        .onChange(of: reduceMotion) { _, _ in
            startPulseIfNeeded()
        }
    }

    private func startPulseIfNeeded() {
        guard !reduceMotion else {
            pulse = false
            return
        }
        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

/// Thin SwiftUI wrapper over `UIImagePickerController` for the 拍照 (camera) path.
struct CameraPicker: UIViewControllerRepresentable {
    let onComplete: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onComplete: (UIImage?) -> Void
        init(onComplete: @escaping (UIImage?) -> Void) { self.onComplete = onComplete }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onComplete(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onComplete(nil)
        }
    }
}

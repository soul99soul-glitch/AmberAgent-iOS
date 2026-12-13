import AppKit
import SwiftUI

/// Lets the transcript offer pinning for code blocks without coupling Markdown rendering to the shelf.
struct DesktopCodePinning: Equatable {
    let messageID: UUID
    let conversationID: UUID
    let shelf: DesktopArtifactShelf
    let isPinned: @MainActor (String) -> Bool
    let toggle: @MainActor (_ code: String, _ language: String) -> Void

    static func == (lhs: DesktopCodePinning, rhs: DesktopCodePinning) -> Bool {
        lhs.messageID == rhs.messageID && lhs.conversationID == rhs.conversationID && lhs.shelf === rhs.shelf
    }
}

extension EnvironmentValues {
    @Entry var desktopCodePinning: DesktopCodePinning?
    @Entry var desktopStreamingMarkdown = false
    @Entry var desktopSegmentedBlockEntrance = false
}

struct DesktopMarkdown: View {
    let text: String
    var fontFamily: DesktopMessageFontFamily = .system
    var fontSize: Double = 15
    /// While true, newly arrived text fades in and growth glides instead of snapping.
    var streaming = false
    /// While true (segmented reply delivery), each newly committed block fades in gently with opacity only.
    var segmentedEntrance = false
    var maxWidth: CGFloat = 520
    var messageID: String? = nil
    var textPartIndex: Int = 0
    var isMessageComplete: Bool = true
    @Environment(\.desktopIntelligentUIEnabled) private var intelligentUIEnabled
    @State private var cache = DesktopMarkdownCache()

    var body: some View {
        content
            .environment(\.desktopStreamingMarkdown, streaming)
            .environment(\.desktopSegmentedBlockEntrance, segmentedEntrance)
    }

    @ViewBuilder private var content: some View {
        if intelligentUIEnabled && GenUIFenceSegmentParser.mayContainGenUIFence(text) {
            let genUiSegments = GenUIFenceSegmentParser.parse(
                text,
                isStreaming: streaming,
                surfaceIdPrefix: "mac_stream_\(messageID ?? "msg")_\(textPartIndex)",
                sourceMessageId: messageID ?? ""
            )
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(genUiSegments.enumerated()), id: \.offset) { idx, seg in
                    switch seg {
                    case .text(let subtext):
                        visualContent(subtext, isTailStreaming: streaming && idx == genUiSegments.count - 1)
                    case .surface(let surface, let isPreview):
                        GenUINativeSurfaceView(
                            surface: surface,
                            isPreview: isPreview || streaming,
                            isSourceMessageComplete: isMessageComplete && !streaming,
                            sourceMessageID: messageID
                        )
                        .id("mac-genui-fence:\(messageID ?? "msg"):\(surface.surfaceId):\(surface.revision)")
                    case .loading(let fallback):
                        HStack(spacing: 8) {
                            IOSGenerationActivityIndicator(isActive: streaming)
                            Text(fallback ?? "正在构建交互卡片…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesktopTheme.inset, in: RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium))
                    case .fallbackText(let fb):
                        visualContent(fb, isTailStreaming: false)
                    }
                }
            }
        } else {
            let taskSegments = cache.taskSegments(for: text, streaming: streaming, enabled: intelligentUIEnabled)
            if !taskSegments.isEmpty {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(taskSegments.indices, id: \.self) { index in
                        segmentView(index: index, segment: taskSegments[index], totalCount: taskSegments.count)
                    }
                }
            } else {
                visualContent(text, isTailStreaming: streaming)
            }
        }
    }

    @ViewBuilder
    private func visualContent(_ source: String, isTailStreaming: Bool) -> some View {
        let widgetSegments = cache.widgetSegments(for: source, streaming: isTailStreaming, enabled: intelligentUIEnabled)
        if !widgetSegments.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(widgetSegments) { segment in
                    switch segment {
                    case .text(_, let content):
                        DesktopMarkdownBlocks(
                            blocks: DesktopMarkdownParser.parse(content, streaming: isTailStreaming),
                            fontFamily: fontFamily,
                            fontSize: fontSize,
                            streaming: isTailStreaming && !segmentedEntrance,
                            segmentedEntrance: segmentedEntrance,
                            maxWidth: maxWidth
                        )
                        .font(fontFamily.swiftUIFont(size: fontSize))
                    case .widget(let widget):
                        DesktopGenerativeWidgetCard(
                            widget: widget,
                            isStreaming: isTailStreaming,
                            enabled: intelligentUIEnabled
                        )
                    case .loading:
                        DesktopGenerativeWidgetLoadingView()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let blocks = cache.blocks(for: source, streaming: isTailStreaming)
            DesktopMarkdownBlocks(
                blocks: blocks,
                fontFamily: fontFamily,
                fontSize: fontSize,
                streaming: isTailStreaming && !segmentedEntrance,
                segmentedEntrance: segmentedEntrance,
                maxWidth: maxWidth
            )
            .font(fontFamily.swiftUIFont(size: fontSize))
        }
    }

    @ViewBuilder
    private func segmentView(index: Int, segment: IOSIntelligentUISegment, totalCount: Int) -> some View {
        let isTail = streaming && index == totalCount - 1
        switch segment {
        case .text(let subtext):
            visualContent(subtext, isTailStreaming: isTail)
        case .card(let definition):
            if streaming {
                IOSIntelligentUIStreamingPreviewView(
                    preview: IOSIntelligentUIStreamingPreview.complete(definition),
                    generationNamespace: "\(messageID ?? "message"):\(textPartIndex):\(definition.cardID)",
                    isAnimating: streaming
                )
            } else {
                DesktopIntelligentUIBlock(
                    definition: definition,
                    isMessageComplete: isMessageComplete,
                    interactionEnabled: intelligentUIEnabled,
                    messageID: messageID,
                    textPartIndex: textPartIndex
                )
            }
        case .loading:
            if let preview = cache.streamingPreview(for: text) {
                IOSIntelligentUIStreamingPreviewView(
                    preview: preview,
                    generationNamespace: "\(messageID ?? "message"):\(textPartIndex):preview:\(index)",
                    isAnimating: streaming
                )
            } else {
                HStack(spacing: 8) {
                    IOSGenerationActivityIndicator(isActive: streaming)
                    Text("正在组织任务界面…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesktopTheme.inset, in: RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium))
                .overlay(
                    RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium)
                        .stroke(DesktopTheme.hairline, lineWidth: 1)
                )
            }
        case .invalid(let raw, let reason):
            DesktopIntelligentUIInvalidCard(raw: raw, reason: reason)
        }
    }
}

/// Shared bounded parse cache so rows remounted during scrolling hit in O(1) without re-parsing.
@MainActor
private enum DesktopMarkdownSharedParseCache {
    private struct Key: Hashable {
        let text: String
        let streaming: Bool
    }

    private static var entries: [Key: [DesktopMarkdownBlock]] = [:]
    private static var order: [Key] = []
    private static let limit = 96

    static func blocks(for text: String, streaming: Bool) -> [DesktopMarkdownBlock] {
        guard !streaming, text.utf8.count <= 65_536 else {
            return DesktopMarkdownParser.parse(text, streaming: streaming)
        }
        let key = Key(text: text, streaming: false)
        if let hit = entries[key] { return hit }
        let parsed = DesktopMarkdownParser.parse(text, streaming: false)
        if order.count >= limit, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        order.append(key)
        entries[key] = parsed
        return parsed
    }
}

/// Holds the last parse so unchanged text is not re-parsed; reference type so reads don't invalidate the view.
@MainActor
private final class DesktopMarkdownCache {
    private var text: String?
    private var streaming: Bool?
    private var value: [DesktopMarkdownBlock] = []
    private var taskText: String?
    private var taskStreaming: Bool?
    private var taskEnabled: Bool?
    private var cachedTaskSegments: [IOSIntelligentUISegment] = []
    private var previewScanner = IOSIntelligentUIStreamingPreviewScanner()
    private var previewText: String?
    private var widgetDetector = IOSGenerativeWidgetPayloadDetector()
    private var widgetText: String?
    private var widgetStreaming: Bool?
    private var widgetEnabled: Bool?
    private var cachedWidgetSegments: [IOSGenerativeWidgetSegment] = []

    func blocks(for text: String, streaming: Bool = false) -> [DesktopMarkdownBlock] {
        if text != self.text || streaming != self.streaming {
            value = DesktopMarkdownSharedParseCache.blocks(for: text, streaming: streaming)
            self.text = text
            self.streaming = streaming
        }
        return value
    }

    func widgetSegments(for text: String, streaming: Bool, enabled: Bool) -> [IOSGenerativeWidgetSegment] {
        guard enabled else {
            if !cachedWidgetSegments.isEmpty { cachedWidgetSegments = [] }
            widgetText = nil
            widgetStreaming = nil
            widgetEnabled = false
            return []
        }
        if text != widgetText || streaming != widgetStreaming || enabled != widgetEnabled {
            if streaming {
                widgetDetector.update(with: text)
            } else {
                widgetDetector.reconcileFinalText(text)
            }
            if widgetDetector.mayContainPayload {
                let parsed = IOSGenerativeWidgetParser.parse(text, streaming: streaming)
                let hasWidget = parsed.contains { segment in
                    switch segment {
                    case .widget, .loading: return true
                    case .text: return false
                    }
                }
                cachedWidgetSegments = hasWidget ? parsed : []
            } else {
                cachedWidgetSegments = []
            }
            widgetText = text
            widgetStreaming = streaming
            widgetEnabled = enabled
        }
        return cachedWidgetSegments
    }

    func taskSegments(for text: String, streaming: Bool, enabled: Bool) -> [IOSIntelligentUISegment] {
        guard enabled, IOSIntelligentUIPayloadDetector.mayContainTaskUI(in: text) else {
            if !cachedTaskSegments.isEmpty { cachedTaskSegments = [] }
            previewScanner.reset()
            previewText = nil
            return []
        }
        if text != taskText || streaming != taskStreaming || enabled != taskEnabled {
            let parsed = IOSIntelligentUIProtocol.parse(text, isStreaming: streaming)
            let hasTaskSegment = parsed.contains { segment in
                if case .text = segment { return false }
                return true
            }
            cachedTaskSegments = hasTaskSegment ? parsed : []
            taskText = text
            taskStreaming = streaming
            taskEnabled = enabled
            if !streaming {
                previewScanner.reset()
                previewText = nil
            }
        }
        return cachedTaskSegments
    }

    func streamingPreview(for text: String) -> IOSIntelligentUIStreamingPreview? {
        if previewText != text {
            if let previous = previewText, text.hasPrefix(previous) {
                previewScanner.update(with: text)
            } else {
                previewScanner.reconcile(text)
            }
            previewText = text
        }
        return previewScanner.preview
    }
}

/// Groups contiguous prose-like Markdown blocks (paragraphs, headings, lists without inline math formulas)
/// into a single native selectable rich-text run so macOS users can drag-select freely across paragraphs and lists.
enum DesktopMarkdownRenderGroup: Equatable {
    case selectableProse([DesktopMarkdownBlock])
    case single(DesktopMarkdownBlock)

    static func isMergeableProse(_ block: DesktopMarkdownBlock) -> Bool {
        switch block {
        case .paragraph(let text):
            return !DesktopMathTokenizer.containsInlineFormula(text)
        case .heading(let text, _):
            return !DesktopMathTokenizer.containsInlineFormula(text)
        case .list(let items):
            return !items.contains { DesktopMathTokenizer.containsInlineFormula($0.text) }
        default:
            return false
        }
    }

    static func group(_ blocks: [DesktopMarkdownBlock]) -> [DesktopMarkdownRenderGroup] {
        var groups: [DesktopMarkdownRenderGroup] = []
        var pendingProse: [DesktopMarkdownBlock] = []
        func flushProse() {
            guard !pendingProse.isEmpty else { return }
            groups.append(.selectableProse(pendingProse))
            pendingProse.removeAll(keepingCapacity: true)
        }
        for block in blocks {
            if isMergeableProse(block) {
                pendingProse.append(block)
            } else {
                flushProse()
                groups.append(.single(block))
            }
        }
        flushProse()
        return groups
    }
}

private struct DesktopMarkdownBlocks: View {
    let blocks: [DesktopMarkdownBlock]
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    var streaming = false
    var segmentedEntrance = false
    var maxWidth: CGFloat = 520
    var secondaryInk = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let groups = DesktopMarkdownRenderGroup.group(blocks)
        VStack(alignment: .leading, spacing: 20) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                let isTail = streaming && index == groups.count - 1
                switch group {
                case .selectableProse(let proseBlocks):
                    DesktopSelectableProseBlockView(
                        blocks: proseBlocks,
                        fontFamily: fontFamily,
                        fontSize: fontSize,
                        maxWidth: maxWidth,
                        secondaryInk: secondaryInk
                    )
                    .equatable()
                    .modifier(DesktopSegmentedBlockEntrance(enabled: segmentedEntrance))
                case .single(let block):
                    // Settled blocks compare equal and keep their rendering while the reply grows; only the tail changes.
                    DesktopMarkdownBlockView(
                        block: block,
                        fontFamily: fontFamily,
                        fontSize: fontSize,
                        tail: isTail,
                        maxWidth: maxWidth
                    )
                    .equatable()
                    .modifier(DesktopSegmentedBlockEntrance(enabled: segmentedEntrance))
                }
            }
        }
    }
}

private struct DesktopSelectableProseBlockView: View, Equatable {
    let blocks: [DesktopMarkdownBlock]
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    let maxWidth: CGFloat
    let secondaryInk: Bool
    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.blocks == rhs.blocks
            && lhs.fontFamily == rhs.fontFamily
            && lhs.fontSize == rhs.fontSize
            && lhs.maxWidth == rhs.maxWidth
            && lhs.secondaryInk == rhs.secondaryInk
    }

    var body: some View {
        DesktopSelectableRichTextView(
            blocks: blocks,
            fontFamily: fontFamily,
            fontSize: fontSize,
            maxWidth: maxWidth,
            isDark: scheme == .dark,
            secondaryInk: secondaryInk
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Read-only, non-scrolling NSTextView that forwards scroll wheel events to the enclosing SwiftUI ScrollView
/// so drag-selection spans freely across paragraphs, headings, and lists without interfering with scrolling.
private final class DesktopReadOnlyMarkdownTextView: NSTextView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let container = textContainer, abs(container.containerSize.width - newSize.width) > 0.5, newSize.width > 1 {
            container.containerSize = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
        }
    }
}

private struct DesktopSelectableRichTextView: NSViewRepresentable {
    let blocks: [DesktopMarkdownBlock]
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    let maxWidth: CGFloat
    let isDark: Bool
    let secondaryInk: Bool

    struct RenderKey: Equatable {
        let blocks: [DesktopMarkdownBlock]
        let fontFamily: DesktopMessageFontFamily
        let fontSize: Double
        let isDark: Bool
        let secondaryInk: Bool
    }

    final class Coordinator {
        var lastKey: RenderKey?
        var lastMeasuredWidth: CGFloat = 0
        var lastMeasuredHeight: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DesktopReadOnlyMarkdownTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: max(120, maxWidth), height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let textView = DesktopReadOnlyMarkdownTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.allowsUndo = false
        textView.usesFindBar = false
        textView.importsGraphics = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        return textView
    }

    func updateNSView(_ textView: DesktopReadOnlyMarkdownTextView, context: Context) {
        let key = RenderKey(
            blocks: blocks,
            fontFamily: fontFamily,
            fontSize: fontSize,
            isDark: isDark,
            secondaryInk: secondaryInk
        )
        let linkColor = DesktopMarkdownAttributedBuilder.accentColor(isDark: isDark)
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        guard context.coordinator.lastKey != key else { return }
        context.coordinator.lastKey = key
        context.coordinator.lastMeasuredWidth = 0

        let previousRange = textView.selectedRange()
        let hadSelection = previousRange.length > 0 && textView.window?.firstResponder === textView
        let attributed = DesktopMarkdownAttributedBuilder.build(
            blocks: blocks,
            fontFamily: fontFamily,
            fontSize: fontSize,
            isDark: isDark,
            secondaryInk: secondaryInk
        )
        textView.textStorage?.setAttributedString(attributed)
        if hadSelection {
            let maxLen = attributed.length
            let safeLoc = min(previousRange.location, maxLen)
            let safeLen = min(previousRange.length, max(0, maxLen - safeLoc))
            if safeLen > 0 {
                textView.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DesktopReadOnlyMarkdownTextView, context: Context) -> CGSize? {
        let proposedWidth = proposal.width ?? maxWidth
        let width = max(120, proposedWidth.isFinite ? proposedWidth : maxWidth)
        if abs(context.coordinator.lastMeasuredWidth - width) < 0.5, context.coordinator.lastMeasuredHeight > 0 {
            return CGSize(width: width, height: context.coordinator.lastMeasuredHeight)
        }
        guard let container = nsView.textContainer, let layoutManager = nsView.layoutManager else {
            return CGSize(width: width, height: ceil(fontSize * 1.5))
        }
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        let height = max(ceil(used.height) + 1, ceil(fontSize * 1.35))
        context.coordinator.lastMeasuredWidth = width
        context.coordinator.lastMeasuredHeight = height
        return CGSize(width: width, height: height)
    }
}

enum DesktopMarkdownAttributedBuilder {
    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    static func inkColor(isDark: Bool, secondary: Bool = false) -> NSColor {
        if secondary { return color(isDark ? 0xC6C2B8 : 0x45433D) }
        return color(isDark ? 0xF0EDE6 : 0x191815)
    }

    static func tertiaryColor(isDark: Bool) -> NSColor {
        color(isDark ? 0x9E998E : 0x68645C)
    }

    static func accentColor(isDark: Bool) -> NSColor {
        color(isDark ? 0xDAA972 : 0xA65E26)
    }

    static func inlineCodeBackground(isDark: Bool) -> NSColor {
        color(isDark ? 0x2A2722 : 0xEFECE3)
    }

    static func songtiFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let name: String = switch weight {
        case .semibold, .bold, .heavy, .black:
            "STSongti-SC-Bold"
        default:
            "STSongti-SC-Regular"
        }
        if let font = NSFont(name: name, size: size) {
            return font
        }
        if let fallback = NSFont(name: "Songti SC", size: size) {
            if weight.rawValue >= NSFont.Weight.medium.rawValue {
                return NSFontManager.shared.convert(fallback, toHaveTrait: .boldFontMask)
            }
            return fallback
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func build(
        blocks: [DesktopMarkdownBlock],
        fontFamily: DesktopMessageFontFamily,
        fontSize: Double,
        isDark: Bool,
        secondaryInk: Bool = false
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseInk = inkColor(isDark: isDark, secondary: secondaryInk)
        let tertiary = tertiaryColor(isDark: isDark)
        let accent = accentColor(isDark: isDark)
        let codeBg = inlineCodeBackground(isDark: isDark)

        for (blockIndex, block) in blocks.enumerated() {
            let hasMoreBlocks = blockIndex + 1 < blocks.count
            if blockIndex > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            switch block {
            case .paragraph(let text):
                let baseFont = fontFamily.nsFont(size: fontSize, weight: .regular)
                let lines = text.components(separatedBy: "\n")
                for (lineIndex, line) in lines.enumerated() {
                    if lineIndex > 0 {
                        result.append(NSAttributedString(string: "\n"))
                    }
                    let isLastLine = lineIndex + 1 == lines.count
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = CGFloat(fontSize * 0.5)
                    style.paragraphSpacing = (isLastLine && hasMoreBlocks) ? 14 : 0
                    appendInlineMarkdown(
                        line,
                        baseFont: baseFont,
                        baseColor: baseInk,
                        paragraphStyle: style,
                        accentColor: accent,
                        codeBackground: codeBg,
                        into: result
                    )
                }

            case .heading(let text, let level):
                let headingSize = CGFloat(fontSize + (level == 1 ? 8 : level == 2 ? 5 : 2))
                let weight: NSFont.Weight = level <= 2 ? .semibold : .medium
                let headingFont = songtiFont(size: headingSize, weight: weight)
                let style = NSMutableParagraphStyle()
                style.lineSpacing = CGFloat(fontSize * 0.3)
                style.paragraphSpacingBefore = blockIndex > 0 ? (level <= 2 ? 12 : 6) : 0
                style.paragraphSpacing = hasMoreBlocks ? 10 : 0
                appendInlineMarkdown(
                    text,
                    baseFont: headingFont,
                    baseColor: baseInk,
                    paragraphStyle: style,
                    accentColor: accent,
                    codeBackground: codeBg,
                    into: result
                )

            case .list(let items):
                let markerWidth = CGFloat(items.map { $0.marker.count }.max() ?? 1) * CGFloat(fontSize) * 0.6 + 12
                let bodyFont = fontFamily.nsFont(size: fontSize, weight: .regular)
                for (itemIndex, item) in items.enumerated() {
                    if itemIndex > 0 {
                        result.append(NSAttributedString(string: "\n"))
                    }
                    let isLastItem = itemIndex + 1 == items.count
                    let indentBase = CGFloat(item.level) * 18
                    let textIndent = indentBase + markerWidth
                    let displayMarker = (item.marker == "•" || item.marker == "-" || item.marker == "*") ? "·" : item.marker
                    let markerFont: NSFont = item.marker.first?.isNumber == true
                        ? songtiFont(size: CGFloat(fontSize), weight: .medium)
                        : NSFont.systemFont(ofSize: CGFloat(fontSize + 3), weight: .bold)
                    let itemLines = item.text.components(separatedBy: "\n")
                    for (lineIndex, line) in itemLines.enumerated() {
                        let isLastLine = lineIndex + 1 == itemLines.count
                        let lineStyle = NSMutableParagraphStyle()
                        lineStyle.lineSpacing = CGFloat(fontSize * 0.45)
                        lineStyle.firstLineHeadIndent = lineIndex == 0 ? indentBase : textIndent
                        lineStyle.headIndent = textIndent
                        lineStyle.tabStops = [NSTextTab(textAlignment: .left, location: textIndent)]
                        lineStyle.paragraphSpacing = isLastLine ? (isLastItem ? (hasMoreBlocks ? 14 : 0) : 7) : 0
                        if lineIndex == 0 {
                            result.append(NSAttributedString(
                                string: "\(displayMarker)\t",
                                attributes: [
                                    .font: markerFont,
                                    .foregroundColor: tertiary,
                                    .paragraphStyle: lineStyle
                                ]
                            ))
                        } else {
                            result.append(NSAttributedString(string: "\n"))
                        }
                        appendInlineMarkdown(
                            line,
                            baseFont: bodyFont,
                            baseColor: baseInk,
                            paragraphStyle: lineStyle,
                            accentColor: accent,
                            codeBackground: codeBg,
                            into: result
                        )
                    }
                }

            default:
                break
            }
        }
        return result
    }

    private static func appendInlineMarkdown(
        _ source: String,
        baseFont: NSFont,
        baseColor: NSColor,
        paragraphStyle: NSParagraphStyle,
        accentColor: NSColor,
        codeBackground: NSColor,
        into output: NSMutableAttributedString
    ) {
        let parsed = DesktopMarkdownInline.parse(source)
        let manager = NSFontManager.shared
        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            guard !chunk.isEmpty else { continue }
            var attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle
            ]
            var resolvedFont = baseFont
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    resolvedFont = NSFont.monospacedSystemFont(ofSize: max(10, baseFont.pointSize - 1), weight: .regular)
                    attrs[.backgroundColor] = codeBackground
                } else {
                    if intent.contains(.stronglyEmphasized) {
                        resolvedFont = manager.convert(resolvedFont, toHaveTrait: .boldFontMask)
                    }
                    if intent.contains(.emphasized) {
                        resolvedFont = manager.convert(resolvedFont, toHaveTrait: .italicFontMask)
                    }
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = accentColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            attrs[.font] = resolvedFont
            output.append(NSAttributedString(string: chunk, attributes: attrs))
        }
    }
}

private struct DesktopMarkdownBlockView: View, Equatable {
    let block: DesktopMarkdownBlock
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    let tail: Bool
    var maxWidth: CGFloat = 520

    var body: some View {
        switch block {
        case .paragraph(let text):
            DesktopMathTextView(source: text, fontSize: fontSize, streaming: tail)
                .textSelection(.enabled)
                .lineSpacing(fontSize * 0.5)
                .foregroundStyle(DesktopTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let text, let level):
            // Editorial headings: Songti serif, regardless of body font choice.
            DesktopMathTextView(source: text, fontSize: fontSize + (level == 1 ? 8 : level == 2 ? 5 : 2))
                .font(DesktopTheme.serif(size: fontSize + (level == 1 ? 8 : level == 2 ? 5 : 2), weight: level <= 2 ? .semibold : .medium))
                .foregroundStyle(DesktopTheme.ink)
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 12 : 6)
        case .code(let text, let language):
            DesktopCodeBlock(text: text, language: language, fontSize: fontSize, maxWidth: maxWidth, streaming: tail)
        case .math(let source):
            ScrollView(.horizontal) {
                DesktopMathBlock(source: source, fontSize: fontSize + 3)
                    .fixedSize()
                    .padding(.vertical, 4)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .table(let rows, let alignments):
            DesktopMarkdownTable(rows: rows, alignments: alignments, fontFamily: fontFamily, fontSize: fontSize, maxWidth: maxWidth)
        case .list(let items):
            DesktopMarkdownList(items: items, fontFamily: fontFamily, fontSize: fontSize, streaming: tail)
        case .quote(let blocks):
            DesktopMarkdownBlocks(blocks: blocks, fontFamily: .serif, fontSize: fontSize + 1, maxWidth: max(180, maxWidth - 24), secondaryInk: true)
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.leading, 18)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Rectangle().fill(DesktopTheme.accent.opacity(0.55)).frame(width: 1.5)
                }
        case .divider:
            HStack(spacing: 10) {
                Rectangle().fill(DesktopTheme.hairline).frame(height: 1)
                Text("·  ·  ·").font(DesktopTheme.serif(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
                Rectangle().fill(DesktopTheme.hairline).frame(height: 1)
            }
            .padding(.vertical, 8)
        case .images(let images):
            DesktopMessageImageGallery(
                images: images,
                maxWidth: maxWidth,
                alignment: .leading
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        case .video(let video):
            DesktopVideoCard(video: video, maxWidth: min(380, maxWidth))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .audio(let audio):
            DesktopAudioCard(audio: audio, maxWidth: min(360, maxWidth))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DesktopMarkdownList: View {
    let items: [DesktopMarkdownListItem]
    let fontFamily: DesktopMessageFontFamily
    let fontSize: Double
    var streaming = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let markerWidth = CGFloat(items.map { $0.marker.count }.max() ?? 1) * fontSize * 0.6 + 4
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { itemIndex, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(item.marker == "•" || item.marker == "-" || item.marker == "*" ? "·" : item.marker)
                        .font(item.marker.first?.isNumber == true ? DesktopTheme.serif(size: fontSize, weight: .medium) : .system(size: fontSize + 4, weight: .bold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .frame(width: markerWidth, alignment: .trailing)
                    DesktopMathTextView(source: item.text, fontSize: fontSize, streaming: streaming && itemIndex == items.count - 1)
                        .font(fontFamily.swiftUIFont(size: fontSize))
                        .textSelection(.enabled)
                        .lineSpacing(fontSize * 0.45)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.level) * 18)
            }
        }
    }
}

private final class DesktopCodeHighlightCache {
    private struct Key: Equatable {
        let source: String
        let language: String
        let fontSize: Double
        let dark: Bool
    }

    private var key: Key?
    private var highlighted: AttributedString?

    func value(text: String, language: String, fontSize: Double, dark: Bool, streaming: Bool) -> AttributedString {
        let next = Key(source: text, language: language, fontSize: fontSize, dark: dark)
        if key == next, let highlighted { return highlighted }
        let value = DesktopCodeHighlights.highlight(text, language: language, fontSize: fontSize, streaming: streaming)
        key = next
        highlighted = value
        return value
    }
}

private struct DesktopCodeBlock: View {
    let text: String
    let language: String
    let fontSize: Double
    var maxWidth: CGFloat = 680
    var streaming = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopCodePinning) private var pinning
    @Environment(\.desktopStreamingMarkdown) private var streamingMarkdown
    @State private var copied = false
    @State private var highlightCache = DesktopCodeHighlightCache()

    private var needsHorizontalScroll: Bool {
        let codeFontSize = max(10, fontSize - 2)
        let availableWidth = max(160, maxWidth - 32)
        // Conservative character width upper bound (handles CJK wide glyphs at ~1.05em) so wrapping is never clipped.
        var lineWidth: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                lineWidth = 0
                continue
            }
            lineWidth += scalar.value > 0x7F ? codeFontSize * 1.05 : codeFontSize * 0.68
            if lineWidth > availableWidth { return true }
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(language.isEmpty ? "代码" : language)
                    .font(.system(size: 11.5, design: .monospaced).weight(.medium))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                Spacer()
                if let pinning {
                    let pinned = pinning.isPinned(text)
                    Button { pinning.toggle(text, language) } label: {
                        Label(pinned ? "已固定" : "固定", systemImage: pinned ? "pin.fill" : "pin").font(.system(size: 11.5))
                            .padding(.horizontal, 8).frame(height: 24)
                    }
                    .buttonStyle(DesktopQuietButtonStyle())
                    .help(pinned ? "从产物架移除" : "固定到产物架")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .font(.system(size: 11.5))
                        .padding(.horizontal, 8).frame(height: 24)
                }
                .buttonStyle(DesktopQuietButtonStyle())
                .help("复制代码")
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 34)
            .overlay(alignment: .bottom) {
                Rectangle().fill(DesktopTheme.hairline).frame(height: 1)
            }
            let highlighted = highlightCache.value(text: text.isEmpty ? " " : text,
                language: language, fontSize: fontSize - 2, dark: scheme == .dark, streaming: streaming || streamingMarkdown)
            let codeText = Text(highlighted)
                .lineSpacing(3.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 14)
            if needsHorizontalScroll {
                ScrollView(.horizontal) {
                    codeText
                }
                .scrollIndicators(.automatic)
            } else {
                codeText
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .onChange(of: text) { copied = false }
    }
}

private struct DesktopMarkdownTable: View {
    let rows: [[String]]
    let alignments: [DesktopMarkdownColumnAlignment]
    var fontFamily: DesktopMessageFontFamily = .system
    var fontSize: Double = 15
    var maxWidth: CGFloat = 680
    var streaming = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let widths = columnWidths
        let totalWidth = widths.reduce(0, +)
        let columnCount = rows.map(\.count).max() ?? 0
        let rowCount = rows.count
        let tableContent = DesktopMarkdownTableLayout(widths: widths) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                ForEach(0..<columnCount, id: \.self) { column in
                    DesktopMathTextView(source: column < row.count ? row[column] : "", fontSize: fontSize - 1)
                        .font(fontFamily.swiftUIFont(size: fontSize - 1, weight: rowIndex == 0 ? .semibold : .regular))
                        .multilineTextAlignment(textAlignment(column))
                        .foregroundStyle(rowIndex == 0 ? DesktopTheme.inkSecondary : DesktopTheme.ink)
                        .frame(width: widths[column] - 32, alignment: alignment(column))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .frame(width: widths[column], alignment: alignment(column))
                        .frame(maxHeight: .infinity, alignment: alignment(column))
                        .background(rowIndex == 0 ? DesktopTheme.paperDeep.opacity(0.65) : DesktopTheme.card.opacity(0.6))
                        .overlay(alignment: .bottom) {
                            if rowIndex < rowCount - 1 {
                                Rectangle().fill(rowIndex == 0 ? DesktopTheme.hairlineStrong : DesktopTheme.hairline).frame(height: 1)
                            }
                        }
                }
            }
        }
        .textSelection(.enabled)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesktopTheme.hairlineStrong, lineWidth: 0.75)
        )

        Group {
            if totalWidth > maxWidth {
                ScrollView(.horizontal) {
                    tableContent
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                tableContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct ColumnWidthsKey: Hashable {
        let rows: [[String]]
        let fontFamily: DesktopMessageFontFamily
        let fontSize: Double
    }

    @MainActor private static var columnWidthsCache: [ColumnWidthsKey: [CGFloat]] = [:]
    @MainActor private static var columnWidthsOrder: [ColumnWidthsKey] = []

    private var columnWidths: [CGFloat] {
        let key = ColumnWidthsKey(rows: rows, fontFamily: fontFamily, fontSize: fontSize)
        if let cached = Self.columnWidthsCache[key] { return cached }
        let columnCount = rows.map(\.count).max() ?? 0
        let headerFont = tableFont(bold: true)
        let bodyFont = tableFont(bold: false)
        let widths: [CGFloat] = (0..<columnCount).map { column in
            var ideal: CGFloat = 0
            for (index, row) in rows.enumerated() {
                guard column < row.count else { continue }
                let raw = row[column]
                let text = raw.isEmpty ? "" : String(DesktopMarkdownInline.parse(raw).characters)
                let w = NSAttributedString(string: text, attributes: [.font: index == 0 ? headerFont : bodyFont]).size().width
                if w > ideal { ideal = w }
            }
            return min(280, max(116, ceil(ideal) + 40))
        }
        if Self.columnWidthsOrder.count >= 64, let evicted = Self.columnWidthsOrder.first {
            Self.columnWidthsOrder.removeFirst()
            Self.columnWidthsCache.removeValue(forKey: evicted)
        }
        Self.columnWidthsOrder.append(key)
        Self.columnWidthsCache[key] = widths
        return widths
    }

    private func tableFont(bold: Bool) -> NSFont {
        let size = fontSize - 1
        let weight: NSFont.Weight = bold ? .semibold : .regular
        switch fontFamily {
        case .system: return .systemFont(ofSize: size, weight: weight)
        case .mono: return .monospacedSystemFont(ofSize: size, weight: weight)
        case .serif:
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            return font.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? font
        }
    }

    private func alignment(_ column: Int) -> Alignment {
        switch column < alignments.count ? alignments[column] : .leading {
        case .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        }
    }

    private func textAlignment(_ column: Int) -> TextAlignment {
        switch column < alignments.count ? alignments[column] : .leading {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

// Measure each finite-width cell before assigning its row's shared natural height.
private struct DesktopMarkdownTableLayout: Layout {
    let widths: [CGFloat]

    struct Cache {
        var rowHeights: [CGFloat]?
        var subviewCount = 0
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(rowHeights: nil, subviewCount: subviews.count)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.rowHeights = nil
        cache.subviewCount = subviews.count
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let heights = resolvedRowHeights(subviews, cache: &cache)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let heights = resolvedRowHeights(subviews, cache: &cache)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            var x = bounds.minX
            for column in widths.indices {
                let index = row * widths.count + column
                guard index < subviews.count else { continue }
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: widths[column], height: height))
                x += widths[column]
            }
            y += height
        }
    }

    private func resolvedRowHeights(_ subviews: Subviews, cache: inout Cache) -> [CGFloat] {
        if let cached = cache.rowHeights, cache.subviewCount == subviews.count {
            return cached
        }
        let heights = rowHeights(subviews)
        cache.rowHeights = heights
        cache.subviewCount = subviews.count
        return heights
    }

    private func rowHeights(_ subviews: Subviews) -> [CGFloat] {
        guard !widths.isEmpty else { return [] }
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + widths.count - 1) / widths.count)
        for index in subviews.indices {
            let row = index / widths.count
            heights[row] = max(heights[row], subviews[index].sizeThatFits(ProposedViewSize(width: widths[index % widths.count], height: nil)).height)
        }
        return heights
    }
}

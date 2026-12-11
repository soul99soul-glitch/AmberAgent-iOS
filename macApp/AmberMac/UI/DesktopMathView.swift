import AppKit
import iosMath
import SwiftUI

struct DesktopMathBlock: View {
    let source: String
    let fontSize: Double
    @State private var validityCache = DesktopMathBlockValidityCache()

    var body: some View {
        if !validityCache.isValid(source) {
            Text(verbatim: "$$\n" + source + "\n$$")
                .font(.system(size: fontSize - 2, design: .monospaced))
                .textSelection(.enabled)
                .help("此公式未能解析，保留原文。")
        } else {
            DesktopMathView(source: source, fontSize: fontSize)
        }
    }
}

struct DesktopMathView: NSViewRepresentable {
    let source: String
    let fontSize: Double
    @Environment(\.colorScheme) private var scheme

    final class Coordinator {
        var source: String?
        var fontSize: Double?
        var dark: Bool?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> MTMathUILabel { MTMathUILabel() }
    func updateNSView(_ view: MTMathUILabel, context: Context) {
        let dark = scheme == .dark
        guard context.coordinator.source != source || context.coordinator.fontSize != fontSize
            || context.coordinator.dark != dark else { return }
        context.coordinator.source = source
        context.coordinator.fontSize = fontSize
        context.coordinator.dark = dark
        view.fontSize = fontSize
        view.textColor = dark ? .white : .black
        view.labelMode = .display
        view.latex = source
        view.setAccessibilityLabel("公式：" + source)
        view.invalidateIntrinsicContentSize()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MTMathUILabel, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: ceil(size.width), height: ceil(size.height) + 1)
    }
}

private final class DesktopMathBlockValidityCache {
    private var source: String?
    private var valid = false

    @MainActor func isValid(_ source: String) -> Bool {
        if self.source == source { return valid }
        let parsed = MTMathUILabel()
        parsed.latex = source
        self.source = source
        valid = parsed.error == nil
        return valid
    }
}

@MainActor
private enum DesktopMathTextSharedCache {
    struct Key: Hashable {
        let source: String
        let fontSize: Double
        let dark: Bool
    }

    private static var entries: [Key: DesktopMathText.Rendered] = [:]
    private static var order: [Key] = []
    private static let limit = 256

    static func render(source: String, fontSize: Double, dark: Bool, streaming: Bool) -> DesktopMathText.Rendered {
        guard !streaming, source.utf8.count <= 8_192 else {
            return DesktopMathText.render(source, fontSize: fontSize, scheme: dark ? .dark : .light)
        }
        let key = Key(source: source, fontSize: fontSize, dark: dark)
        if let hit = entries[key] { return hit }
        let rendered = DesktopMathText.render(source, fontSize: fontSize, scheme: dark ? .dark : .light)
        if order.count >= limit, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        order.append(key)
        entries[key] = rendered
        return rendered
    }
}

private final class DesktopMathTextCache {
    private struct Key: Equatable {
        let source: String
        let fontSize: Double
        let dark: Bool
    }

    private var key: Key?
    private var value: DesktopMathText.Rendered?

    @MainActor
    func render(source: String, fontSize: Double, dark: Bool, streaming: Bool) -> DesktopMathText.Rendered {
        let next = Key(source: source, fontSize: fontSize, dark: dark)
        if key == next, let value { return value }
        let rendered = DesktopMathTextSharedCache.render(source: source, fontSize: fontSize, dark: dark, streaming: streaming)
        key = next
        value = rendered
        return rendered
    }
}

struct DesktopMathTextView: View {
    let source: String
    let fontSize: Double
    var streaming = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopStreamingMarkdown) private var streamingMarkdown
    @Environment(\.desktopSegmentedBlockEntrance) private var segmentedBlockEntrance
    @State private var cache = DesktopMathTextCache()

    var body: some View {
        let rendered = cache.render(source: source, fontSize: fontSize, dark: scheme == .dark, streaming: streaming || streamingMarkdown)
        rendered.text.modifier(
            DesktopStreamingTextModifier(
                text: source,
                active: streaming && !segmentedBlockEntrance,
                visibleCount: rendered.visibleCount
            )
        )
    }
}

@MainActor enum DesktopMathText {
    struct Rendered {
        let text: Text
        let visibleCount: Int
    }

    static func render(_ source: String, fontSize: Double, scheme: ColorScheme) -> Rendered {
        var result = Text("")
        var visibleCount = 0
        for segment in DesktopMathTokenizer.inline(source) {
            switch segment {
            case .text(let value):
                let parsed = DesktopMarkdownInline.parse(value)
                result = result + Text(parsed)
                visibleCount += parsed.characters.count { !$0.isNewline }
            case .formula(let value):
                visibleCount += 1
                let label = MTMathUILabel()
                label.fontSize = fontSize
                label.labelMode = .text
                label.textColor = scheme == .dark ? .white : .black
                label.latex = value
                let size = label.intrinsicContentSize
                guard label.error == nil, size.width > 0, size.height > 0 else { result = result + Text(verbatim: "$" + value + "$"); continue }
                label.frame = CGRect(origin: .zero, size: CGSize(width: ceil(size.width), height: ceil(size.height) + 1))
                label.layoutSubtreeIfNeeded()
                guard let bitmap = label.bitmapImageRepForCachingDisplay(in: label.bounds) else { result = result + Text(verbatim: value); continue }
                label.cacheDisplay(in: label.bounds, to: bitmap)
                let image = NSImage(size: label.bounds.size)
                image.addRepresentation(bitmap)
                result = result + Text(Image(nsImage: image)).baselineOffset(-CGFloat(label.displayList?.descent ?? 0))
            }
        }
        return Rendered(text: result, visibleCount: visibleCount)
    }
}

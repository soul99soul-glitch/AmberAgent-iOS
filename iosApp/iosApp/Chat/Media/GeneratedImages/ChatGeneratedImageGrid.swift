import os
import SwiftUI
import Shared
import SwiftStreamingMarkdown

struct ChatGeneratedImageGrid: View {
    let images: [UIMessagePart.Image]
    var toolCallID: String? = nil
    var toolInput: String?
    var onModify: (String, String, String) -> Void = { _, _, _ in }
    var allowsModify: Bool = true
    private let display: ChatGeneratedImageRequestDisplay

    init(
        images: [UIMessagePart.Image],
        toolCallID: String? = nil,
        toolInput: String? = nil,
        onModify: @escaping (String, String, String) -> Void = { _, _, _ in },
        allowsModify: Bool = true
    ) {
        self.images = images
        self.toolCallID = toolCallID
        self.toolInput = toolInput
        self.onModify = onModify
        self.allowsModify = allowsModify
        self.display = ChatGeneratedImageRequestDisplay(toolInput: toolInput)
    }

    var body: some View {
        Group {
            if images.count <= 1 {
                if let image = images.first {
                    singleCard {
                        ChatGeneratedImageTile(
                            urlString: image.url,
                            display: display,
                            onModify: onModify,
                            allowsModify: allowsModify,
                            toolCallID: toolCallID
                        )
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                            ChatGeneratedImageTile(
                                urlString: image.url,
                                display: display,
                                onModify: onModify,
                                allowsModify: allowsModify,
                                toolCallID: toolCallID
                            )
                                .frame(width: display.multiCardWidth)
                        }
                    }
                    .padding(.trailing, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func singleCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if let maxWidth = display.singleCardMaxWidth {
            content().frame(maxWidth: maxWidth, alignment: .leading)
        } else {
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ChatGeneratedImageLoadingPlaceholder: View {
    let toolInput: String
    let isAnimating: Bool
    let toolCallID: String
    private let display: ChatGeneratedImageRequestDisplay

    init(
        toolInput: String,
        isAnimating: Bool,
        toolCallID: String
    ) {
        self.toolInput = toolInput
        self.isAnimating = isAnimating
        self.toolCallID = toolCallID
        self.display = ChatGeneratedImageRequestDisplay(toolInput: toolInput)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            placeholder
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var placeholder: some View {
        if display.requestedCount > 1 {
            // Match ChatGeneratedImageGrid success layout (horizontal strip).
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(0..<display.requestedCount, id: \.self) { _ in
                        ChatGeneratedImageDotPlaceholder(
                            aspectRatio: display.aspectRatio,
                            isAnimating: isAnimating
                        )
                            .frame(width: display.multiCardWidth)
                            .chatIslandToolAnchorHighlight(
                                toolCallID: toolCallID,
                                cornerRadius: AmberTheme.radiusXLarge
                            )
                    }
                }
                .padding(.trailing, 16)
            }
        } else if let maxWidth = display.singleCardMaxWidth {
            ChatGeneratedImageDotPlaceholder(
                aspectRatio: display.aspectRatio,
                isAnimating: isAnimating
            )
                .frame(maxWidth: maxWidth, alignment: .leading)
                .chatIslandToolAnchorHighlight(
                    toolCallID: toolCallID,
                    cornerRadius: AmberTheme.radiusXLarge
                )
        } else {
            ChatGeneratedImageDotPlaceholder(
                aspectRatio: display.aspectRatio,
                isAnimating: isAnimating
            )
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatIslandToolAnchorHighlight(
                    toolCallID: toolCallID,
                    cornerRadius: AmberTheme.radiusXLarge
                )
        }
    }
}

struct ChatGeneratedImageFailureCard: View {
    let reason: String
    let toolCallID: String

    var body: some View {
        HStack {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.accentRed)
                    .frame(width: 18, height: 18)

                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.foreground2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(AmberTheme.accentRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(AmberTheme.accentRed.opacity(0.20), lineWidth: 0.5)
            }
            .chatIslandToolAnchorHighlight(toolCallID: toolCallID, cornerRadius: 10)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatGeneratedImageRequestDisplay: Equatable, Sendable {
    var aspectRatio: CGFloat
    var aspectRatioTitle: String
    var requestedCount: Int

    var singleCardMaxWidth: CGFloat? {
        aspectRatio < 1 ? 236 : nil
    }

    var multiCardWidth: CGFloat { 280 }

    private static let cache = OSAllocatedUnfairLock(initialState: [String: ChatGeneratedImageRequestDisplay]())

    init(toolInput: String?) {
        self = Self.parse(toolInput: toolInput)
    }

    private init(aspectRatio: CGFloat, aspectRatioTitle: String, requestedCount: Int) {
        self.aspectRatio = aspectRatio
        self.aspectRatioTitle = aspectRatioTitle
        self.requestedCount = requestedCount
    }

    static func parse(
        toolInput: String?,
        onJSONParse: (() -> Void)? = nil
    ) -> ChatGeneratedImageRequestDisplay {
        if let toolInput, toolInput.count <= 4096,
           let cached = cache.withLock({ $0[toolInput] }) {
            return cached
        }
        onJSONParse?()
        let object = Self.jsonObject(from: toolInput)
        let parsedAspect = IOSImageAspectRatio(toolValue: object?["aspect_ratio"] as? String)
        let parsed = ChatGeneratedImageRequestDisplay(
            aspectRatio: CGFloat(parsedAspect.renderedAspectRatio),
            aspectRatioTitle: parsedAspect.title,
            requestedCount: min(max(Self.intValue(object?["count"]) ?? 1, 1), 4)
        )
        if let toolInput, !toolInput.isEmpty, toolInput.count <= 4096 {
            cache.withLock { storage in
                if storage.count >= 64 {
                    storage.removeAll(keepingCapacity: true)
                }
                storage[toolInput] = parsed
            }
        }
        return parsed
    }

    static func clearCacheForTesting() {
        cache.withLock { $0.removeAll() }
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func jsonObject(from input: String?) -> [String: Any]? {
        guard let input else { return nil }
        guard let data = input.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

}

/// UIKit `CADisplayLink` + `CGContext` canvas for the animated diagonal-wave dot placeholder.
/// Runs entirely off the SwiftUI ViewGraph and pauses automatically when off-screen, occluded,
/// reduced-motion, or backgrounded.
@MainActor
final class ChatGeneratedImageDotCanvasView: AmberDisplayLinkCanvasView {
    static let period: TimeInterval = 2.2
    static let calmPhase: CGFloat = 0.28

    private var accentColor: UIColor = UIColor(AmberTheme.accent)
    private var mutedColor: UIColor = UIColor(AmberTheme.muted)
    private var isDark = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Match the original SwiftUI Canvas on 3x displays, including when paused.
        if window != nil, traitCollection.displayScale > 0 { contentScaleFactor = traitCollection.displayScale }
    }

    func configure(
        accentColor: UIColor,
        mutedColor: UIColor,
        paused: Bool,
        reduceMotion: Bool,
        dark: Bool
    ) {
        let colorChanged = self.accentColor != accentColor || self.mutedColor != mutedColor || isDark != dark
        let pausedChanged = isPaused != paused
        let motionChanged = isReduceMotion != reduceMotion

        self.accentColor = accentColor
        self.mutedColor = mutedColor
        self.isDark = dark
        self.isPaused = paused
        self.isReduceMotion = reduceMotion

        if pausedChanged || motionChanged {
            updateDisplayLinkRunning()
            setNeedsDisplay()
        } else if colorChanged {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0, bounds.height > 0 else { return }
        let phase: CGFloat
        if isPaused || isReduceMotion {
            phase = Self.calmPhase
        } else {
            let raw = Date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period
            phase = CGFloat(raw >= 0 ? raw : raw + 1)
        }
        let resolvedAccent = accentColor.resolvedColor(with: traitCollection)
        let resolvedMuted = mutedColor.resolvedColor(with: traitCollection)
        Self.drawDots(
            in: ctx,
            size: bounds.size,
            phase: phase,
            accentColor: resolvedAccent,
            mutedColor: resolvedMuted
        )
    }

    static func drawDots(
        in ctx: CGContext,
        size: CGSize,
        phase: CGFloat,
        accentColor: UIColor,
        mutedColor: UIColor
    ) {
        let padding: CGFloat = 20
        let spacing: CGFloat = 14
        let dotRadius: CGFloat = 1.6
        let drawingWidth = max(size.width - padding * 2, spacing)
        let drawingHeight = max(size.height - padding * 2, spacing)
        let columns = max(Int(drawingWidth / spacing), 1)
        let rows = max(Int(drawingHeight / spacing), 1)
        let xOffset = padding + (drawingWidth - CGFloat(columns - 1) * spacing) / 2
        let yOffset = padding + (drawingHeight - CGFloat(rows - 1) * spacing) / 2
        let diagonalRange = max(CGFloat(columns + rows), 1)

        // Dots on one diagonal share phase, radius and opacity.
        for diagonal in 0..<(columns + rows - 1) {
            let wavePhase = (phase + CGFloat(diagonal) / diagonalRange).truncatingRemainder(dividingBy: 1)
            let energy = max(0, 1 - abs(wavePhase - 0.5) * 2)
            let radius = dotRadius + 0.7 * energy
            let color: UIColor = energy > 0.64
                ? accentColor.withAlphaComponent(0.18 + 0.18 * energy)
                : mutedColor.withAlphaComponent(min(max(0.10 + 0.40 * energy, 0.08), 0.54))
            let path = CGMutablePath()
            for column in max(0, diagonal - rows + 1)...min(diagonal, columns - 1) {
                let row = diagonal - column
                let x = xOffset + CGFloat(column) * spacing
                let y = yOffset + CGFloat(row) * spacing
                path.addEllipse(in: CGRect(
                    x: x - radius,
                    y: y - radius,
                    width: radius * 2,
                    height: radius * 2
                ))
            }
            ctx.addPath(path)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }
    }
}

private struct ChatGeneratedImageDotCanvasRepresentable: UIViewRepresentable {
    let accentColor: Color
    let mutedColor: Color
    let isPaused: Bool
    let reduceMotion: Bool
    let isDark: Bool

    func makeUIView(context: Context) -> ChatGeneratedImageDotCanvasView {
        let view = ChatGeneratedImageDotCanvasView()
        view.configure(
            accentColor: UIColor(accentColor),
            mutedColor: UIColor(mutedColor),
            paused: isPaused,
            reduceMotion: reduceMotion,
            dark: isDark
        )
        return view
    }

    func updateUIView(_ view: ChatGeneratedImageDotCanvasView, context: Context) {
        view.configure(
            accentColor: UIColor(accentColor),
            mutedColor: UIColor(mutedColor),
            paused: isPaused,
            reduceMotion: reduceMotion,
            dark: isDark
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatGeneratedImageDotCanvasView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Shared animated dot surface used by image generation placeholders and MiniApp
/// streaming cards. Kept internal so chat surfaces can reuse the same motion language.
struct ChatGeneratedImageDotPlaceholder: View {
    let aspectRatio: CGFloat
    var cornerRadius: CGFloat = AmberTheme.radiusXLarge
    var showsChrome: Bool = true
    /// When false, freeze at a calm phase (no CADisplayLink ticks).
    var isAnimating: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.colorScheme) private var colorScheme
    @State private var isViewportVisible = true

    /// Viewport visibility gate backed by `ChatMediaViewport`:
    /// pauses immediately as soon as the placeholder scrolls outside the visible scroll viewport
    /// or enters `.retained`/`.distant`, while remaining active outside scroll containers.
    nonisolated static func isVisibleInViewport(
        size: CGSize,
        vertical: CGRect?,
        horizontal: CGRect?
    ) -> Bool? {
        guard let viewport = ChatMediaViewport.position(
            size: size,
            vertical: vertical,
            horizontal: horizontal
        ) else {
            return nil
        }
        guard viewport == .loading else { return false }
        let itemRect = CGRect(origin: .zero, size: size)
        if let vertical, !vertical.intersects(itemRect) { return false }
        if let horizontal, !horizontal.intersects(itemRect) { return false }
        return true
    }

    private var isPaused: Bool {
        reduceMotion || !isAnimating || scenePhase != .active || isUnderlyingSheetPresented || !isViewportVisible
    }

    var body: some View {
        ChatGeneratedImageDotCanvasRepresentable(
            accentColor: AmberTheme.accent,
            mutedColor: AmberTheme.muted,
            isPaused: isPaused,
            reduceMotion: reduceMotion,
            isDark: colorScheme == .dark
        )
        .modifier(ChatWidthDrivenAspectRatio(aspectRatio: aspectRatio))
        .onGeometryChange(for: Bool?.self) { proxy in
            Self.isVisibleInViewport(
                size: proxy.size,
                vertical: proxy.bounds(of: .scrollView(axis: .vertical)),
                horizontal: proxy.bounds(of: .scrollView(axis: .horizontal))
            )
        } action: { visible in
            if let visible, isViewportVisible != visible {
                isViewportVisible = visible
            }
        }
        .background(
            showsChrome ? AmberTheme.surface : Color.clear,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .overlay {
            if showsChrome {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 宽度驱动的宽高比:自定义 Layout 在同一布局 pass 内由宽度 proposal 直接推导
/// 高度(height = width / aspectRatio),首帧即正确,消除旧实现「fallback 220 →
/// onGeometryChange 回填宽度再修正」的一帧高度跳变(cell 新建/复用重进视口都会重演)。
/// UIHostingConfiguration self-sizing 的垂直 proposal 是 estimated cell 高度,不可信;
/// 宽度 proposal 始终正确,所以只信宽度。
struct ChatGeneratedImageAppearModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    func body(content: Content) -> some View {
        content
            .opacity(appeared ? 1 : 0)
            .scaleEffect(appeared ? 1 : 0.985)
            .onAppear {
                guard !appeared else { return }
                withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                    appeared = true
                }
            }
    }
}

struct ChatGeneratedImageActionLabel: View {
    let title: String
    let systemImage: String
    let foreground: Color
    let fill: Color
    var isWorking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            if isWorking {
                ProgressView()
                    .controlSize(.mini)
                    .tint(foreground)
            } else {
                Image(systemName: systemImage)
                    .contentTransition(.symbolEffect(.replace.downUp))
            }

            Text(title)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background(fill, in: Capsule())
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82), value: title)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82), value: systemImage)
    }
}


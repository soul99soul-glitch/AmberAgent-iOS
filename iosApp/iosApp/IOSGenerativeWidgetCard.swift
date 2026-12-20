import SwiftUI
import UIKit
import UniformTypeIdentifiers
@preconcurrency import WebKit
@preconcurrency import Shared

private let widgetMinHeight: CGFloat = 96
private let widgetMinPartialRenderChars = 16
private let widgetStreamUpdateDelay: TimeInterval = 0.016

@MainActor
struct IOSGenerativeWidgetCard: View {
    @Environment(\.chatMessageEditingAllowed) private var messageEditingAllowed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    let widget: IOSGenerativeWidget
    var isStreaming = false
    var generativeUiSetting: GenerativeUiSetting?
    var onAction: (String) -> Void = { _ in }

    @State private var sheet: IOSGenerativeWidgetSheetTarget?
    @State private var measuredHeight: CGFloat = widgetMinHeight
    @State private var previewVisible = false
    @State private var svgDocument: IOSGenerativeWidgetSVGDocument?
    @State private var isExportingSVG = false
    @State private var svgExportError: IOSGenerativeWidgetSVGExportError?
    @State private var fullHTMLRevealState = IOSUIGenerationRevealState()
    @State private var fullHTMLRevealPending = false

    private func expandedPresentation(fullScreen: Bool) -> Binding<IOSGenerativeWidgetSheetTarget?> {
        let isFullHTML = widget.renderer == IOSGuizangHtmlDeckValidator.renderer
        return Binding(
            get: { isFullHTML == fullScreen ? sheet : nil },
            set: { sheet = $0 }
        )
    }

    @ViewBuilder
    private func expandedView(_ target: IOSGenerativeWidgetSheetTarget) -> some View {
        switch target {
        case .widget(let widget, let html, let settings):
            IOSGenerativeWidgetExpandedSheet(widget: widget, html: html, settings: settings,
                                             generationRevealRequested: fullHTMLRevealPending,
                                             onGenerationRevealConsumed: { fullHTMLRevealPending = false })
        }
    }

    private var settings: IOSGenerativeWidgetSettings {
        IOSGenerativeWidgetSettings(generativeUiSetting)
    }

    private func canOpenExpanded(for sanitized: IOSSanitizedGenerativeWidget) -> Bool {
        sanitized.status == .ready &&
            (widget.complete || sanitized.html.count >= widgetMinPartialRenderChars)
    }

    var body: some View {
        let currentSettings = settings
        let currentSanitized = IOSGenerativeWidgetSanitizer.sanitize(widget.widgetCode, setting: currentSettings)
        let currentSVGExport = IOSGenerativeWidgetSVGExport.artifact(widget: widget, sanitized: currentSanitized)
        VStack(alignment: .leading, spacing: 8) {
            header(svgExport: currentSVGExport)
            content(sanitized: currentSanitized, settings: currentSettings)
            actionRow(sanitized: currentSanitized, settings: currentSettings)
            if !widget.complete, currentSanitized.status == .ready {
                Text("正在生成可视化...")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AmberTheme.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .sheet(item: expandedPresentation(fullScreen: false)) { target in
            expandedView(target)
        }
        // Live full_html pages (3D drag, swipe decks, canvas) own their touches; a
        // sheet would still rubber-band on downward drags, so present full screen.
        .fullScreenCover(item: expandedPresentation(fullScreen: true)) { target in
            expandedView(target)
        }
        .onAppear { updateFullHTMLReveal() }
        .onChange(of: isStreaming) { _, _ in updateFullHTMLReveal() }
        .onChange(of: widget.complete) { _, _ in
            Self.markRowDirtyIfScoped(layoutInvalidationID)
            updateFullHTMLReveal()
        }
        .fileExporter(
            isPresented: $isExportingSVG,
            document: svgDocument,
            contentType: IOSGenerativeWidgetSVGDocument.contentType,
            defaultFilename: svgDocument?.filename ?? "visualization.svg"
        ) { result in
            if case .failure(let error) = result {
                svgExportError = IOSGenerativeWidgetSVGExportError(message: error.localizedDescription)
            }
        }
        .alert(item: $svgExportError) { error in
            Alert(
                title: Text("无法导出 SVG"),
                message: Text(error.message),
                dismissButton: .default(Text("知道了"))
            )
        }
    }

    @discardableResult
    static func applyMeasuredHeightChange(
        current: inout CGFloat,
        next: CGFloat,
        layoutInvalidationID: String?
    ) -> Bool {
        guard abs(next - current) >= 0.5 else { return false }
        markRowDirtyIfScoped(layoutInvalidationID)
        current = next
        return true
    }

    static func markRowDirtyIfScoped(_ layoutInvalidationID: String?) {
        guard let layoutInvalidationID, !layoutInvalidationID.isEmpty else { return }
        ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
    }

    private func updateFullHTMLReveal() {
        guard widget.renderer == IOSGuizangHtmlDeckValidator.renderer else { return }
        if fullHTMLRevealState.update(isStreaming: isStreaming, complete: widget.complete) {
            fullHTMLRevealPending = true
        }
    }

    @ViewBuilder
    private func header(svgExport: IOSGenerativeWidgetSVGExportArtifact?) -> some View {
        if widget.title?.nilIfBlank != nil || svgExport != nil {
            HStack(alignment: .top, spacing: 8) {
                if let title = widget.title?.nilIfBlank {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(2)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 0)
                if let svgExport {
                    Button {
                        beginSVGExport(svgExport)
                    } label: {
                        Text("保存")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(AmberTheme.accentInk)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(AmberTheme.accent, in: Capsule())
                    }
                    .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.94, haptic: .lightImpact))
                    .contentShape(.interaction, Rectangle().inset(by: -8))
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                    .accessibilityLabel("保存 SVG 到文件")
                }
            }
        }
    }

    private func beginSVGExport(_ svgExport: IOSGenerativeWidgetSVGExportArtifact) {
        svgDocument = IOSGenerativeWidgetSVGDocument(svg: svgExport.svg, filename: svgExport.filename)
        isExportingSVG = true
    }

    @ViewBuilder
    private func content(
        sanitized: IOSSanitizedGenerativeWidget,
        settings: IOSGenerativeWidgetSettings
    ) -> some View {
        switch sanitized.status {
        case .ready:
            if widget.complete || sanitized.html.count >= widgetMinPartialRenderChars {
                let expandable = canOpenExpanded(for: sanitized)
                IOSSafeGenerativeWidgetWebView(
                    html: sanitized.html,
                    minHeight: widgetMinHeight,
                    maxHeight: CGFloat(settings.maxWidgetHeight),
                    interactive: false,
                    fillContainer: false,
                    height: Binding(
                        get: { measuredHeight },
                        set: { nextHeight in
                            Self.applyMeasuredHeightChange(
                                current: &measuredHeight,
                                next: nextHeight,
                                layoutInvalidationID: layoutInvalidationID
                            )
                        }
                    ),
                    isStreaming: isStreaming && widget.renderer != IOSGuizangHtmlDeckValidator.renderer,
                    complete: widget.complete,
                    reduceMotion: reduceMotion,
                    presentation: .inline(visible: previewVisible && sheet == nil,
                                          streaming: isStreaming && !widget.complete && sheet == nil),
                    onTap: {
                        guard expandable else { return }
                        sheet = .widget(widget, sanitized.html, settings)
                    }
                )
                .frame(height: measuredHeight)
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
                    return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
                } action: { previewVisible = $0 }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                IOSGenerativeWidgetLoadingView()
            }
        case .empty:
            Text("可视化为空，已忽略。")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .tooLarge:
            Text("可视化过大，已转为代码块。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(String(widget.widgetCode.prefix(4_000)))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        case .unsafe:
            Text("可视化包含不安全内容，已转为代码块。")
                .font(.caption)
                .foregroundStyle(AmberTheme.accentRed)
            Text(String(widget.widgetCode.prefix(4_000)))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func actionRow(
        sanitized: IOSSanitizedGenerativeWidget,
        settings: IOSGenerativeWidgetSettings
    ) -> some View {
        let isRich = widget.complete &&
            (widget.renderer == "vchart" ||
             widget.renderer == "slides" ||
             widget.renderer == IOSGuizangHtmlDeckValidator.renderer) &&
            widget.specJson != nil &&
            canOpenExpanded(for: sanitized)
        if isRich || (settings.enableActions && widget.complete && !widget.actions.isEmpty) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    actionButtons(isRich: isRich, stacked: false, sanitizedHTML: sanitized.html, settings: settings)
                }
                VStack(alignment: .leading, spacing: 6) {
                    actionButtons(isRich: isRich, stacked: true, sanitizedHTML: sanitized.html, settings: settings)
                }
            }
        }
    }

    @ViewBuilder
    private func actionButtons(
        isRich: Bool,
        stacked: Bool,
        sanitizedHTML: String,
        settings: IOSGenerativeWidgetSettings
    ) -> some View {
        if isRich {
            Button {
                sheet = .widget(widget, sanitizedHTML, settings)
            } label: {
                Label(richButtonTitle, systemImage: "play.circle")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: stacked ? .infinity : nil, minHeight: 44, alignment: .leading)
            .fixedSize(horizontal: !stacked, vertical: false)
        }
        ForEach(widget.actions.prefix(3)) { action in
            Button {
                onAction(action.toUserPrompt(widgetTitle: widget.title))
            } label: {
                Text(action.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: stacked ? .infinity : nil, minHeight: 44, alignment: .leading)
            .fixedSize(horizontal: !stacked, vertical: false)
            .disabled(!messageEditingAllowed)
        }
    }

    private var richButtonTitle: String {
        switch widget.renderer {
        case "slides":
            "打开演示"
        case IOSGuizangHtmlDeckValidator.renderer:
            "打开 Live 演示"
        default:
            "交互式图表"
        }
    }
}

struct IOSGenerativeWidgetSVGExportArtifact: Equatable {
    let svg: String
    let filename: String
}

enum IOSGenerativeWidgetSVGExport {
    static func artifact(
        widget: IOSGenerativeWidget,
        sanitized: IOSSanitizedGenerativeWidget
    ) -> IOSGenerativeWidgetSVGExportArtifact? {
        guard widget.complete,
              sanitized.status == .ready,
              widget.renderer != "slides",
              widget.renderer != IOSGuizangHtmlDeckValidator.renderer,
              let svg = extractSVG(from: sanitized.html) else {
            return nil
        }
        return IOSGenerativeWidgetSVGExportArtifact(svg: svg, filename: filename(for: widget.title))
    }

    private static let svgTagRegex = try! NSRegularExpression(pattern: #"</?svg\b[^>]*>"#, options: [.caseInsensitive])

    static func extractSVG(from source: String) -> String? {
        let matches = svgTagRegex.matches(in: source, range: NSRange(source.startIndex..., in: source))
        guard !matches.isEmpty else { return nil }
        var start: String.Index?
        var depth = 0
        for match in matches {
            guard let tag = Range(match.range, in: source) else { continue }
            let text = source[tag].trimmingCharacters(in: .whitespacesAndNewlines)
            let closing = text.hasPrefix("</")
            let selfClosing = text.hasSuffix("/>")
            if closing {
                if depth > 0 {
                    depth -= 1
                    if depth == 0, let start {
                        return declaringXlinkNamespaceIfNeeded(String(source[start..<tag.upperBound]))
                    }
                }
            } else {
                if start == nil { start = tag.lowerBound }
                if selfClosing, depth == 0, let start {
                    return declaringXlinkNamespaceIfNeeded(String(source[start..<tag.upperBound]))
                }
                if !selfClosing { depth += 1 }
            }
        }
        return nil
    }

    /// HTML 解析器容忍未声明的 xlink:href，但独立 .svg 是 XML——导出时补齐命名空间声明。
    private static func declaringXlinkNamespaceIfNeeded(_ svg: String) -> String {
        guard svg.contains("xlink:"), !svg.contains("xmlns:xlink"),
              let open = svg.range(of: "<svg") else { return svg }
        var svg = svg
        svg.insert(contentsOf: #" xmlns:xlink="http://www.w3.org/1999/xlink""#, at: open.upperBound)
        return svg
    }

    static func filename(for title: String?) -> String {
        let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleWithoutControls = rawTitle.components(separatedBy: .controlCharacters)
            .joined()
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let stem = titleWithoutControls.components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = stem.isEmpty ? "visualization" : stem
        return normalized.lowercased().hasSuffix(".svg") ? normalized : "\(normalized).svg"
    }
}

struct IOSGenerativeWidgetSVGDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "svg") ?? .xml
    static var readableContentTypes: [UTType] { [contentType] }
    static var writableContentTypes: [UTType] { [contentType] }

    let svg: String
    let filename: String

    init(svg: String, filename: String) {
        self.svg = svg
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        guard configuration.file.isRegularFile,
              let data = configuration.file.regularFileContents,
              let svg = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.svg = svg
        self.filename = "visualization.svg"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(svg.utf8))
    }
}

private struct IOSGenerativeWidgetSVGExportError: Identifiable {
    let id = UUID()
    let message: String
}

@MainActor
struct WidgetCodePreviewButton: View {
    let code: String

    @State private var preview: IOSWidgetCodePreview?

    var body: some View {
        Button {
            preview = IOSWidgetCodePreview(code: code)
        } label: {
            Label("预览", systemImage: "eye")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .sheet(item: $preview) { item in
            IOSWidgetCodePreviewSheet(code: item.code)
        }
    }
}

private struct IOSWidgetCodePreview: Identifiable {
    let id = UUID()
    let code: String
}

private enum IOSGenerativeWidgetSheetTarget: Identifiable {
    case widget(IOSGenerativeWidget, String, IOSGenerativeWidgetSettings)

    var id: String {
        switch self {
        case .widget(let widget, _, _):
            "widget-\(widget.id)"
        }
    }
}

/// 卡片外入口（产物架）打开生成式 UI：与卡片内「打开」按钮同一判定和视图；full_html 需全屏呈现。
struct IOSGenerativeWidgetExpandedTarget: Identifiable {
    let widget: IOSGenerativeWidget
    let html: String
    let settings: IOSGenerativeWidgetSettings
    var id: String { widget.id }

    var prefersFullScreen: Bool { widget.renderer == IOSGuizangHtmlDeckValidator.renderer }

    /// 净化未就绪或富渲染缺 spec 时返回 nil，避免打开空白页。
    init?(widget: IOSGenerativeWidget, settings: IOSGenerativeWidgetSettings) {
        guard settings.enabled else { return nil }
        let sanitized = IOSGenerativeWidgetSanitizer.sanitize(widget.widgetCode, setting: settings)
        let needsSpec = ["vchart", "slides", IOSGuizangHtmlDeckValidator.renderer].contains(widget.renderer)
        guard widget.complete, sanitized.status == .ready, !needsSpec || widget.specJson != nil else { return nil }
        self.widget = widget
        self.html = sanitized.html
        self.settings = settings
    }

    @MainActor
    var view: some View {
        IOSGenerativeWidgetExpandedSheet(widget: widget, html: html, settings: settings)
    }
}

@MainActor
private struct IOSGenerativeWidgetExpandedSheet: View {
    let widget: IOSGenerativeWidget
    let html: String
    let settings: IOSGenerativeWidgetSettings
    var generationRevealRequested = false
    var onGenerationRevealConsumed: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredHeight: CGFloat = 520

    var body: some View {
        NavigationStack {
            Group {
                if widget.renderer == IOSGuizangHtmlDeckValidator.renderer, let specJson = widget.specJson {
                    IOSFullHTMLDeckWebView(specJson: specJson,
                                           generationRevealRequested: generationRevealRequested,
                                           reduceMotion: reduceMotion,
                                           onGenerationRevealConsumed: onGenerationRevealConsumed)
                } else if shouldUseRichSandbox, let specJson = widget.specJson {
                    IOSRichSandboxWebView(
                        renderer: widget.renderer,
                        specJson: specJson,
                        maxHeight: CGFloat(max(settings.maxWidgetHeight, 520)),
                        fillContainer: widget.renderer == "slides"
                    )
                } else {
                    IOSSafeGenerativeWidgetWebView(
                        html: html,
                        minHeight: 240,
                        maxHeight: 1_600,
                        interactive: true,
                        fillContainer: true,
                        height: $measuredHeight,
                        presentation: .expanded
                    )
                }
            }
            .background(AmberTheme.background)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(widget.title?.nilIfBlank ?? "可视化卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var shouldUseRichSandbox: Bool {
        switch widget.renderer {
        case "slides":
            return true
        case "vchart":
            return settings.enableInteractiveCharts
        default:
            return false
        }
    }
}

@MainActor
private struct IOSWidgetCodePreviewSheet: View {
    let code: String

    @Environment(\.dismiss) private var dismiss
    @State private var measuredHeight: CGFloat = 520

    var body: some View {
        let currentSanitized = IOSGenerativeWidgetSanitizer.sanitize(code)
        NavigationStack {
            Group {
                if currentSanitized.status == .ready {
                    IOSSafeGenerativeWidgetWebView(
                        html: currentSanitized.html,
                        minHeight: 240,
                        maxHeight: 1_600,
                        interactive: true,
                        fillContainer: true,
                        height: $measuredHeight
                    )
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundStyle(AmberTheme.accentRed)
                        Text(previewErrorText(for: currentSanitized.status))
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                }
            }
            .background(AmberTheme.background)
            .navigationTitle("代码预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func previewErrorText(for status: IOSGenerativeWidgetSanitizeStatus) -> String {
        switch status {
        case .ready:
            ""
        case .empty:
            "预览内容为空。"
        case .tooLarge:
            "预览内容过大。"
        case .unsafe:
            "预览内容包含不安全片段。"
        }
    }
}

@MainActor
struct IOSGenerativeWidgetLoadingView: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("正在生成可视化...")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

@MainActor
private struct IOSSafeGenerativeWidgetWebView: IOSWidgetWebContent {
    let html: String
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let interactive: Bool
    let fillContainer: Bool
    @Binding var height: CGFloat
    var isStreaming = false
    var complete = true
    var reduceMotion = false
    var presentation: IOSWidgetWebPresentation = .unmanaged
    var onTap: (() -> Void)?
    var snapshotHTML: String? { html }
    var snapshotHeight: CGFloat? { height }
    func openPreview() { onTap?() }
    func isRevealing(_ coordinator: Coordinator) -> Bool { coordinator.isRevealing }

    func makeCoordinator(onRender: @escaping () -> Void) -> Coordinator {
        Coordinator(
            minHeight: minHeight,
            maxHeight: maxHeight,
            onResize: { nextHeight in
                let clamped = min(max(nextHeight, minHeight), maxHeight)
                if abs(clamped - height) >= 1.5 {
                    height = clamped
                }
            },
            onTap: onTap, onRender: onRender
        )
    }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let userContent = WKUserContentController()
        IOSUIGenerationMotion.install(in: userContent)
        userContent.add(coordinator, name: "amberWidget")
        config.userContentController = userContent

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = interactive || fillContainer
        webView.scrollView.bounces = interactive || fillContainer
        webView.navigationDelegate = coordinator
        coordinator.attach(webView: webView)
        webView.loadHTMLString(receiverHTML(interactive: interactive, fillContainer: fillContainer), baseURL: URL(string: "https://amberagent.widget.local/"))
        return webView
    }

    func updateWebView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.minHeight = minHeight
        coordinator.maxHeight = maxHeight
        coordinator.onTap = onTap
        coordinator.push(html: stableStreamingHTML(html) ?? html,
                         isStreaming: isStreaming, complete: complete, reduceMotion: reduceMotion)
    }

    static func dismantleWebView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "amberWidget")
        webView.navigationDelegate = nil
        webView.stopLoading()
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var minHeight: CGFloat
        var maxHeight: CGFloat
        var onResize: (CGFloat) -> Void
        var onTap: (() -> Void)?
        let onRender: () -> Void
        private weak var webView: WKWebView?
        private var latestHTML: String = ""
        private var revision = 0
        var isRevealing: Bool { revealInFlight || (pendingReveal && pendingPush != nil) }
        private var pendingPush: DispatchWorkItem?
        private var revealState = IOSUIGenerationRevealState()
        private var pendingReveal = false
        private var revealInFlight = false
        private var reduceMotion = false
        private var documentReady = false

        init(minHeight: CGFloat, maxHeight: CGFloat, onResize: @escaping (CGFloat) -> Void, onTap: (() -> Void)?, onRender: @escaping () -> Void) {
            self.minHeight = minHeight
            self.maxHeight = maxHeight
            self.onResize = onResize
            self.onTap = onTap
            self.onRender = onRender
        }

        func attach(webView: WKWebView) {
            self.webView = webView
        }

        func close() {
            pendingPush?.cancel()
            pendingPush = nil
            if let webView { IOSUIGenerationMotion.cancel(in: webView) }
            webView = nil
        }

        func push(html: String, isStreaming: Bool, complete: Bool, reduceMotion: Bool) {
            let reveal = revealState.update(isStreaming: isStreaming, complete: complete)
            pendingReveal = pendingReveal || reveal
            if reduceMotion, let webView { IOSUIGenerationMotion.cancel(in: webView) }
            self.reduceMotion = reduceMotion
            guard html != latestHTML || reveal else { return }
            latestHTML = html
            revision += 1
            pendingPush?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.flushLatestHTML()
            }
            pendingPush = work
            DispatchQueue.main.asyncAfter(deadline: .now() + widgetStreamUpdateDelay, execute: work)
        }

        private func flushLatestHTML() {
            pendingPush = nil
            guard documentReady, let webView, !latestHTML.isEmpty else { return }
            webView.evaluateJavaScript(
                "window.__amberWidgetSetHtml && window.__amberWidgetSetHtml(\(jsStringLiteral(latestHTML)), \(revision));"
            )
            if pendingReveal, !revealInFlight {
                revealInFlight = true
                IOSUIGenerationMotion.play(in: webView, selector: "#root", reduceMotion: reduceMotion) { [weak self, weak webView] consumed in
                    guard let self, let webView, self.webView === webView else { return }
                    if consumed { pendingReveal = false }
                    // The play callback fires when the animation starts. Keep its live
                    // surface until the overlay has actually left the document.
                    webView.callAsyncJavaScript("await window.__amberGenerationSettled?.();",
                                                arguments: [:], in: nil, in: .page) { [weak self] _ in
                        self?.revealInFlight = false
                        IOSWidgetPreviewPool.shared.reconcile()
                    }
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let webView, message.webView === webView, let body = message.body as? [String: Any],
                  let type = body["type"] as? String else {
                return
            }
            switch type {
            case "resize":
                if (body["revision"] as? NSNumber)?.intValue == revision,
                   let number = body["height"] as? NSNumber {
                    onResize(CGFloat(number.doubleValue))
                    onRender()
                }
            case "tap":
                onTap?()
            case "openUrl":
                if let raw = body["url"] as? String, let url = URL(string: raw), isSafeExternalURL(url) {
                    UIApplication.shared.open(url)
                }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            documentReady = true
            pendingPush?.cancel()
            flushLatestHTML()
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "about" || scheme == "data" || scheme == "blob" || url.host == "amberagent.widget.local" {
                decisionHandler(.allow)
                return
            }
            if isSafeExternalURL(url) {
                UIApplication.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}

@MainActor
private struct IOSRichSandboxWebView: IOSWidgetWebContent {
    let renderer: String
    let specJson: String
    let maxHeight: CGFloat
    var fillContainer: Bool = false

    @State private var height: CGFloat = 520

    func makeCoordinator(onRender: @escaping () -> Void) -> Coordinator {
        Coordinator(renderer: renderer, specJson: specJson, maxHeight: maxHeight)
    }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let userContent = WKUserContentController()
        userContent.add(coordinator, name: "amberWidget")
        config.userContentController = userContent
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = coordinator
        webView.scrollView.bounces = renderer != "slides"
        webView.scrollView.isScrollEnabled = renderer != "slides"
        coordinator.attach(webView: webView)
        coordinator.loadSandbox(in: webView)
        return webView
    }

    func updateWebView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.specJson = specJson
        coordinator.render(in: webView)
    }

    static func dismantleWebView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "amberWidget")
        webView.navigationDelegate = nil
        webView.stopLoading()
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let renderer: String
        var specJson: String
        let maxHeight: CGFloat
        private weak var webView: WKWebView?
        private var lastRenderedSpecJson: String?

        init(renderer: String, specJson: String, maxHeight: CGFloat) {
            self.renderer = renderer
            self.specJson = specJson
            self.maxHeight = maxHeight
        }

        func attach(webView: WKWebView) {
            self.webView = webView
        }

        func close() {
            webView = nil
        }

        func loadSandbox(in webView: WKWebView) {
            guard let html = sandboxHTML() else {
                webView.loadHTMLString(errorPage("缺少本地渲染沙箱。"), baseURL: nil)
                return
            }
            let baseURL = Bundle.main.resourceURL
            webView.loadHTMLString(html, baseURL: baseURL)
        }

        func render(in webView: WKWebView? = nil, force: Bool = false) {
            guard force || lastRenderedSpecJson != specJson,
                  validate().valid else { return }
            let target = webView ?? self.webView
            guard let target else { return }
            let fn = renderer == "slides" ? "__renderSlides" : "__renderChart"
            let safeJson = specJson.toScriptSafeJsonString()
            target.evaluateJavaScript("""
            window.__setAmberFontCss && window.__setAmberFontCss("");
            window.\(fn) && window.\(fn)(\(jsStringLiteral(safeJson)));
            """)
            lastRenderedSpecJson = specJson
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            // Rich sandbox height is mostly fixed by the sheet; keep the bridge only
            // for sandbox compatibility with Android assets.
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            render(in: webView, force: true)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["about", "data", "blob", "file"].contains(scheme) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }

        private func validate() -> IOSVChartSpecValidator.ValidationResult {
            if renderer == "slides" {
                return IOSVChartSpecValidator.validateSlidesSpec(specJson)
            }
            return IOSVChartSpecValidator.validateChartSpec(specJson)
        }

        private func sandboxHTML() -> String? {
            IOSGenerativeSandboxHTMLCache.shared.sandboxHTML(for: renderer)
        }
    }
}

final class IOSGenerativeSandboxHTMLCache: @unchecked Sendable {
    static let shared = IOSGenerativeSandboxHTMLCache()

    typealias ResourceLoader = (_ name: String, _ ext: String, _ subdirectory: String) -> String?

    private let lock = NSLock()
    private let loader: ResourceLoader
    private var cachedVChartJS: String?
    private var cachedSandboxHTML: [String: String] = [:]

    init(loader: @escaping ResourceLoader = IOSGenerativeSandboxHTMLCache.defaultResourceLoader) {
        self.loader = loader
    }

    func clearMemoryCache() {
        lock.withLock {
            cachedVChartJS = nil
            cachedSandboxHTML.removeAll(keepingCapacity: false)
        }
    }

    func sandboxHTML(for renderer: String) -> String? {
        let isSlides = renderer == "slides"
        let inlinesVChartJS = renderer == "vchart"
        let cacheKey = isSlides ? "slides" : (inlinesVChartJS ? "vchart" : "vchart-raw")

        lock.lock()
        if let cached = cachedSandboxHTML[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let fileName = isSlides ? "slides-sandbox" : "vchart-sandbox"
        guard var html = loader(fileName, "html", "generative-libs") else {
            return nil
        }

        var didInlineVChartJS = false
        if inlinesVChartJS, let js = loadVChartJS() {
            html = html.replacingOccurrences(
                of: #"<script src="./vchart.min.js"></script>"#,
                with: "<script>\n\(js)\n</script>"
            )
            didInlineVChartJS = true
        }
        html = html
            .replacingOccurrences(
                of: "https://amberagent.local/builtin-fonts/PlayfairDisplay-Regular.ttf",
                with: "PlayfairDisplay-Regular.ttf"
            )
            .replacingOccurrences(
                of: "https://amberagent.local/builtin-fonts/Inter-Regular.ttf",
                with: "Inter-Regular.ttf"
            )

        if !inlinesVChartJS || didInlineVChartJS {
            lock.lock()
            if let existing = cachedSandboxHTML[cacheKey] {
                lock.unlock()
                return existing
            }
            cachedSandboxHTML[cacheKey] = html
            lock.unlock()
        }
        return html
    }

    private func loadVChartJS() -> String? {
        lock.lock()
        if let cached = cachedVChartJS {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let js = loader("vchart.min", "js", "generative-libs") else {
            return nil
        }

        lock.lock()
        if let existing = cachedVChartJS {
            lock.unlock()
            return existing
        }
        cachedVChartJS = js
        lock.unlock()
        return js
    }

    private static func defaultResourceLoader(name: String, ext: String, subdirectory: String) -> String? {
        guard let url = bundleResourceURL(name, extension: ext, subdirectory: subdirectory) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

@MainActor
private struct IOSFullHTMLDeckWebView: IOSWidgetWebContent {
    let specJson: String
    let generationRevealRequested: Bool
    let reduceMotion: Bool
    let onGenerationRevealConsumed: () -> Void

    func makeCoordinator(onRender: @escaping () -> Void) -> Coordinator {
        Coordinator(specJson: specJson, onGenerationRevealConsumed: onGenerationRevealConsumed)
    }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.setURLSchemeHandler(IOSFullHTMLRuntimeSchemeHandler(), forURLScheme: "amber-full-html")
        config.setURLSchemeHandler(
            IOSFullHTMLRemoteResourceSchemeHandler(),
            forURLScheme: IOSGuizangHtmlDeckValidator.remoteResourceScheme
        )
        IOSUIGenerationMotion.install(in: config.userContentController)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.scrollView.bounces = false
        coordinator.attach(webView: webView)
        coordinator.load(in: webView)
        return webView
    }

    func updateWebView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.specJson = specJson
        coordinator.generationRevealRequested = generationRevealRequested
        coordinator.reduceMotion = reduceMotion
        if reduceMotion { IOSUIGenerationMotion.cancel(in: webView) }
        coordinator.playGenerationRevealIfNeeded(in: webView)
    }

    static func dismantleWebView(_ webView: WKWebView, coordinator: Coordinator) {
        IOSUIGenerationMotion.cancel(in: webView)
        webView.navigationDelegate = nil
        webView.stopLoading()
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var specJson: String
        var generationRevealRequested = false
        var reduceMotion = false
        private let onGenerationRevealConsumed: () -> Void
        private var documentReady = false
        private var revealInFlight = false
        private var didPlayGenerationReveal = false
        private weak var webView: WKWebView?

        init(specJson: String, onGenerationRevealConsumed: @escaping () -> Void) {
            self.specJson = specJson
            self.onGenerationRevealConsumed = onGenerationRevealConsumed
        }

        func attach(webView: WKWebView) {
            self.webView = webView
        }

        func close() {
            webView = nil
        }

        func load(in webView: WKWebView) {
            guard let deck = IOSGuizangHtmlDeckValidator.normalizeSpecJson(specJson) else {
                webView.loadHTMLString(errorPage("全功能 HTML 数据格式不正确。"), baseURL: nil)
                return
            }
            let validation = IOSGuizangHtmlDeckValidator.validateDeck(deck)
            guard validation.valid else {
                webView.loadHTMLString(errorPage("全功能 HTML 校验失败：\(validation.reason ?? "")"), baseURL: nil)
                return
            }
            let html = IOSGuizangHtmlDeckValidator.prepareRuntimeHtml(deck)
            webView.loadHTMLString(html, baseURL: URL(string: "amber-full-html://deck/"))
        }

        func playGenerationRevealIfNeeded(in webView: WKWebView) {
            guard documentReady, generationRevealRequested, !revealInFlight, !didPlayGenerationReveal else { return }
            revealInFlight = true
            IOSUIGenerationMotion.play(in: webView, selector: "[data-amber-reveal], main, #app", reduceMotion: reduceMotion) { [weak self] consumed in
                guard let self, self.webView != nil else { return }
                revealInFlight = false
                if consumed {
                    didPlayGenerationReveal = true
                    onGenerationRevealConsumed()
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            documentReady = webView.url?.scheme == "amber-full-html"
            playGenerationRevealIfNeeded(in: webView)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["about", "data", "blob", "amber-full-html", IOSGuizangHtmlDeckValidator.remoteResourceScheme].contains(scheme) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }
    }
}

private final class IOSFullHTMLRuntimeSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let asset = IOSGuizangHtmlDeckValidator.runtimeAssetForURL(url.absoluteString),
              let resourceURL = bundleResourceURL(
                asset.resourceName,
                extension: "js",
                subdirectory: "generative-libs/guizang"
              ),
              let data = try? Data(contentsOf: resourceURL) else {
            let response = URLResponse(url: urlSchemeTask.request.url ?? URL(string: "amber-full-html://runtime/missing")!, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: "utf-8")
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didFinish()
            return
        }
        let response = URLResponse(url: url, mimeType: "application/javascript", expectedContentLength: data.count, textEncodingName: "utf-8")
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private final class IOSFullHTMLRemoteResourceSchemeHandler: NSObject, WKURLSchemeHandler {
    private let taskRegistry = IOSFullHTMLRemoteResourceTaskRegistry()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url,
              let resource = IOSGuizangHtmlDeckValidator.remoteResourceOriginalURL(from: requestURL),
              IOSGuizangHtmlDeckValidator.isAllowedRemoteResource(kind: resource.kind, url: resource.originalURL),
              let remoteURL = URL(string: resource.originalURL) else {
            respondEmpty(to: urlSchemeTask)
            return
        }

        var request = URLRequest(url: remoteURL)
        request.cachePolicy = .returnCacheDataElseLoad
        request.timeoutInterval = 15
        let key = ObjectIdentifier(urlSchemeTask as AnyObject)
        let taskBox = IOSFullHTMLURLSchemeTaskBox(urlSchemeTask)
        let registry = taskRegistry
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            // Extract only Sendable values here; deliver the response on the main
            // queue so the stopped-check and the WKURLSchemeTask callbacks are
            // serialized with WebKit's `stop` (also delivered on the main thread).
            // The registry guard alone races with WebKit invalidating the task,
            // which would crash with "This task has already been stopped".
            let responseMimeType = response?.mimeType
            let hadError = error != nil
            DispatchQueue.main.async {
                guard registry.removeTask(for: key) != nil, !hadError else { return }
                var payload = data ?? Data()
                var mimeType = responseMimeType ?? fullHTMLRemoteResourceMimeType(for: remoteURL, kind: resource.kind)
                var encodingName: String? = nil

                if resource.kind == .stylesheet, let css = String(data: payload, encoding: .utf8) {
                    let rewrittenCSS = IOSGuizangHtmlDeckValidator.rewriteRemoteResourceUrls(
                        css,
                        allowRemoteImages: false,
                        allowRemoteFonts: true
                    )
                    payload = Data(rewrittenCSS.utf8)
                    mimeType = "text/css"
                    encodingName = "utf-8"
                }

                let schemeResponse = URLResponse(
                    url: requestURL,
                    mimeType: mimeType,
                    expectedContentLength: payload.count,
                    textEncodingName: encodingName
                )
                taskBox.task.didReceive(schemeResponse)
                if !payload.isEmpty {
                    taskBox.task.didReceive(payload)
                }
                taskBox.task.didFinish()
            }
        }
        taskRegistry.store(task, for: key)
        task.resume()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask as AnyObject)
        taskRegistry.removeTask(for: key)?.cancel()
    }

    private func respondEmpty(to urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url ?? URL(string: "\(IOSGuizangHtmlDeckValidator.remoteResourceScheme)://blocked")!
        let response = URLResponse(url: url, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: "utf-8")
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didFinish()
    }
}

private final class IOSFullHTMLURLSchemeTaskBox: @unchecked Sendable {
    let task: WKURLSchemeTask

    init(_ task: WKURLSchemeTask) {
        self.task = task
    }
}

private final class IOSFullHTMLRemoteResourceTaskRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]

    func store(_ task: URLSessionDataTask, for key: ObjectIdentifier) {
        lock.lock()
        tasks[key] = task
        lock.unlock()
    }

    @discardableResult
    func removeTask(for key: ObjectIdentifier) -> URLSessionDataTask? {
        lock.lock()
        defer { lock.unlock() }
        return tasks.removeValue(forKey: key)
    }
}

private func fullHTMLRemoteResourceMimeType(for url: URL, kind: IOSGuizangHtmlDeckValidator.RemoteResourceKind) -> String {
    switch kind {
    case .image:
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        default: return "image/png"
        }
    case .stylesheet:
        return "text/css"
    case .font:
        switch url.pathExtension.lowercased() {
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "font/woff2"
        }
    }
}

private func receiverHTML(interactive: Bool, fillContainer: Bool) -> String {
    """
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1\(interactive ? ",minimum-scale=0.5,maximum-scale=5,user-scalable=yes" : "")">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'none'; media-src 'none'; font-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'">
    <style>
    html,body{margin:0;padding:0;background:transparent;color:#1c1c1e;font-family:system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;\(fillContainer ? "height:100%;" : "")}
    *{box-sizing:border-box;max-width:100%;}
    body{overflow:\(interactive ? "auto" : "hidden");\(fillContainer ? "-webkit-overflow-scrolling:touch;" : "")}
    #root{width:100%;\(fillContainer ? "min-height:100%;" : "min-height:1px;")overflow:\(interactive ? "auto" : "hidden");}
    #root>*{max-width:100%!important;}
    svg{display:block;width:100%!important;max-width:100%;height:auto;overflow:hidden;}
    table{width:100%;border-collapse:collapse;}
    td,th{border:1px solid #d8d8dd;padding:6px 8px;}
    a{color:#1F5EFF;text-decoration:none;}
    @media (prefers-reduced-motion: reduce){*{animation-duration:.01ms!important;animation-iteration-count:1!important;transition-duration:.01ms!important}}
    </style>
    </head>
    <body>
    <div id="root"></div>
    <script>
    (function(){
      var root=document.getElementById('root');
      var timer=null;
      var revision=0;
      function post(payload){
        try{ window.webkit.messageHandlers.amberWidget.postMessage(payload); }catch(e){}
      }
      function report(){
        if(timer) clearTimeout(timer);
        timer=setTimeout(function(){
          if(!root.hasChildNodes()) return;
          var rect=root.getBoundingClientRect();
          var height=Math.ceil(Math.max(rect.height, root.scrollHeight, document.body.scrollHeight, 1));
          post({type:'resize',height:height,revision:revision});
        }, 40);
      }
      function clampSvgOverflow(){
        var svgs=root.getElementsByTagName('svg');
        for(var i=0;i<svgs.length;i++){
          var s=svgs[i];
          s.setAttribute('overflow','hidden');
          s.style.overflow='hidden';
          var vb=s.getAttribute('viewBox');
          if(vb){
            var parts=vb.split(/[\\s,]+/);
            if(parts.length===4){
              var w=parseFloat(parts[2]);
              var h=parseFloat(parts[3]);
              if(w>0&&h>0){
                s.style.aspectRatio=w+' / '+h;
                if(!s.getAttribute('width')) s.style.width='100%';
                s.style.height='auto';
              }
            }
          }
        }
      }
      function applyMotionPreference(){
        if(!window.matchMedia||!matchMedia('(prefers-reduced-motion: reduce)').matches) return;
        var svgs=root.getElementsByTagName('svg');
        for(var i=0;i<svgs.length;i++){
          if(svgs[i].pauseAnimations){ svgs[i].pauseAnimations(); svgs[i].setCurrentTime(0); }
        }
      }
      window.__amberWidgetSetHtml=function(html, version){
        revision=version;
        if(root.innerHTML!==html){
          if(window.__amberGenerationCancel) window.__amberGenerationCancel();
          root.innerHTML=html; clampSvgOverflow(); applyMotionPreference();
        }
        report();
      };
      new ResizeObserver(report).observe(root);
      document.addEventListener('click',function(event){
        if(!event.isTrusted) return;
        var target=event.target;
        var anchor=target&&target.closest?target.closest('a[href]'):null;
        if(anchor){
          var href=anchor.getAttribute('href')||'';
          if(href.indexOf('http://')===0||href.indexOf('https://')===0){
            event.preventDefault();
            post({type:'openUrl',url:href});
          }
          return;
        }
        if(event.defaultPrevented) return;
        \(interactive ? "" : "event.preventDefault(); post({type:'tap'});")
      });
      report();
    })();
    </script>
    </body>
    </html>
    """
}

private func stableStreamingHTML(_ html: String) -> String? {
    var stable = html.trimmingCharacters(in: .whitespacesAndNewlines)
    if stable.count < widgetMinPartialRenderChars { return nil }
    if let scriptStart = stable.range(of: "<script", options: [.caseInsensitive, .backwards]),
       stable.range(of: "</script", options: .caseInsensitive, range: scriptStart.lowerBound..<stable.endIndex) == nil {
        stable = String(stable[..<scriptStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let styleStart = stable.range(of: "<style", options: [.caseInsensitive, .backwards]),
       stable.range(of: "</style", options: .caseInsensitive, range: styleStart.lowerBound..<stable.endIndex) == nil {
        stable = String(stable[..<styleStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let lastOpen = stable.lastIndex(of: "<"),
       let lastClose = stable.lastIndex(of: ">"),
       lastOpen > lastClose {
        stable = String(stable[..<lastOpen]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let compact = closeStreamingSVGIfNeeded(stable)
    return compact.count >= widgetMinPartialRenderChars ? compact : nil
}

private func closeStreamingSVGIfNeeded(_ html: String) -> String {
    let compact = html.trimmingCharacters(in: .whitespacesAndNewlines)
    if compact.lowercased().hasPrefix("<svg"), !compact.lowercased().contains("</svg") {
        return compact + "</svg>"
    }
    return compact
}

private func jsStringLiteral(_ value: String) -> String {
    if let data = try? JSONSerialization.data(withJSONObject: [value]),
       let text = String(data: data, encoding: .utf8),
       text.count >= 2 {
        return String(text.dropFirst().dropLast())
    }
    return "\"\""
}

private func isSafeExternalURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https"
}

private func errorPage(_ message: String) -> String {
    """
    <!DOCTYPE html><html><body style="font-family:-apple-system;padding:20px;color:#b91c1c;background:#fff">
    \(escapeXML(message))
    </body></html>
    """
}

private func bundleResourceURL(_ name: String, extension ext: String, subdirectory: String) -> URL? {
    Bundle.main.url(forResource: name, withExtension: ext, subdirectory: subdirectory) ??
        Bundle.main.url(forResource: name, withExtension: ext)
}

private extension String {
    func toScriptSafeJsonString() -> String {
        replacingOccurrences(of: "<", with: "\\u003C")
            .replacingOccurrences(of: ">", with: "\\u003E")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

#Preview("Generative Widget Card") {
    ScrollView {
        IOSGenerativeWidgetCard(
            widget: IOSGenerativeWidget(
                id: "preview",
                title: "Trend",
                widgetCode: IOSGenerativeWidgetRenderer().render(
                    renderer: "chart",
                    specJson: #"{"type":"line","x":["Mon","Tue","Wed"],"series":[{"name":"Count","data":[1,3,2]}]}"#
                ) ?? "<svg></svg>",
                complete: true,
                renderer: "chart"
            )
        )
        .padding()
    }
    .background(AmberTheme.background)
}

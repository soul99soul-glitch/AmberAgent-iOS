import AppKit
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import WebKit

private let desktopWidgetMinHeight: CGFloat = 96
private let desktopWidgetInlineMaxHeight: CGFloat = 520
private let desktopWidgetMinPartialRenderChars = 16
private let desktopWidgetStreamUpdateDelay: TimeInterval = 0.016

/// Environment action handler for `show-widget` native follow-up action buttons on macOS.
/// Stored as a reference box so SwiftUI environment equality stays stable across message chunks.
@MainActor
final class DesktopGenerativeWidgetActionHandler: Equatable {
    nonisolated static func == (lhs: DesktopGenerativeWidgetActionHandler, rhs: DesktopGenerativeWidgetActionHandler) -> Bool {
        lhs === rhs
    }

    let handle: @MainActor (String) -> Void

    init(handle: @escaping @MainActor (String) -> Void) {
        self.handle = handle
    }
}

extension EnvironmentValues {
    @Entry var desktopGenerativeWidgetActionHandler: DesktopGenerativeWidgetActionHandler?
}

/// Renders a `show-widget` card in the macOS chat transcript (SVG, `chart`, `diagram`,
/// `vchart`, `slides`, and `full_html`), supporting offline runtime resources, live
/// light/dark theme sync, scroll-wheel passthrough, SVG export, and expanded interactive modal.
struct DesktopGenerativeWidgetCard: View {
    let widget: IOSGenerativeWidget
    var isStreaming = false
    var enabled = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.desktopGenerativeWidgetActionHandler) private var actionHandler
    @Environment(\.desktopIntelligentUIBusy) private var isBusy

    @State private var measuredHeight: CGFloat = desktopWidgetMinHeight
    @State private var expandedSheet: ExpandedTarget?

    private struct ExpandedTarget: Identifiable {
        let id = UUID()
        let widget: IOSGenerativeWidget
        let html: String
    }

    private var settings: IOSGenerativeWidgetSettings {
        DesktopGenerativeUiRequestPolicy.widgetSettings(enabled: enabled)
    }

    private var sanitized: IOSSanitizedGenerativeWidget {
        IOSGenerativeWidgetSanitizer.sanitize(widget.widgetCode, setting: settings)
    }

    private var canOpenExpanded: Bool {
        sanitized.status == .ready &&
            (widget.complete || sanitized.html.count >= desktopWidgetMinPartialRenderChars)
    }

    private var isRichExpanded: Bool {
        widget.complete &&
            (widget.renderer == "vchart" ||
             widget.renderer == "slides" ||
             widget.renderer == IOSGuizangHtmlDeckValidator.renderer) &&
            widget.specJson != nil &&
            canOpenExpanded
    }

    private var richButtonTitle: String {
        switch widget.renderer {
        case "vchart": return "交互图表"
        case "slides": return "播放幻灯片"
        case IOSGuizangHtmlDeckValidator.renderer: return "全屏查看"
        default: return "展开查看"
        }
    }

    private var exportableSVG: String? {
        guard widget.complete, sanitized.status == .ready else { return nil }
        let trimmed = sanitized.html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("<svg") else { return nil }
        return trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            content
            actionRow
            if !widget.complete, sanitized.status == .ready {
                HStack(spacing: 6) {
                    IOSGenerationActivityIndicator(isActive: isStreaming)
                    Text("正在生成可视化…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.accent)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.inset, in: RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
        )
        .sheet(item: $expandedSheet) { target in
            DesktopGenerativeWidgetExpandedSheet(
                widget: target.widget,
                sanitizedHTML: target.html,
                isDark: colorScheme == .dark,
                onExportSVG: exportableSVG != nil ? { exportSVG(target.html) } : nil
            )
        }
    }

    @ViewBuilder
    private var header: some View {
        let title = widget.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (title?.isEmpty == false) || canOpenExpanded || exportableSVG != nil {
            HStack(alignment: .center, spacing: 8) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if let svg = exportableSVG {
                    Button {
                        exportSVG(svg)
                    } label: {
                        Label("保存 SVG", systemImage: "square.and.arrow.down")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if canOpenExpanded {
                    Button {
                        expandedSheet = ExpandedTarget(widget: widget, html: sanitized.html)
                    } label: {
                        Label(isRichExpanded ? richButtonTitle : "展开", systemImage: isRichExpanded ? "play.circle" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("desktop-widget-expand")
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch sanitized.status {
        case .ready:
            if widget.complete || sanitized.html.count >= desktopWidgetMinPartialRenderChars {
                let maxInlineHeight = min(CGFloat(settings.maxWidgetHeight), desktopWidgetInlineMaxHeight)
                DesktopSafeGenerativeWidgetWebView(
                    html: sanitized.html,
                    minHeight: desktopWidgetMinHeight,
                    maxHeight: maxInlineHeight,
                    interactive: false,
                    isDark: colorScheme == .dark,
                    height: $measuredHeight,
                    onTap: {
                        guard canOpenExpanded else { return }
                        expandedSheet = ExpandedTarget(widget: widget, html: sanitized.html)
                    }
                )
                .frame(height: measuredHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                DesktopGenerativeWidgetLoadingView()
            }
        case .empty:
            Text("可视化为空，已忽略。")
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)
        case .tooLarge:
            VStack(alignment: .leading, spacing: 6) {
                Text("可视化过大，已转为代码块。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
                Text(String(widget.widgetCode.prefix(4_000)))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
            }
        case .unsafe:
            VStack(alignment: .leading, spacing: 6) {
                Text("可视化包含不安全内容，已转为代码块。")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.danger)
                Text(String(widget.widgetCode.prefix(4_000)))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        if settings.enableActions, widget.complete, !widget.actions.isEmpty {
            HStack(spacing: 8) {
                ForEach(widget.actions.prefix(3)) { action in
                    Button {
                        actionHandler?.handle(action.toUserPrompt(widgetTitle: widget.title))
                    } label: {
                        Text(action.label)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy || actionHandler == nil)
                }
            }
        }
    }

    private func exportSVG(_ svg: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.svg]
        let baseName = (widget.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0.replacingOccurrences(of: "/", with: "-")
        } ?? "visualization"
        panel.nameFieldStringValue = "\(baseName).svg"
        if panel.runModal() == .OK, let url = panel.url {
            try? svg.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

struct DesktopGenerativeWidgetLoadingView: View {
    var body: some View {
        HStack(spacing: 8) {
            IOSGenerationActivityIndicator(isActive: true)
            Text("正在绘制可视化…")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesktopTheme.inkSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.inset, in: RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesktopTheme.radiusMedium, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - Expanded Interactive Sheet

private struct DesktopGenerativeWidgetExpandedSheet: View {
    let widget: IOSGenerativeWidget
    let sanitizedHTML: String
    let isDark: Bool
    let onExportSVG: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var expandedHeight: CGFloat = 560

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(widget.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "可视化预览")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let onExportSVG {
                    Button(action: onExportSVG) {
                        Label("保存 SVG", systemImage: "square.and.arrow.down")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(DesktopTheme.paper)

            Divider()

            expandedContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DesktopTheme.paper)
        }
        .frame(minWidth: 780, idealWidth: 960, minHeight: 540, idealHeight: 680)
    }

    @ViewBuilder
    private var expandedContent: some View {
        if widget.renderer == IOSGuizangHtmlDeckValidator.renderer, let specJson = widget.specJson {
            DesktopFullHTMLDeckWebView(specJson: specJson, isDark: isDark)
        } else if (widget.renderer == "vchart" || widget.renderer == "slides"), let specJson = widget.specJson {
            DesktopRichSandboxWebView(renderer: widget.renderer, specJson: specJson, isDark: isDark)
        } else {
            DesktopSafeGenerativeWidgetWebView(
                html: sanitizedHTML,
                minHeight: 360,
                maxHeight: 2_400,
                interactive: true,
                isDark: isDark,
                height: $expandedHeight,
                onTap: nil
            )
            .padding(16)
        }
    }
}

// MARK: - AppKit WKWebView Subclass with Scroll-Wheel Passthrough

final class DesktopScrollForwardingWKWebView: WKWebView {
    var forwardsVerticalScrollToParent: Bool = true
    private var isForwardingScrollWheel = false

    override func scrollWheel(with event: NSEvent) {
        if forwardsVerticalScrollToParent, !isForwardingScrollWheel {
            // Inline timeline widgets do not own vertical scrolling; pass vertical scroll events
            // (including phase & momentumPhase) directly to the enclosing transcript ScrollView once.
            if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
                isForwardingScrollWheel = true
                defer { isForwardingScrollWheel = false }
                nextResponder?.scrollWheel(with: event)
                return
            }
        }
        super.scrollWheel(with: event)
    }
}

// MARK: - Inline / Interactive Safe HTML/SVG WebView

private struct DesktopSafeGenerativeWidgetWebView: NSViewRepresentable {
    let html: String
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let interactive: Bool
    let isDark: Bool
    @Binding var height: CGFloat
    var onTap: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            minHeight: minHeight,
            maxHeight: maxHeight,
            onResize: { nextHeight in
                let clamped = min(max(nextHeight, minHeight), maxHeight)
                if abs(clamped - height) >= 1.5 {
                    height = clamped
                }
            },
            onTap: onTap
        )
    }

    func makeNSView(context: Context) -> DesktopScrollForwardingWKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let userContent = WKUserContentController()
        userContent.add(context.coordinator, name: "amberWidget")
        config.userContentController = userContent

        let webView = DesktopScrollForwardingWKWebView(frame: .zero, configuration: config)
        webView.forwardsVerticalScrollToParent = !interactive
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.attach(webView: webView, isDark: isDark)
        webView.loadHTMLString(
            DesktopWidgetWebHTMLBuilder.receiverHTML(interactive: interactive, isDark: isDark),
            baseURL: URL(string: "https://amberagent.widget.local/")
        )
        context.coordinator.push(html: DesktopWidgetWebHTMLBuilder.stableStreamingHTML(html) ?? html)
        return webView
    }

    func updateNSView(_ webView: DesktopScrollForwardingWKWebView, context: Context) {
        webView.forwardsVerticalScrollToParent = !interactive
        context.coordinator.minHeight = minHeight
        context.coordinator.maxHeight = maxHeight
        context.coordinator.onTap = onTap
        context.coordinator.updateThemeIfNeeded(isDark: isDark)
        context.coordinator.push(html: DesktopWidgetWebHTMLBuilder.stableStreamingHTML(html) ?? html)
    }

    static func dismantleNSView(_ webView: DesktopScrollForwardingWKWebView, coordinator: Coordinator) {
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
        private weak var webView: WKWebView?
        private var latestHTML: String = ""
        private var revision = 0
        private var pendingPush: DispatchWorkItem?
        private var documentReady = false
        private var currentIsDark: Bool = false

        init(minHeight: CGFloat, maxHeight: CGFloat, onResize: @escaping (CGFloat) -> Void, onTap: (() -> Void)?) {
            self.minHeight = minHeight
            self.maxHeight = maxHeight
            self.onResize = onResize
            self.onTap = onTap
        }

        func attach(webView: WKWebView, isDark: Bool) {
            self.webView = webView
            self.currentIsDark = isDark
        }

        func close() {
            pendingPush?.cancel()
            pendingPush = nil
            webView = nil
        }

        func updateThemeIfNeeded(isDark: Bool) {
            guard currentIsDark != isDark else { return }
            currentIsDark = isDark
            guard documentReady, let webView else { return }
            let css = DesktopWidgetWebHTMLBuilder.themeStylesheet(isDark: isDark)
            let script = "window.__amberWidgetSetTheme && window.__amberWidgetSetTheme(\(DesktopWidgetWebHTMLBuilder.jsStringLiteral(css)), \(isDark ? "true" : "false"));"
            webView.evaluateJavaScript(script)
        }

        func push(html: String) {
            guard html != latestHTML else { return }
            latestHTML = html
            revision += 1
            pendingPush?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.flushLatestHTML()
            }
            pendingPush = work
            DispatchQueue.main.asyncAfter(deadline: .now() + desktopWidgetStreamUpdateDelay, execute: work)
        }

        private func flushLatestHTML() {
            pendingPush = nil
            guard documentReady, let webView, !latestHTML.isEmpty else { return }
            webView.evaluateJavaScript(
                "window.__amberWidgetSetHtml && window.__amberWidgetSetHtml(\(DesktopWidgetWebHTMLBuilder.jsStringLiteral(latestHTML)), \(revision));"
            )
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let webView, message.webView === webView,
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            switch type {
            case "resize":
                if (body["revision"] as? NSNumber)?.intValue == revision,
                   let number = body["height"] as? NSNumber {
                    onResize(CGFloat(number.doubleValue))
                }
            case "tap":
                onTap?()
            case "openUrl":
                if let raw = body["url"] as? String, let url = URL(string: raw),
                   DesktopWidgetWebHTMLBuilder.isSafeExternalURL(url) {
                    NSWorkspace.shared.open(url)
                }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            documentReady = true
            pendingPush?.cancel()
            flushLatestHTML()
            let css = DesktopWidgetWebHTMLBuilder.themeStylesheet(isDark: currentIsDark)
            webView.evaluateJavaScript(
                "window.__amberWidgetSetTheme && window.__amberWidgetSetTheme(\(DesktopWidgetWebHTMLBuilder.jsStringLiteral(css)), \(currentIsDark ? "true" : "false"));"
            )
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
            if DesktopWidgetWebHTMLBuilder.isSafeExternalURL(url) {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}

// MARK: - Rich Sandbox WebView (vchart / slides)

private struct DesktopRichSandboxWebView: NSViewRepresentable {
    let renderer: String
    let specJson: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(renderer: renderer, specJson: specJson)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.load(in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.renderer != renderer || context.coordinator.specJson != specJson {
            context.coordinator.renderer = renderer
            context.coordinator.specJson = specJson
            context.coordinator.load(in: webView)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var renderer: String
        var specJson: String
        private var pendingSpec: String?

        init(renderer: String, specJson: String) {
            self.renderer = renderer
            self.specJson = specJson
        }

        func load(in webView: WKWebView) {
            if renderer == "vchart" {
                let validation = IOSVChartSpecValidator.validateChartSpec(specJson)
                guard validation.valid else {
                    webView.loadHTMLString(
                        DesktopWidgetWebHTMLBuilder.errorPage("图表配置校验失败：\(validation.reason ?? "")"),
                        baseURL: nil
                    )
                    return
                }
            } else if renderer == "slides" {
                let validation = IOSVChartSpecValidator.validateSlidesSpec(specJson)
                guard validation.valid else {
                    webView.loadHTMLString(
                        DesktopWidgetWebHTMLBuilder.errorPage("幻灯片配置校验失败：\(validation.reason ?? "")"),
                        baseURL: nil
                    )
                    return
                }
            }
            guard let sandboxHTML = DesktopGenerativeSandboxHTMLCache.shared.sandboxHTML(for: renderer) else {
                webView.loadHTMLString(
                    DesktopWidgetWebHTMLBuilder.errorPage("缺少本地渲染模板（\(renderer)）。"),
                    baseURL: nil
                )
                return
            }
            pendingSpec = specJson
            let baseURL = DesktopGenerativeSandboxHTMLCache.bundleResourceURL(
                "vchart-sandbox",
                extension: "html",
                subdirectory: "generative-libs"
            )?.deletingLastPathComponent()
            webView.loadHTMLString(sandboxHTML, baseURL: baseURL)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let spec = pendingSpec else { return }
            pendingSpec = nil
            let safe = DesktopWidgetWebHTMLBuilder.toScriptSafeJSONString(spec)
            let fn = renderer == "slides" ? "__renderSlides" : "__renderChart"
            webView.evaluateJavaScript("window.\(fn) && window.\(fn)(\(DesktopWidgetWebHTMLBuilder.jsStringLiteral(safe)));")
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
            if scheme == "about" || scheme == "file" || scheme == "data" || scheme == "blob" {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }
    }
}

// MARK: - Offline Full HTML Deck WebView (`amber-full-html://runtime/`)

final class DesktopFullHTMLRuntimeSchemeHandler: NSObject, WKURLSchemeHandler {
    private let resourceLookup: @Sendable (IOSGuizangHtmlDeckValidator.RuntimeAsset) -> Data?

    init(resourceLookup: @escaping @Sendable (IOSGuizangHtmlDeckValidator.RuntimeAsset) -> Data? = DesktopFullHTMLRuntimeSchemeHandler.defaultLookup) {
        self.resourceLookup = resourceLookup
    }

    nonisolated static func defaultLookup(_ asset: IOSGuizangHtmlDeckValidator.RuntimeAsset) -> Data? {
        guard let resourceURL = DesktopGenerativeSandboxHTMLCache.bundleResourceURL(
            asset.resourceName,
            extension: "js",
            subdirectory: "generative-libs/guizang"
        ) else { return nil }
        return try? Data(contentsOf: resourceURL)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let asset = IOSGuizangHtmlDeckValidator.runtimeAssetForURL(url.absoluteString),
              let data = resourceLookup(asset) else {
            let fallbackURL = urlSchemeTask.request.url ?? URL(string: "amber-full-html://runtime/missing")!
            let response = URLResponse(url: fallbackURL, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: "utf-8")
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

private struct DesktopFullHTMLDeckWebView: NSViewRepresentable {
    let specJson: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(specJson: specJson)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // Strictly offline: only register local runtime asset scheme; never register remote proxy fallback.
        config.setURLSchemeHandler(DesktopFullHTMLRuntimeSchemeHandler(), forURLScheme: "amber-full-html")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.load(in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.specJson != specJson {
            context.coordinator.specJson = specJson
            context.coordinator.load(in: webView)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var specJson: String

        init(specJson: String) {
            self.specJson = specJson
        }

        func load(in webView: WKWebView) {
            guard let deck = IOSGuizangHtmlDeckValidator.normalizeSpecJson(specJson) else {
                webView.loadHTMLString(
                    DesktopWidgetWebHTMLBuilder.errorPage("全功能 HTML 数据格式不正确。"),
                    baseURL: nil
                )
                return
            }
            let validation = IOSGuizangHtmlDeckValidator.validateDeck(deck)
            guard validation.valid else {
                webView.loadHTMLString(
                    DesktopWidgetWebHTMLBuilder.errorPage("全功能 HTML 校验失败：\(validation.reason ?? "")"),
                    baseURL: nil
                )
                return
            }
            // Strictly offline: disable remote proxy rewriting and remote resource CSP allowance.
            let html = IOSGuizangHtmlDeckValidator.prepareRuntimeHtml(deck, allowRemoteProxy: false)
            webView.loadHTMLString(html, baseURL: URL(string: "amber-full-html://deck/"))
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
            if ["about", "data", "blob", "amber-full-html"].contains(scheme) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }
    }
}

// MARK: - Shared HTML / Theme / Escaping Helpers (testable)

enum DesktopWidgetWebHTMLBuilder {
    static func themeStylesheet(isDark: Bool) -> String {
        let base = DesktopPluginThemeCSS.stylesheet(isDark: isDark)
        let colorScheme = isDark ? "dark" : "light"
        return """
        \(base)
        :root {
          color-scheme: \(colorScheme);
          --bg: var(--amber-paper);
          --fg: var(--amber-ink);
          --surface: var(--amber-card);
          --sub: var(--amber-ink-secondary);
          --muted: var(--amber-ink-tertiary);
          --primary: var(--amber-accent);
          --primary-ink: var(--amber-accent-ink);
        }
        """
    }

    static func receiverHTML(interactive: Bool, isDark: Bool) -> String {
        let themeCSS = themeStylesheet(isDark: isDark)
        return """
        <!DOCTYPE html>
        <html data-amber-theme="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'none'; media-src 'none'; font-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'">
        <style id="amber-theme-tokens">
        \(themeCSS)
        </style>
        <style>
        html,body{margin:0;padding:0;background:transparent;color:var(--fg);font-family:var(--amber-font-sans);}
        *{box-sizing:border-box;max-width:100%;}
        body{overflow:\(interactive ? "auto" : "hidden");}
        #root{width:100%;min-height:1px;overflow:\(interactive ? "auto" : "hidden");}
        #root>*{max-width:100%!important;}
        svg{display:block;width:100%!important;max-width:100%;height:auto;overflow:hidden;}
        table{width:100%;border-collapse:collapse;}
        td,th{border:1px solid var(--amber-hairline-strong);padding:6px 8px;}
        a{color:var(--primary);text-decoration:none;}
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
          window.__amberWidgetSetTheme=function(css, isDark){
            var style=document.getElementById('amber-theme-tokens');
            if(style){ style.textContent=css; }
            document.documentElement.setAttribute('data-amber-theme', isDark ? 'dark' : 'light');
          };
          window.__amberWidgetSetHtml=function(html, version){
            revision=version;
            if(root.innerHTML!==html){
              root.innerHTML=html;
              clampSvgOverflow();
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

    static func stableStreamingHTML(_ html: String) -> String? {
        var stable = html.trimmingCharacters(in: .whitespacesAndNewlines)
        if stable.count < desktopWidgetMinPartialRenderChars { return nil }
        if let scriptStart = stable.range(of: "<script", options: [.caseInsensitive, .backwards]),
           stable.range(of: "</script", options: [.caseInsensitive], range: scriptStart.lowerBound..<stable.endIndex) == nil {
            stable = String(stable[..<scriptStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let styleStart = stable.range(of: "<style", options: [.caseInsensitive, .backwards]),
           stable.range(of: "</style", options: [.caseInsensitive], range: styleStart.lowerBound..<stable.endIndex) == nil {
            stable = String(stable[..<styleStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lastOpen = stable.lastIndex(of: "<"),
           let lastClose = stable.lastIndex(of: ">"),
           lastOpen > lastClose {
            stable = String(stable[..<lastOpen]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let compact = stable.trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.lowercased().hasPrefix("<svg"), !compact.lowercased().contains("</svg") {
            let closed = compact + "</svg>"
            return closed.count >= desktopWidgetMinPartialRenderChars ? closed : nil
        }
        return compact.count >= desktopWidgetMinPartialRenderChars ? compact : nil
    }

    static func jsStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let text = String(data: data, encoding: .utf8),
           text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        return "\"\""
    }

    static func toScriptSafeJSONString(_ value: String) -> String {
        value.replacingOccurrences(of: "<", with: "\\u003C")
            .replacingOccurrences(of: ">", with: "\\u003E")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    static func isSafeExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func errorPage(_ message: String) -> String {
        """
        <!DOCTYPE html><html><body style="font-family:-apple-system;padding:20px;color:#b91c1c;background:#fff">
        \(escapeXML(message))
        </body></html>
        """
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

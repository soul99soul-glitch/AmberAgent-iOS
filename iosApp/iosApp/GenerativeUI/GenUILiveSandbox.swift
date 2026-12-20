import Foundation
import Security
@preconcurrency import WebKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Unified Live Theme Tokens (iOS AmberTheme + macOS DesktopPluginThemeCSS)

struct GenUILiveThemeTokens: Equatable, Sendable {
    let isDark: Bool
    let bg: String
    let fg: String
    let surface: String
    let sub: String
    let muted: String
    let primary: String
    let primaryInk: String
    let border: String
    let borderStrong: String
    let radiusSm: String
    let radiusMd: String
    let radiusLg: String
    let fontSans: String
    let fontMono: String
    let fontSizeBody: String

    var themeSignature: String {
        "\(isDark ? "dark" : "light")|\(bg)|\(fg)|\(surface)|\(sub)|\(muted)|\(primary)|\(primaryInk)|\(border)"
    }

    var colorScheme: String {
        isDark ? "dark" : "light"
    }

    /// Initial CSS injected before first paint so dark/light theme never flashes (§3.3).
    func initialStyleBlock() -> String {
        """
        <style id="amber-live-host-theme">
        :root, :root[data-theme="\(colorScheme)"] {
          color-scheme: \(colorScheme);
          --bg: \(bg);
          --fg: \(fg);
          --surface: \(surface);
          --sub: \(sub);
          --muted: \(muted);
          --primary: \(primary);
          --primary-ink: \(primaryInk);
          --border: \(border);
          --border-strong: \(borderStrong);
          --radius-sm: \(radiusSm);
          --radius-md: \(radiusMd);
          --radius-lg: \(radiusLg);
          --font-sans: \(fontSans);
          --font-mono: \(fontMono);
          --font-size-body: \(fontSizeBody);
          --amber-paper: \(bg);
          --amber-ink: \(fg);
          --amber-card: \(surface);
          --amber-accent: \(primary);
          --amber-accent-ink: \(primaryInk);
          --amber-hairline: \(border);
        }
        html, body {
          margin: 0;
          padding: 0;
          background: transparent;
          color: var(--fg);
          font-family: var(--font-sans);
          font-size: var(--font-size-body);
          -webkit-font-smoothing: antialiased;
          overflow-x: hidden;
        }
        body[data-amber-display-mode="inline"],
        body[data-amber-display-mode="inline"] input[type="range"],
        body[data-amber-display-mode="inline"] [data-amber-horizontal-drag] {
          touch-action: pan-y;
        }
        body[data-amber-display-mode="fullscreen"] {
          touch-action: none;
        }
        </style>
        """
    }

    func tokenDictionary() -> [String: String] {
        [
            "theme": colorScheme,
            "isDark": isDark ? "true" : "false",
            "--bg": bg,
            "--fg": fg,
            "--surface": surface,
            "--sub": sub,
            "--muted": muted,
            "--primary": primary,
            "--primary-ink": primaryInk,
            "--border": border,
            "--border-strong": borderStrong,
            "--radius-sm": radiusSm,
            "--radius-md": radiusMd,
            "--radius-lg": radiusLg,
            "--font-sans": fontSans,
            "--font-mono": fontMono,
            "--font-size-body": fontSizeBody,
            "--amber-paper": bg,
            "--amber-ink": fg,
            "--amber-card": surface,
            "--amber-accent": primary,
            "--amber-accent-ink": primaryInk,
            "--amber-hairline": border,
        ]
    }

    @MainActor
    static func current(isDark: Bool) -> GenUILiveThemeTokens {
        #if os(macOS)
        let map = DesktopPluginThemeCSS.tokenMap(isDark: isDark)
        return GenUILiveThemeTokens(
            isDark: isDark,
            bg: map["--amber-paper"] ?? (isDark ? "#161512" : "#FAF8F3"),
            fg: map["--amber-ink"] ?? (isDark ? "#F0EDE6" : "#191815"),
            surface: map["--amber-card"] ?? (isDark ? "#1E1C18" : "#FFFFFF"),
            sub: map["--amber-paper-side"] ?? (isDark ? "#1B1916" : "#F3F0E8"),
            muted: map["--amber-ink-tertiary"] ?? (isDark ? "#9E998E" : "#68645C"),
            primary: map["--amber-accent"] ?? (isDark ? "#DAA972" : "#A65E26"),
            primaryInk: map["--amber-accent-ink"] ?? (isDark ? "#ECCB9E" : "#784012"),
            border: map["--amber-hairline"] ?? (isDark ? "rgba(255,248,235,0.08)" : "rgba(25,24,21,0.085)"),
            borderStrong: map["--amber-hairline-strong"] ?? (isDark ? "rgba(255,248,235,0.14)" : "rgba(25,24,21,0.14)"),
            radiusSm: map["--amber-radius-sm"] ?? "6px",
            radiusMd: map["--amber-radius-md"] ?? "10px",
            radiusLg: map["--amber-radius-lg"] ?? "14px",
            fontSans: map["--amber-font-sans"] ?? "-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif",
            fontMono: map["--amber-font-mono"] ?? "ui-monospace, 'SF Mono', Menlo, monospace",
            fontSizeBody: "13.5px"
        )
        #else
        let payload = IOSMiniAppThemeBridge.payload(runtime: .shared, dark: isDark)
        return GenUILiveThemeTokens(
            isDark: isDark,
            bg: payload.background,
            fg: payload.foreground,
            surface: payload.surface,
            sub: payload.surface2,
            muted: payload.muted,
            primary: payload.primary,
            primaryInk: payload.primaryInk,
            border: isDark ? "rgba(255,248,235,0.10)" : "rgba(25,24,21,0.09)",
            borderStrong: isDark ? "rgba(255,248,235,0.18)" : "rgba(25,24,21,0.16)",
            radiusSm: "8px",
            radiusMd: "12px",
            radiusLg: "16px",
            fontSans: "-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif",
            fontMono: "ui-monospace, 'SF Mono', Menlo, monospace",
            fontSizeBody: "14px"
        )
        #endif
    }
}

// MARK: - Strict Zero-Network Offline Sandbox & Per-Document Nonce CSP (§3.3)

struct GenUILivePreparedDocument: Equatable, Sendable {
    let html: String
    let nonce: String
    let contentSecurityPolicy: String
    let baseURL: URL
    let declaredRuntimes: [String]

    var responseHeaders: [String: String] {
        [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": "\(contentSecurityPolicy); sandbox allow-scripts; webrtc 'block', \(GenUILiveSandbox.scriptSourcePolicy)",
            "X-DNS-Prefetch-Control": "off",
        ]
    }
}

enum GenUILiveSandbox {
    static let liveScheme = "amber-full-html"
    static let liveOriginURL = URL(string: "amber-full-html://live/")!
    static let maxLiveBytes = 64 * 1024
    static let defaultMaxLiveChars = 28_000
    static let runtimes = ["three","motion","lucide","vchart"]
    static func budget(_ setting: Int32?) -> Int {
        // The shared setting still uses the v2.0 default for legacy widgets.
        guard let setting, setting != 12_000 else { return defaultMaxLiveChars }
        return Int(setting)
    }

    private static let kit: String = {
        guard let url = Bundle.main.url(forResource: "amber-live-kit", withExtension: "css"),
              let css = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return "<style id=\"amber-live-kit\">" + css + "</style>"
    }()
    static let offlineRuleListIdentifier = "amber-genui-live-offline-v1"
    // The policies intersect. A nonce allows inline code but cannot authorize a remote script URL.
    static let scriptSourcePolicy = "script-src 'unsafe-inline' amber-full-html://runtime/"

    @MainActor
    static func makeWebViewConfiguration(runtimes: [String] = [], media: GenUIMedia = GenUIMedia()) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.setURLSchemeHandler(GenUILiveRuntimeSchemeHandler(declared: Set(normalizeRuntimes(runtimes)), media: media), forURLScheme: liveScheme)
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
            (() => {
              const disabled = { value: undefined, writable: false, configurable: false };
              function disable(target, name) {
                for (let owner = Object.getPrototypeOf(target); owner; owner = Object.getPrototypeOf(owner)) {
                  if (Object.getOwnPropertyDescriptor(owner, name)) Object.defineProperty(owner, name, disabled);
                }
                Object.defineProperty(target, name, disabled);
              }
              for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'EventSource']) {
                disable(window, name);
              }
              disable(navigator, 'sendBeacon');
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
        return configuration
    }

    /// Blocks every network scheme and the legacy remote resource proxy on inline Live channels (§3.3).
    static let offlineContentRuleListJSON = """
    [
      {"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^amber-full-html-resource:"},"action":{"type":"block"}}
    ]
    """

    @MainActor
    private static var compiledOfflineRulesTask: Task<WKContentRuleList?, Never>?

    @MainActor
    static func compiledOfflineRuleList() async -> WKContentRuleList? {
        if let existing = compiledOfflineRulesTask {
            return await existing.value
        }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: offlineRuleListIdentifier,
                encodedContentRuleList: offlineContentRuleListJSON
            )
        }
        compiledOfflineRulesTask = task
        return await task.value
    }

    static func generateNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Exact blueprint §3.3 CSP with per-document cryptographic `{nonce}` and zero network access.
    static func contentSecurityPolicy(nonce: String) -> String {
        "default-src 'none'; script-src 'nonce-\(nonce)' amber-full-html:; style-src 'unsafe-inline'; img-src data: amber-full-html://live/media/; font-src data:; connect-src 'none'; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
    }

    struct ValidationOutcome: Equatable, Sendable {
        let valid: Bool
        let reason: String?
        let prepared: GenUILivePreparedDocument?
    }

    private struct BlockedPattern {
        let regex: String
        let reason: String
    }

    private static let inlineLiveBlockedPatterns: [BlockedPattern] = [
        BlockedPattern(regex: #"file://"#, reason: "file:// is forbidden in inline live widgets"),
        BlockedPattern(regex: #"content://"#, reason: "content:// is forbidden in inline live widgets"),
        BlockedPattern(regex: #"intent://"#, reason: "intent:// is forbidden in inline live widgets"),
        BlockedPattern(regex: #"amber-full-html-resource://"#, reason: "remote resource proxy is disabled in inline live widgets"),
        BlockedPattern(regex: #"\baddJavascriptInterface\b"#, reason: "native bridge access is forbidden"),
        BlockedPattern(regex: #"\bAmberWidget\b"#, reason: "legacy AmberWidget bridge is forbidden"),
        BlockedPattern(regex: #"\bwindow\.open\s*\("#, reason: "popups are forbidden"),
        BlockedPattern(regex: #"\btarget\s*=\s*(['"])_blank\1"#, reason: "new windows are forbidden"),
        BlockedPattern(regex: #"<a\b[^>]*\bdownload(?:\s|=|>)"#, reason: "downloads are forbidden"),
        BlockedPattern(regex: #"<iframe\b|<object\b|<embed\b|<base\b"#, reason: "embedded frames and base tags are forbidden"),
        BlockedPattern(regex: #"<form\b|<input\b[^>]*\btype\s*=\s*(['"])file\1"#, reason: "forms and file inputs are forbidden"),
        BlockedPattern(regex: #"<meta\b(?:"[^"]*"|'[^']*'|[^'"<>])*\bhttp-equiv\s*="#,
                       reason: "model-supplied HTTP metadata is forbidden"),
        BlockedPattern(regex: #"<link\b"#, reason: "linked resources are forbidden"),
        BlockedPattern(regex: #"\bfetch\s*\("#, reason: "network fetch is forbidden"),
        BlockedPattern(regex: #"\bXMLHttpRequest\b"#, reason: "XMLHttpRequest is forbidden"),
        BlockedPattern(regex: #"\bWebSocket\s*\("#, reason: "WebSocket is forbidden"),
        BlockedPattern(regex: #"\b(?:RTCPeerConnection|webkitRTCPeerConnection|RTCDataChannel)\b|\b(?:stuns?|turns?):"#,
                       reason: "WebRTC is forbidden"),
        BlockedPattern(regex: #"\b(?:EventSource|sendBeacon)\b"#, reason: "network event streams and beacons are forbidden"),
        BlockedPattern(regex: #"\bnavigator\.serviceWorker\b"#, reason: "service workers are forbidden"),
        BlockedPattern(regex: #"\bnavigator\.geolocation\b"#, reason: "geolocation is forbidden"),
        BlockedPattern(regex: #"\bgetUserMedia\s*\("#, reason: "camera/microphone access is forbidden"),
        BlockedPattern(regex: #"\bNotification\.requestPermission\b"#, reason: "notifications are forbidden"),
        BlockedPattern(regex: #"\bmodulepreload\b"#, reason: "module preloads are forbidden"),
        BlockedPattern(regex: #"\bjavascript\s*:"#, reason: "javascript: URLs are forbidden"),
        BlockedPattern(regex: #"<svg\b(?:(?!</svg\s*>)[\s\S])*?<script\b"#, reason: "SVG scripts are forbidden"),
        BlockedPattern(regex: #"<[a-zA-Z][^>]*\s+on[a-zA-Z]{2,24}\s*="#, reason: "inline HTML event attributes are forbidden under nonce CSP"),
        BlockedPattern(regex: #"<(?:img|image|source|video|audio|track|link)\b[^>]*(?:src|href|srcset)\s*=\s*(['"]?)\s*(?:https?:|//|blob:)"#, reason: "remote or blob media/stylesheets are forbidden in offline live widgets"),
        BlockedPattern(regex: #"url\(\s*(['"]?)\s*(?:https?:|//|blob:|amber-full-html-resource:)"#, reason: "remote CSS url() is forbidden in offline live widgets"),
        BlockedPattern(regex: #"@import\b"#, reason: "CSS @import is forbidden in offline live widgets"),
    ]

    /// Validates raw Live widget HTML against strict offline rules, rewrites bundled runtime URLs,
    /// injects per-document nonce CSP + host theme + SEP-1865 page bootstrap, and tags verified `<script>` elements.
    static func prepareInlineDocument(
        rawHTML: String,
        runtimes: [String],
        theme: GenUILiveThemeTokens,
        displayMode: String = "inline",
        channelToken: String,
        maxChars: Int = defaultMaxLiveChars
    ) -> ValidationOutcome {
        let normalizedRuntimes = normalizeRuntimes(runtimes)
        guard runtimes.allSatisfy({ normalizedRuntimes.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }) else {
            return ValidationOutcome(valid: false, reason: "unsupported_live_runtime", prepared: nil)
        }
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ValidationOutcome(valid: false, reason: "empty live html", prepared: nil)
        }
        let effectiveMaxChars = min(max(maxChars, 1_000), maxLiveBytes)
        guard trimmed.utf16.count <= effectiveMaxChars else {
            return ValidationOutcome(valid: false, reason: "live html exceeds maxWidgetCodeChars (\(effectiveMaxChars))", prepared: nil)
        }
        guard trimmed.utf8.count <= maxLiveBytes else {
            return ValidationOutcome(valid: false, reason: "live html exceeds 64 KiB cap", prepared: nil)
        }

        // Normalize allowed local runtime script URLs ONLY — never rewrite to remote proxy!
        let rewritten = IOSGuizangHtmlDeckValidator.rewriteRuntimeUrls(trimmed)

        for rule in inlineLiveBlockedPatterns {
            if rewritten.range(of: rule.regex, options: [.regularExpression, .caseInsensitive]) != nil {
                return ValidationOutcome(valid: false, reason: rule.reason, prepared: nil)
            }
        }

        // Reject any residual external http/https/wss/ftp URL outside local runtime mapping
        if let remoteRegex = try? NSRegularExpression(
            pattern: #"(?:https?|wss?|ftp)://[^\s"'<>`)]+"#,
            options: [.caseInsensitive]
        ), remoteRegex.firstMatch(in: rewritten, range: NSRange(rewritten.startIndex..., in: rewritten)) != nil {
            return ValidationOutcome(valid: false, reason: "external network URL is not allowed in offline live widget", prepared: nil)
        }

        // Validate all <script src="..."> and ES module imports against bundled local runtime allowlist
        if let scriptErr = validateScriptsAndImports(rewritten, declared: normalizedRuntimes) {
            return ValidationOutcome(valid: false, reason: scriptErr, prepared: nil)
        }

        let nonce = generateNonce()
        let csp = contentSecurityPolicy(nonce: nonce)

        // Tag every validated <script> tag with our cryptographic per-document nonce
        guard let noncedHTML = injectNonceIntoScripts(rewritten, nonce: nonce) else {
            return ValidationOutcome(valid: false, reason: "could not safely assign script nonces", prepared: nil)
        }

        // Inject bundled runtime <script> tags if declared in `runtime` and not already present
        let runtimeTags = buildMissingRuntimeScriptTags(in: noncedHTML, runtimes: normalizedRuntimes, nonce: nonce)

        let cspMeta = #"<meta http-equiv="Content-Security-Policy" content="\#(escapeAttribute(csp))">"#
        let scriptSourceMeta = #"<meta http-equiv="Content-Security-Policy" content="\#(escapeAttribute(scriptSourcePolicy))">"#
        let viewportMeta = #"<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">"#
        let themeStyle = theme.initialStyleBlock()
        let pageBootstrap = GenUIMCPAppsBridgeScript.pageWorldBootstrapHTML(
            nonce: nonce,
            channelToken: channelToken,
            displayMode: displayMode
        )

        let headInjection = """
        \(cspMeta)
        \(scriptSourceMeta)
        \(viewportMeta)
        \(themeStyle)
        \(kit)
        \(pageBootstrap)
        \(runtimeTags)
        """

        let assembled = assembleFullDocument(noncedHTML, headInjection: headInjection, displayMode: displayMode)
        return ValidationOutcome(
            valid: true,
            reason: nil,
            prepared: GenUILivePreparedDocument(
                html: assembled,
                nonce: nonce,
                contentSecurityPolicy: csp,
                baseURL: liveOriginURL,
                declaredRuntimes: normalizedRuntimes
            )
        )
    }

    static func isAllowedNavigation(
        destination: URL?,
        isMainFrame: Bool,
        shouldPerformDownload: Bool,
        navigationType: WKNavigationType,
        pendingDocumentURL: URL?
    ) -> Bool {
        guard let destination, isMainFrame, !shouldPerformDownload else {
            return false
        }
        // Only allow the host-initiated initial document load matching our controlled offline origin.
        if let pendingDocumentURL, destination == pendingDocumentURL, navigationType == .other {
            return true
        }
        return false
    }

    private static func normalizeRuntimes(_ runtimes: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for rt in runtimes {
            let clean = rt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.runtimes.contains(clean), seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        return result
    }

    private static func validateScriptsAndImports(_ html: String, declared: [String]) -> String? {
        func allows(_ url: String) -> Bool {
            declared.contains { url == "amber-full-html://runtime/\($0).min.js" }
        }
        let srcPattern = #"<script\b[^>]*\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#
        if let regex = try? NSRegularExpression(pattern: srcPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                let url = (1...3).compactMap { idx -> String? in
                    guard let range = Range(match.range(at: idx), in: html), !range.isEmpty else { return nil }
                    return String(html[range])
                }.first ?? ""
                if !allows(url) {
                    return "external script src is not an allowed local runtime: \(String(url.prefix(64)))"
                }
            }
        }
        for pattern in [#"\bimport\s*\(\s*(['"])(.*?)\1\s*\)"#, #"\bfrom\s*(['"])(.*?)\1"#] {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                    guard let range = Range(match.range(at: 2), in: html) else { continue }
                    let specifier = String(html[range])
                    if !allows(specifier) {
                        return "module import is not an allowed local runtime: \(String(specifier.prefix(64)))"
                    }
                }
            }
        }
        return nil
    }

    private static func injectNonceIntoScripts(_ html: String, nonce: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<script(?=[\t\n\f\r />])(?:"[^"]*"|'[^']*'|[^'"<>])*>"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var result = html
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { return nil }
            var tag = String(result[range])
            // Remove any model-provided nonce attribute to prevent collisions
            if let nonceAttr = try? NSRegularExpression(
                pattern: #"\s+nonce\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
                options: [.caseInsensitive]
            ) {
                tag = nonceAttr.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag), withTemplate: "")
            }
            guard let closeIdx = tag.lastIndex(of: ">") else { return nil }
            let tagged = String(tag[..<closeIdx]) + " nonce=\"\(nonce)\">"
            result.replaceSubrange(range, with: tagged)
        }
        return result
    }

    private static func buildMissingRuntimeScriptTags(in html: String, runtimes: [String], nonce: String) -> String {
        var tags: [String] = []
        for rt in runtimes {
            let url: String
            switch rt {
            case "vchart": url = "amber-full-html://runtime/vchart.min.js"
            case "three": url = IOSGuizangHtmlDeckValidator.localThreeURL
            case "lucide": url = IOSGuizangHtmlDeckValidator.localLucideURL
            case "motion": url = IOSGuizangHtmlDeckValidator.localMotionURL
            default: continue
            }
            if !html.contains(url) {
                if rt == "motion" {
                    // Motion is ESM; expose helper tag only if requested explicitly
                    continue
                }
                tags.append(#"<script nonce="\#(nonce)" src="\#(url)"></script>"#)
            }
        }
        return tags.joined(separator: "\n")
    }

    private static func assembleFullDocument(_ html: String, headInjection: String, displayMode: String) -> String {
        let lower = html.lowercased()
        var out = html
        if let headRange = out.range(of: #"<head\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            out.insert(contentsOf: "\n\(headInjection)\n", at: headRange.upperBound)
        } else if let htmlOpen = out.range(of: #"<html\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            out.insert(contentsOf: "\n<head>\n\(headInjection)\n</head>\n", at: htmlOpen.upperBound)
        } else {
            out = """
            <!DOCTYPE html>
            <html>
            <head>
            \(headInjection)
            </head>
            <body data-amber-display-mode="\(displayMode)">
            \(out)
            </body>
            </html>
            """
            return out
        }
        if lower.contains("<body") {
            if let bodyRange = out.range(of: #"<body\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
                let tag = String(out[bodyRange])
                if !tag.lowercased().contains("data-amber-display-mode"), let close = tag.lastIndex(of: ">") {
                    let updated = String(tag[..<close]) + " data-amber-display-mode=\"\(displayMode)\">"
                    out.replaceSubrange(bodyRange, with: updated)
                }
            }
        }
        return out
    }

    private static func escapeAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// MARK: - Strict Offline Local Runtime Scheme Handler (`amber-full-html://runtime/`)

final class GenUILiveRuntimeSchemeHandler: NSObject, WKURLSchemeHandler {
    private let declared: Set<String>
    private let media: GenUIMedia

    init(declared: Set<String>, media: GenUIMedia = GenUIMedia()) {
        self.declared = declared.intersection(GenUILiveSandbox.runtimes)
        self.media = media
    }

    func resource(_ request: URLRequest) -> (bytes: Data, mime: String)? {
        if let image = media.resolve(request) { return (image.bytes, image.mime) }
        guard request.httpMethod == "GET", let url = request.url,
              let name = declared.first(where: { url.absoluteString == "amber-full-html://runtime/\($0).min.js" }) else { return nil }
        let folder = name == "vchart" ? "generative-libs" : "generative-libs/guizang"
        guard let file = Bundle.main.url(forResource: name + ".min", withExtension: "js", subdirectory: folder)
            ?? Bundle.main.url(forResource: name + ".min", withExtension: "js"),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return (data, "application/javascript")
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let value = resource(task.request) else {
            if let url = task.request.url, let denied = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil) {
                task.didReceive(denied)
                task.didFinish()
            } else { task.didFailWithError(URLError(.noPermissionsToReadFile)) }
            return
        }
        let response = URLResponse(url: url, mimeType: value.mime, expectedContentLength: value.bytes.count,
                                   textEncodingName: value.mime == "application/javascript" ? "utf-8" : nil)
        task.didReceive(response)
        task.didReceive(value.bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

// MARK: - Deterministic Inline Height Policy (120ms coalescing, > 2pt delta, oscillation lock, platform caps)

struct GenUILiveHeightPolicy: Equatable, Sendable {
    static let minHeight: CGFloat = 96
    static let iosInlineMaxHeight: CGFloat = 440
    static let macInlineMaxHeight: CGFloat = 520
    static let minDeltaPoints: CGFloat = 2.0

    #if os(macOS)
    static let platformInlineMaxHeight: CGFloat = macInlineMaxHeight
    #else
    static let platformInlineMaxHeight: CGFloat = iosInlineMaxHeight
    #endif

    let maxInlineHeight: CGFloat
    private(set) var currentHeight: CGFloat
    private(set) var exceedsInlineCap: Bool = false
    private var widthBucket: Int = 0
    private var recentHeightsAtWidth: [CGFloat] = []
    private var oscillationLockedHeight: CGFloat?

    init(configuredMaxHeight: CGFloat, platformCap: CGFloat = platformInlineMaxHeight, initialHeight: CGFloat? = nil) {
        let cap = min(max(configuredMaxHeight, Self.minHeight), platformCap)
        self.maxInlineHeight = cap
        let seed = initialHeight.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 220
        self.currentHeight = min(max(seed, Self.minHeight), cap)
    }

    mutating func updateWidth(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        let bucket = Int((width / 4.0).rounded()) * 4
        if bucket != widthBucket {
            widthBucket = bucket
            recentHeightsAtWidth.removeAll()
            oscillationLockedHeight = nil
        }
    }

    /// Evaluates a reported height for the active document generation.
    /// Returns the new height to apply if it changed by > 2pt, or `nil` if rejected/ignored.
    mutating func applyReportedHeight(
        _ rawHeight: CGFloat,
        reportedGeneration: Int,
        activeGeneration: Int
    ) -> CGFloat? {
        guard reportedGeneration == activeGeneration else { return nil }
        guard rawHeight.isFinite, rawHeight > 0 else { return nil }

        let overflow = rawHeight > maxInlineHeight + 1.0
        if overflow {
            exceedsInlineCap = true
        }
        let clamped = min(max(rawHeight.rounded(.up), Self.minHeight), maxInlineHeight)

        // If already locked against same-width oscillation, only allow moving up to a larger valid value
        if let locked = oscillationLockedHeight {
            if clamped > locked + Self.minDeltaPoints {
                oscillationLockedHeight = clamped
                currentHeight = clamped
                return clamped
            }
            return nil
        }

        guard abs(clamped - currentHeight) > Self.minDeltaPoints else {
            return nil
        }

        // Detect oscillation (e.g. A -> B -> A -> B at the same width bucket) and lock to max valid value (§3.2)
        recentHeightsAtWidth.append(clamped)
        if recentHeightsAtWidth.count > 6 {
            recentHeightsAtWidth.removeFirst()
        }
        if recentHeightsAtWidth.count >= 4 {
            let tail = Array(recentHeightsAtWidth.suffix(4))
            let reversedDirectionTwice =
                ((tail[1] - tail[0]) * (tail[2] - tail[1]) < 0) &&
                ((tail[2] - tail[1]) * (tail[3] - tail[2]) < 0)
            if reversedDirectionTwice {
                let locked = tail.max() ?? clamped
                oscillationLockedHeight = locked
                exceedsInlineCap = true
                if abs(locked - currentHeight) > 0.5 {
                    currentHeight = locked
                    return locked
                }
                return nil
            }
        }

        currentHeight = clamped
        return clamped
    }
}

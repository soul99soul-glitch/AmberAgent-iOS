import Foundation
#if !AMBER_MAC_PREVIEW && canImport(Shared)
@preconcurrency import Shared
#endif

/// macOS bridge for KMP `GenerativeUiWidgetRequirement`.
struct DesktopGenerativeUiRequirement: Equatable, Sendable {
    var required: Bool
    var expectSlides: Bool = false
    var expectFullHtmlDeck: Bool = false

    init(required: Bool, expectSlides: Bool = false, expectFullHtmlDeck: Bool = false) {
        self.required = required
        self.expectSlides = expectSlides
        self.expectFullHtmlDeck = expectFullHtmlDeck
    }

    static let none = DesktopGenerativeUiRequirement(required: false)

    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    init(_ shared: GenerativeUiWidgetRequirement) {
        self.required = shared.required
        self.expectSlides = shared.expectSlides
        self.expectFullHtmlDeck = shared.expectFullHtmlDeck
    }

    var sharedValue: GenerativeUiWidgetRequirement {
        GenerativeUiWidgetRequirement(
            required: required,
            expectSlides: expectSlides,
            expectFullHtmlDeck: expectFullHtmlDeck
        )
    }
    #endif
}

struct DesktopGenerativeUiPlan: Equatable, Sendable {
    let basePrompt: String
    let routePrompt: String
    let requirement: DesktopGenerativeUiRequirement

    var systemPrompt: String {
        [basePrompt, routePrompt]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static let empty = DesktopGenerativeUiPlan(basePrompt: "", routePrompt: "", requirement: .none)
}

/// Bridges macOS `DesktopSettings.intelligentUIEnabled` and conversation turns to the shared KMP
/// `GenerativeUiSetting`, `GenerativeUiPlanner`, `GenerativeUiPromptCatalog`, and `GenerativeUiProtocol`.
enum DesktopGenerativeUiRequestPolicy {
    static let repairNoticeText = "可视化未生成完整，正在补绘，请稍候…"
    static let repairFailedText = "可视化未能生成，已保留原始回答"

    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    static var fullHtmlRendererName: String {
        GenerativeUiProtocol.shared.FULL_HTML_RENDERER
    }

    static func sharedSetting(enabled: Bool) -> GenerativeUiSetting {
        GenerativeUiSetting(
            enabled: enabled,
            maxWidgetCodeChars: 12_000,
            maxWidgetHeightDp: 720,
            enableActions: true,
            enableStructuredRenderers: true,
            enableInteractiveCharts: true,
            slidesMagazineFontPack: "playfair_inter",
            slidesSwissFontPack: "system_sans"
        )
    }

    static func widgetSettings(enabled: Bool) -> IOSGenerativeWidgetSettings {
        IOSGenerativeWidgetSettings(sharedSetting(enabled: enabled))
    }

    static func plan(
        enabled: Bool,
        messages: [DesktopMessage],
        model: DesktopModelConfiguration?,
        hasImageGenTool: Bool,
        prefersNativeUI: Bool = false
    ) -> DesktopGenerativeUiPlan {
        guard enabled else { return .empty }
        let setting = sharedSetting(enabled: true)
        let kmpMessages = plannerInputMessages(from: messages)
        guard !kmpMessages.isEmpty else { return .empty }

        let sharedRequirement = GenerativeUiPlanner.shared.widgetRequirement(
            setting: setting,
            messages: kmpMessages
        )
        let rawRoutePrompt = prefersNativeUI
            ? ""
            : GenerativeUiPlanner.shared.buildPrompt(
                setting: setting,
                messages: kmpMessages,
                hasImageGenTool: hasImageGenTool
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlainProseRoute = rawRoutePrompt.contains("Answer in normal Markdown. Do NOT create a widget")
        let previousAssistantHadWidget: Bool = {
            guard let lastUserIdx = messages.lastIndex(where: { $0.role == .user }),
                  let previousAssistant = messages[..<lastUserIdx].last(where: { $0.role == .assistant }) else {
                return false
            }
            return IOSGenerativeWidgetPayloadDetector(text: previousAssistant.plainDisplayText).mayContainPayload
        }()
        let shouldInjectCatalog = !prefersNativeUI
            && (sharedRequirement.required || !isPlainProseRoute || previousAssistantHadWidget)
        guard shouldInjectCatalog else {
            return .empty
        }
        let sharedModel = model.map { makeSharedModel($0) }
        let basePrompt = GenerativeUiPromptCatalog.shared.build(setting: setting, model: sharedModel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let routePrompt = isPlainProseRoute ? "" : rawRoutePrompt
        return DesktopGenerativeUiPlan(
            basePrompt: basePrompt,
            routePrompt: routePrompt,
            requirement: DesktopGenerativeUiRequirement(sharedRequirement)
        )
    }

    static func retryPrompt(
        requirement: DesktopGenerativeUiRequirement,
        previousIssue: String
    ) -> String {
        GenerativeUiPromptCatalog.shared.buildRetry(
            requirement: requirement.sharedValue,
            previousIssue: previousIssue
        )
    }

    private static func plannerInputMessages(from messages: [DesktopMessage]) -> [UIMessage] {
        guard let latestUser = messages.last(where: { $0.role == .user }) else { return [] }
        let text = latestUser.plainDisplayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let now = chatNowLocalDateTime()
        return [
            UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.user,
                parts: [UIMessagePart.Text(text: text, metadata: nil)],
                annotations: [],
                createdAt: now,
                finishedAt: now,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        ]
    }

    private static func makeSharedModel(_ model: DesktopModelConfiguration) -> Model {
        Model(
            modelId: model.modelID,
            displayName: model.name,
            id: KotlinUuid.companion.random(),
            type: .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [],
            outputModalities: [],
            abilities: [],
            tools: [],
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
    }
    #else
    static var fullHtmlRendererName: String {
        IOSGuizangHtmlDeckValidator.renderer
    }

    static func widgetSettings(enabled: Bool) -> IOSGenerativeWidgetSettings {
        var settings = IOSGenerativeWidgetSettings()
        settings.enabled = enabled
        return settings
    }

    static func plan(
        enabled: Bool,
        messages: [DesktopMessage],
        model: DesktopModelConfiguration?,
        hasImageGenTool: Bool,
        prefersNativeUI: Bool = false
    ) -> DesktopGenerativeUiPlan {
        .empty
    }

    static func retryPrompt(
        requirement: DesktopGenerativeUiRequirement,
        previousIssue: String
    ) -> String {
        ""
    }
    #endif

    /// Mirrors `IOSGenerativeUiRequestPolicy.widgetIssue`: verifies the assistant turn produced
    /// the required complete `show-widget` (and slide structure when `expectSlides` is required).
    static func widgetIssue(
        in turnAssistants: [DesktopMessage],
        requirement: DesktopGenerativeUiRequirement
    ) -> String? {
        guard requirement.required else { return nil }
        let text = turnAssistants
            .reversed()
            .first(where: { $0.role == .assistant })?
            .plainDisplayText ?? ""
        let settings = widgetSettings(enabled: true)
        let widgets = IOSGenerativeWidgetParser.parse(text, streaming: false).compactMap { segment -> IOSGenerativeWidget? in
            guard case .widget(let widget) = segment, widget.complete,
                  IOSGenerativeWidgetSanitizer.sanitize(widget.widgetCode, setting: settings).status == .ready else { return nil }
            return widget
        }
        guard !widgets.isEmpty else {
            return "missing required complete show-widget"
        }
        if requirement.expectFullHtmlDeck,
           !widgets.contains(where: { $0.renderer == IOSGuizangHtmlDeckValidator.renderer }) {
            return "expected renderer \"\(IOSGuizangHtmlDeckValidator.renderer)\""
        }
        if requirement.expectSlides {
            let hasSlides = widgets.contains { widget in
                if widget.renderer == IOSGuizangHtmlDeckValidator.renderer {
                    guard let spec = widget.specJson.flatMap(IOSGuizangHtmlDeckValidator.normalizeSpecJson) else { return false }
                    return IOSGuizangHtmlDeckValidator.hasSlideLikeContent(spec.html)
                }
                return !requirement.expectFullHtmlDeck && widget.renderer == "slides" && widget.specJson != nil
            }
            if !hasSlides {
                return "expected a deck widget with slide sections"
            }
        }
        return nil
    }

    static func hasUnresolvedToolCall(in messages: [DesktopMessage]) -> Bool {
        messages.contains { message in
            message.tools.contains { $0.status == .pending || $0.status == .running }
        }
    }

    static func makeRepairNoticeMessage() -> DesktopMessage {
        DesktopMessage(
            role: .assistant,
            text: repairNoticeText,
            state: .complete,
            createdAt: Date()
        )
    }

    static func isGeneratedRepairNotice(_ message: DesktopMessage, expectedID: UUID?) -> Bool {
        guard let expectedID, message.id == expectedID, message.role == .assistant else { return false }
        return message.text == repairNoticeText
    }
}

/// Offline bundle resource loader & cache for macOS `vchart` and `slides` sandbox HTMLs.
final class DesktopGenerativeSandboxHTMLCache: @unchecked Sendable {
    static let shared = DesktopGenerativeSandboxHTMLCache()

    typealias ResourceLoader = (_ name: String, _ ext: String, _ subdirectory: String) -> String?

    private let lock = NSLock()
    private let loader: ResourceLoader
    private var cachedVChartJS: String?
    private var cachedSandboxHTML: [String: String] = [:]

    init(loader: @escaping ResourceLoader = DesktopGenerativeSandboxHTMLCache.defaultResourceLoader) {
        self.loader = loader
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
                with: "builtin-fonts/PlayfairDisplay-Regular.ttf"
            )
            .replacingOccurrences(
                of: "https://amberagent.local/builtin-fonts/Inter-Regular.ttf",
                with: "builtin-fonts/Inter-Regular.ttf"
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

    static func bundleResourceURL(_ name: String, extension ext: String, subdirectory: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
            ?? Bundle.main.url(forResource: name, withExtension: ext)
    }

    private static func defaultResourceLoader(name: String, ext: String, subdirectory: String) -> String? {
        guard let url = bundleResourceURL(name, extension: ext, subdirectory: subdirectory) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

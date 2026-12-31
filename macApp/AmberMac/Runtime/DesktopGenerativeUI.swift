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

struct DesktopGenUIRunPolicy: Equatable, Sendable {
    let semanticGeneration: Bool
    let toolDirectBinding: Bool
    let liveWidgets: Bool
    var scheduledCard: ScheduledCardRun?

    init(semanticGeneration: Bool, toolDirectBinding: Bool, liveWidgets: Bool? = nil) {
        self.semanticGeneration = semanticGeneration
        self.toolDirectBinding = toolDirectBinding
        self.liveWidgets = liveWidgets ?? semanticGeneration
    }

    static let disabled = Self(semanticGeneration: false, toolDirectBinding: false, liveWidgets: false)
}

/// Bridges macOS `DesktopSettings.intelligentUIEnabled` and conversation turns to the shared KMP
/// `GenerativeUiSetting`, `GenerativeUiPlanner`, `GenerativeUiPromptCatalog`, and `GenerativeUiProtocol`.
enum DesktopGenerativeUiRequestPolicy {
    static let repairNoticeText = "可视化未生成完整，正在补绘，请稍候…"
    static let repairFailedText = "可视化未能生成，已保留原始回答"

    static func nativeRunPolicy(
        messages: [DesktopMessage],
        enabled: Bool,
        enableSemanticGeneration: Bool,
        enableToolDirectBinding: Bool,
        hasCompetingPrimarySurface: Bool,
        enableLiveWidgets: Bool = true
    ) -> DesktopGenUIRunPolicy {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        let eligible = GenerativeUiPlanner.shared.shouldOfferAutonomousNativeUi(
            setting: sharedSetting(enabled: enabled, enableLiveWidgets: enableLiveWidgets),
            messages: plannerInputMessages(from: messages),
            hasCompetingPrimarySurface: hasCompetingPrimarySurface
        )
        return DesktopGenUIRunPolicy(
            semanticGeneration: eligible && enableSemanticGeneration,
            toolDirectBinding: eligible && enableToolDirectBinding,
            liveWidgets: eligible && enableSemanticGeneration && enableLiveWidgets
        )
        #else
        return .disabled
        #endif
    }

    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    static var fullHtmlRendererName: String {
        GenerativeUiProtocol.shared.FULL_HTML_RENDERER
    }

    static func sharedSetting(
        enabled: Bool,
        enableSemanticGeneration: Bool = true,
        enableToolDirectBinding: Bool = true,
        enableLiveWidgets: Bool = true
    ) -> GenerativeUiSetting {
        GenerativeUiSetting(
            enabled: enabled,
            maxWidgetCodeChars: 12_000,
            maxWidgetHeightDp: 720,
            enableActions: true,
            enableStructuredRenderers: true,
            enableInteractiveCharts: true,
            slidesMagazineFontPack: "playfair_inter",
            slidesSwissFontPack: "system_sans",
            enableSemanticGeneration: enableSemanticGeneration,
            enableToolDirectBinding: enableToolDirectBinding,
            enableLiveWidgets: enableLiveWidgets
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
        prefersNativeUI: Bool = false,
        hasNativeUiTool: Bool = false,
        allowGenUiFence: Bool = false,
        enableSemanticGeneration: Bool = true,
        hasLiveWidgetTool: Bool = false,
        enableLiveWidgets: Bool = true
    ) -> DesktopGenerativeUiPlan {
        guard enabled else { return .empty }
        let setting = sharedSetting(
            enabled: true,
            enableSemanticGeneration: enableSemanticGeneration,
            enableLiveWidgets: enableLiveWidgets
        )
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
                hasImageGenTool: hasImageGenTool,
                hasNativeUiTool: hasNativeUiTool,
                allowGenUiFence: allowGenUiFence,
                hasCompetingPrimarySurface: sharedRequirement.required,
                hasLiveWidgetTool: hasLiveWidgetTool,
                allowLiveFence: allowGenUiFence && enableLiveWidgets
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlainProseRoute = rawRoutePrompt.contains("Answer in normal Markdown")
            || (!hasImageGenTool && !hasNativeUiTool && !hasLiveWidgetTool && !allowGenUiFence
                && rawRoutePrompt.contains("Decide autonomously whether normal Markdown"))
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
        // Only inject heavy show-widget SVG/slides catalog when visual route or previous widget needs it;
        // autonomous Native v2 turns stay lean with just the short v2 route guidance (§4.1).
        let needsLegacyVisualCatalog = sharedRequirement.required || previousAssistantHadWidget
            || !rawRoutePrompt.contains("**Amber Native UI v2**")
        let basePrompt = needsLegacyVisualCatalog
            ? GenerativeUiPromptCatalog.shared.build(setting: setting, model: sharedModel)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let routePrompt = isPlainProseRoute ? "" : DesktopGenUIWave2Runtime.guidance(
            rawRoutePrompt, nativeTool: hasNativeUiTool, liveTool: hasLiveWidgetTool, fence: allowGenUiFence)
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
        prefersNativeUI: Bool = false,
        hasNativeUiTool: Bool = false,
        allowGenUiFence: Bool = false,
        enableSemanticGeneration: Bool = true,
        hasLiveWidgetTool: Bool = false,
        enableLiveWidgets: Bool = true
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

/// macOS Wave 2 GenUI runtime bridge:
/// - Derives `render_native_ui` tool declaration from KMP `GenUiCatalog`
/// - Runs `render_native_ui` and trusted local direct-binding (`plugin__apple_schedule__list_events`,
///   `todo_list`, `search_web` with structured `DesktopSearchHit`s) under `GenUiTurnArbiter`
/// - Persists `amber.genui.event` and terminal `genui` fences through KMP `DesktopProviderBridge`
///   so `canonicalJSON` and SQLite storage stay 100% zero-DDL synchronized.
enum DesktopGenUIWave2Runtime {
    static let platformName = "macos"

    static let renderNativeUiDeclaration: DesktopToolDeclaration = {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        let schema = GenUiCatalog.shared.renderNativeUiToolSchemaJson()
        #else
        let schema = #"{"type":"object","properties":{"fallback":{"type":"string"},"nodes":{"type":"array"},"data":{"type":"object"}},"required":["fallback","nodes","data"],"additionalProperties":false}"#
        #endif
        return DesktopToolDeclaration(
            name: GenUINativeSurface.renderNativeToolName,
            description: "Render one native interactive decision, comparison, or parameter-tuning card inline in chat. Only use when the user benefits from choosing, comparing, or adjusting inputs; never use for casual chat, simple facts, or progress indicators.",
            parametersJSON: schema21(schema, live: false),
            needsApproval: false
        )
    }()

    static let renderLiveWidgetDeclaration: DesktopToolDeclaration = {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        let schema = GenUiCatalog.shared.renderLiveWidgetToolSchemaJson()
        #else
        let schema = #"{"type":"object","properties":{"fallback":{"type":"string"},"html":{"type":"string"},"runtime":{"type":"array","items":{"type":"string"}}},"required":["fallback","html"],"additionalProperties":false}"#
        #endif
        return DesktopToolDeclaration(
            name: GenUINativeSurface.renderLiveToolName,
            description: "Render one strictly offline inline interactive live widget (advanced charts, physics, canvas drag, or 3D) ONLY when native controls cannot express it.",
            parametersJSON: schema21(schema, live: true),
            needsApproval: false
        )
    }()

    static func searchStructuredJSON(query: String, hits: [DesktopSearchHit]) -> String? {
        let items: [[String: Any]] = hits.map { hit in
            let host = URL(string: hit.url)?.host ?? hit.sourceService ?? ""
            return [
                "title": hit.title,
                "url": hit.url,
                "source": host,
                "snippet": hit.snippet
            ]
        }
        let payload: [String: Any] = [
            "ok": true,
            "query": query,
            "results": items
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func extractEventReceipts(from message: DesktopMessage) -> [GenUINativeEventReceipt] {
        guard message.role == .user else { return [] }
        var receipts: [GenUINativeEventReceipt] = []
        for part in message.parts {
            if let raw = part.genUiEventJSON, let parsed = GenUINativeEventReceipt.decode(from: raw) {
                receipts.append(parsed)
            }
        }
        if !receipts.isEmpty { return receipts }
        guard let canonicalJSON = message.canonicalJSON,
              canonicalJSON.contains(GenUINativeSurface.eventMetadataKey),
              let data = canonicalJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = root["parts"] as? [[String: Any]] else {
            return []
        }
        for part in parts {
            guard let metadata = part["metadata"] as? [String: Any],
                  let rawObj = metadata[GenUINativeSurface.eventMetadataKey] else { continue }
            if let str = rawObj as? String, let parsed = GenUINativeEventReceipt.decode(from: str) {
                receipts.append(parsed)
            } else if let encoded = try? JSONSerialization.data(withJSONObject: rawObj),
                      let parsed = try? JSONDecoder().decode(GenUINativeEventReceipt.self, from: encoded) {
                receipts.append(parsed)
            }
        }
        return receipts
    }

    static func userMessageWithGenUiEvent(
        id: UUID,
        text: String,
        eventJSON: String
    ) throws -> DesktopMessage {
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        let encoded = try DesktopProviderBridge.shared.userMessageWithGenUiEvent(
            id: id.uuidString.lowercased(),
            text: text,
            eventJSON: eventJSON
        )
        var msg = try JSONDecoder().decode(DesktopMessage.self, from: Data(encoded.utf8))
        msg.createdAt = msg.createdAt ?? Date()
        return msg
        #else
        return DesktopMessage(
            id: id,
            role: .user,
            text: text,
            state: .complete,
            parts: [.text(text, genUiEventJSON: eventJSON)],
            createdAt: Date()
        )
        #endif
    }

    static func finalizeAssistantGenUIFences(
        in message: DesktopMessage,
        succeeded: Bool,
        enabled: Bool,
        allowLiveFence: Bool = true
    ) -> DesktopMessage {
        guard message.role == .assistant else { return message }
        let containsFence = message.text.contains("genui")
            || message.parts.contains { $0.text?.contains("genui") == true }
        let needsSurfaceRemoval = !succeeded
            && message.canonicalJSON?.contains(GenUINativeSurface.metadataKey) == true
        guard containsFence || needsSurfaceRemoval else { return message }
        if succeeded, enabled, containsFence, let result = message.publishingGenUIFence(allowLive: allowLiveFence) {
            return result
        }
        #if !AMBER_MAC_PREVIEW && canImport(Shared)
        guard let encoded = try? JSONEncoder().encode(message),
              let updatedJSON = try? DesktopProviderBridge.shared.finalizeGenUiFenceInMessage(
                messageJSON: String(decoding: encoded, as: UTF8.self),
                surfaceIdPrefix: "mac_fence_\(message.id.uuidString.prefix(8).lowercased())",
                succeeded: succeeded,
                allowFence: enabled,
                allowLiveFence: allowLiveFence,
                maxLiveChars: 28_000
              ),
              let decoded = try? JSONDecoder().decode(DesktopMessage.self, from: Data(updatedJSON.utf8)),
              decoded.canonicalJSON != message.canonicalJSON else {
            return message
        }
        var updated = message
        updated.text = decoded.text
        updated.parts = decoded.parts
        updated.tools = decoded.tools
        updated.canonicalJSON = decoded.canonicalJSON
        updated.estimatedTokens = nil
        return updated
        #else
        return message
        #endif
    }

    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    static func executeRenderNativeUITool(
        arguments: String,
        toolCallID: String,
        sourceMessageID: String,
        enabled: Bool,
        arbiter: GenUiTurnArbiter?, scheduled: ScheduledCardRun? = nil
    ) -> IOSAgentToolOutcome {
        if let scheduled { return scheduled.render(arguments, callID: toolCallID, allowSnapshot: enabled) }
        guard enabled else {
            return .failed("disabled: Native UI generation is disabled in settings.")
        }
        let surfaceID = "mac_native_\(toolCallID)"
        if let arbiter {
            let decision = arbiter.reserve(
                kind: .nativeUi,
                sourceId: toolCallID,
                candidateSurfaceId: surfaceID
            )
            if decision.alreadyHandled {
                return .failed(GenUINativeBridgeClient.alreadyHandledReason)
            }
            if !decision.granted {
                return .failed("deferred: Another interactive card is being prepared for this turn.")
            }
        }
        let normalized = GenUINativeBridgeClient.normalizeRenderNativeTool(
            toolInputJson: arguments,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID
        )
        guard let surface = normalized.surface, let surfaceJSON = surface.toJSONString() else {
            arbiter?.releaseOrDegrade(sourceId: toolCallID)
            return .failed(normalized.failureReason ?? "surface_serialization_failed: The card could not be saved.")
        }
        arbiter?.markShown(
            kind: .nativeUi,
            sourceId: toolCallID,
            shownSurfaceId: surface.surfaceId,
            shownRevision: Int32(surface.revision)
        )
        let merged = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: surface.fallback, metadata: nil),
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return .filledParts([merged])
    }

    static func executeRenderLiveWidgetTool(
        arguments: String,
        toolCallID: String,
        sourceMessageID: String,
        enabled: Bool,
        arbiter: GenUiTurnArbiter?,
        maxLiveChars: Int = 28_000
    ) -> IOSAgentToolOutcome {
        guard enabled else {
            return .failed("disabled: Inline live widgets are disabled in settings.")
        }
        let surfaceID = "mac_live_\(toolCallID)"
        if let arbiter {
            let decision = arbiter.reserve(
                kind: .liveWidget,
                sourceId: toolCallID,
                candidateSurfaceId: surfaceID
            )
            if decision.alreadyHandled {
                return .failed(GenUINativeBridgeClient.alreadyHandledReason)
            }
            if !decision.granted {
                return .failed("deferred: Another interactive card is being prepared for this turn.")
            }
        }
        let normalized = GenUINativeBridgeClient.normalizeRenderLiveTool(
            toolInputJson: arguments,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID,
            maxLiveChars: maxLiveChars
        )
        guard let surface = normalized.surface, let surfaceJSON = surface.toJSONString() else {
            arbiter?.releaseOrDegrade(sourceId: toolCallID)
            return .failed(normalized.failureReason ?? "surface_serialization_failed: The card could not be saved.")
        }
        arbiter?.markShown(
            kind: .liveWidget,
            sourceId: toolCallID,
            shownSurfaceId: surface.surfaceId,
            shownRevision: Int32(surface.revision)
        )
        let merged = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: surface.fallback, metadata: nil),
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return .filledParts([merged])
    }

    static func attachDirectBoundSurfaceIfEligible(
        toolName: String,
        rawStructuredJSON: String,
        userPrompt: String,
        existingParts: [UIMessagePart],
        toolCallID: String,
        sourceMessageID: String,
        enabled: Bool,
        arbiter: GenUiTurnArbiter?
    ) -> [UIMessagePart] {
        guard enabled else { return existingParts }
        guard GenUiToolDirectBinder.shared.isDirectBindableTool(toolName: toolName, platform: platformName) else {
            return existingParts
        }
        let surfaceID = "mac_bind_\(toolCallID)"
        guard let surface = GenUINativeBridgeClient.bindDirectToolResult(
            toolName: toolName,
            platform: platformName,
            rawJsonOutput: rawStructuredJSON,
            userPrompt: userPrompt,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID,
            enabled: true
        ), let surfaceJSON = surface.toJSONString() else {
            return existingParts
        }
        if let arbiter {
            let decision = arbiter.markShown(
                kind: .toolDirectBinding,
                sourceId: toolCallID,
                shownSurfaceId: surface.surfaceId,
                shownRevision: Int32(surface.revision)
            )
            guard decision.granted else { return existingParts }
        }
        if let textIdx = existingParts.firstIndex(where: { $0 is UIMessagePart.Text }),
           let textPart = existingParts[textIdx] as? UIMessagePart.Text {
            var next = existingParts
            next[textIdx] = IosToolOutputJsonBridge.shared.mergeTextMetadata(
                part: textPart,
                updates: [GenUINativeSurface.metadataKey: surfaceJSON]
            )
            return next
        }
        let fallbackPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: surface.fallback, metadata: nil),
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return existingParts + [fallbackPart]
    }
    #endif
}

extension DesktopGenUIWave2Runtime {
    static func guidance(_ route: String, nativeTool: Bool, liveTool: Bool, fence: Bool) -> String {
        guard let marker = route.range(of: "**Amber Native UI v2**") else { return route }
        let guidance = route[marker.upperBound...]
        var lines = [String(route[..<marker.upperBound]), "先简述结论，简单问题用正文，每轮至多一张卡，克制排版。"]
        if nativeTool && guidance.contains("render_native_ui") || fence && guidance.contains("mode\":\"native") {
            lines.append(nativeTool ? "优先 render_native_ui，先给 fallback、data，再按根到叶写 nodes。" :
                "独占行 genui JSONL，首行 {\"v\":2,\"op\":\"open\",\"mode\":\"native\",\"fallback\":\"摘要\"}，patch ops 仅改 /nodes/id、/data/key、/computed/key，最后 {\"op\":\"seal\"}。")
            lines.append("""
            root 为根。\(GenUICompiler.primitives.joined(separator: " "))。样式仅 tone/emphasis/variant/icon，勿用色码。媒体 mediaRef=image1（本轮首图）。
            输入绑定 /data/key，只读可绑定 /computed/key。computed 可写 "price * qty"，visibleWhen、disabledWhen 可写 "qty >= 2"。ActionBar 仅 submit/ask/reset，显式 fields。
            """)
        }
        if liveTool && guidance.contains("render_live_widget") || fence && guidance.contains("mode\":\"live") {
            lines.append("""
            高级图表、物理或 3D 才用 \(liveTool ? "render_live_widget" : "genui mode=live，patch /live/html 和 /live/runtime 后 seal")。仅离线 HTML，禁外网和事件属性。runtime 按需声明 three/motion/lucide/vchart。
            用 .a-shell .a-card .a-row .a-kpi .a-btn .a-inline-only .a-fullscreen-only，图片 <img src="mediaRef:image1">。
            """)
        }
        if let tail = guidance.range(of: "Never put show-widget") {
            lines.append(String(guidance[tail.lowerBound...]))
        }
        return lines.joined(separator: "\n")
    }

    static func schema21(_ raw: String, live: Bool) -> String {
        typealias Object = [String: Any]
        guard var root = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
              var props = root["properties"] as? Object else { return raw }
        func choice(_ values: [String]) -> Object { ["type":"string","enum":values] }
        if live {
            props["runtime"] = ["type":"array","items":choice(GenUICompiler.runtimes)]
            props["html"] = ["type":"string","minLength":1,"maxLength":28_000,
                             "description":"Offline HTML with Amber .a-* classes. Use mediaRef:image1 for the first turn image."]
        } else if var nodes = props["nodes"] as? Object {
            var item = nodes["items"] as? Object ?? [:]
            var fields = item["properties"] as? Object ?? [:]
            fields["type"] = choice(GenUICompiler.primitives)
            fields["kind"] = choice(GenUICompiler.charts)
            for (key, values) in GenUICompiler.styles { fields[key] = choice(values) }
            for name in ["visibleWhen","disabledWhen"] {
                fields[name] = ["anyOf":[["type":"string"],["type":"object"]]]
            }
            for name in ["multiSelect","defaultExpanded","showValues"] { fields[name] = ["type":"boolean"] }
            for name in ["style","mediaRef","caption"] { fields[name] = ["type":"string"] }
            fields["aspectRatio"] = props["aspectRatio"]
            fields["items"] = ["type":"array","items":["type":"object","properties":[
                "label":["type":"string"], "tone":choice(GenUICompiler.styles["tone"] ?? []), "icon":choice(GenUICompiler.symbols.keys.sorted())], "required":["label"]]]
            if var options = fields["options"] as? Object, var option = options["items"] as? Object,
               var attributes = option["properties"] as? Object {
                attributes["icon"] = fields["icon"]
                attributes["detail"] = ["type":"string"]
                option["properties"] = attributes
                options["items"] = option
                fields["options"] = options
            }
            item["properties"] = fields
            nodes["items"] = item
            props["nodes"] = nodes
            props["computed"] = ["type":"object","description":"Expressions or {fn,args}/{ref}. " + GenUIFormula.operators.joined(separator: ",")]
        }
        root["properties"] = props
        guard let bytes = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return raw }
        return String(decoding: bytes, as: UTF8.self)
    }
}

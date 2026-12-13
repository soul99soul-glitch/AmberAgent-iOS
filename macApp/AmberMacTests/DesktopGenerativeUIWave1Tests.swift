import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopGenerativeUIWave1Tests: XCTestCase {
    private final class ScriptedProvider: DesktopTextProvider {
        var runs: [DesktopGeneration] = []
        var requests: [[DesktopMessage]] = []

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            let run = DesktopGeneration()
            runs.append(run)
            requests.append(messages)
            return run
        }
    }

    private func makeWorkspace() throws -> (DesktopWorkspace, ScriptedProvider) {
        let suite = "amber.genui.wave1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = settings.selectedProvider!
        config.name = "TestProvider"
        config.modelID = "gemini-4-neon"
        try settings.saveProvider(config, apiKey: "test-key")
        let conversation = DesktopConversation(title: "GenUI Wave 1")
        let provider = ScriptedProvider()
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: provider,
            initialConversations: [conversation]
        )
        return (workspace, provider)
    }

    // MARK: - 1. KMP Shared Planning & Protocol Linkage

    func testKMPPlannerAndPromptCatalogLinkageOnMacOS() {
        let diagramMessages = [DesktopMessage(role: .user, text: "帮我画一个微服务架构流程图")]
        let diagramPlan = DesktopGenerativeUiRequestPolicy.plan(
            enabled: true,
            messages: diagramMessages,
            model: nil,
            hasImageGenTool: false
        )
        XCTAssertTrue(diagramPlan.requirement.required)
        XCTAssertFalse(diagramPlan.requirement.expectSlides)
        XCTAssertTrue(diagramPlan.basePrompt.contains("show-widget"))
        XCTAssertTrue(diagramPlan.routePrompt.contains("Generative UI Planner"))

        let slidesMessages = [DesktopMessage(role: .user, text: "帮我做一份 5 页产品发布 PPT 幻灯片")]
        let slidesPlan = DesktopGenerativeUiRequestPolicy.plan(
            enabled: true,
            messages: slidesMessages,
            model: nil,
            hasImageGenTool: false
        )
        XCTAssertTrue(slidesPlan.requirement.required)
        XCTAssertTrue(slidesPlan.requirement.expectSlides)
        XCTAssertTrue(slidesPlan.requirement.expectFullHtmlDeck)

        let proseMessages = [DesktopMessage(role: .user, text: "今天天气怎么样")]
        let prosePlan = DesktopGenerativeUiRequestPolicy.plan(
            enabled: true,
            messages: proseMessages,
            model: nil,
            hasImageGenTool: false
        )
        XCTAssertFalse(prosePlan.requirement.required)
        XCTAssertTrue(prosePlan.systemPrompt.isEmpty, "Casual prose should not bloat system prompt")

        let nativePreferred = DesktopGenerativeUiRequestPolicy.plan(
            enabled: true,
            messages: diagramMessages,
            model: nil,
            hasImageGenTool: false,
            prefersNativeUI: true
        )
        XCTAssertFalse(nativePreferred.requirement.required)
        XCTAssertEqual(DesktopGenerativeUiRequestPolicy.fullHtmlRendererName, "full_html")
    }

    // MARK: - 2. Bundled Offline Assets, Parsing, Sanitization & Theme Sync

    func testBundledOfflineGenerativeLibsAndAllShowWidgetVariants() throws {
        // Verify bundled offline runtime assets exist in Amber.app Resources/generative-libs/
        let vchartHTML = DesktopGenerativeSandboxHTMLCache.shared.sandboxHTML(for: "vchart")
        XCTAssertNotNil(vchartHTML)
        XCTAssertTrue(vchartHTML?.contains("__renderChart") == true)
        XCTAssertFalse(vchartHTML?.contains(#"<script src="./vchart.min.js"></script>"#) == true)

        let slidesHTML = DesktopGenerativeSandboxHTMLCache.shared.sandboxHTML(for: "slides")
        XCTAssertNotNil(slidesHTML)
        XCTAssertTrue(slidesHTML?.contains("__renderSlides") == true)

        for asset in [IOSGuizangHtmlDeckValidator.RuntimeAsset.motion, .lucide, .three] {
            let data = DesktopFullHTMLRuntimeSchemeHandler.defaultLookup(asset)
            XCTAssertNotNil(data, "Missing bundled asset: \(asset.resourceName).js")
            XCTAssertGreaterThan(data?.count ?? 0, 1_000)
        }

        // Parse & sanitize SVG, chart, vchart, slides, and full_html (synced or local)
        let svgPayload = """
        这是流程概览：
        ```show-widget
        {"title":"流程","widget_code":"<svg width=\\"100%\\" viewBox=\\"0 0 680 180\\" xmlns=\\"http://www.w3.org/2000/svg\\"><rect x=\\"24\\" y=\\"24\\" width=\\"632\\" height=\\"132\\" rx=\\"12\\" fill=\\"#fff\\"/><text x=\\"48\\" y=\\"96\\" font-size=\\"18\\">处理链路节点一到节点二</text></svg>","actions":[{"id":"detail","label":"展开细节","instruction":"解释关键节点"}]}
        ```
        """
        let svgSegments = IOSGenerativeWidgetParser.parse(svgPayload, streaming: false)
        let svgWidget = svgSegments.compactMap { segment -> IOSGenerativeWidget? in
            if case .widget(let widget) = segment { return widget }
            return nil
        }.first
        XCTAssertNotNil(svgWidget)
        XCTAssertEqual(svgWidget?.actions.count, 1)
        let sanitizedSVG = IOSGenerativeWidgetSanitizer.sanitize(svgWidget?.widgetCode ?? "")
        XCTAssertEqual(sanitizedSVG.status, .ready)

        let chartPayload = """
        ```show-widget
        {"title":"周访问量","renderer":"chart","spec":{"type":"bar","x":["Mon","Tue"],"series":[{"name":"Visits","data":[12,24]}]}}
        ```
        """
        let chartWidget = IOSGenerativeWidgetParser.parse(chartPayload, streaming: false).compactMap { segment -> IOSGenerativeWidget? in
            if case .widget(let w) = segment { return w }
            return nil
        }.first
        XCTAssertEqual(chartWidget?.renderer, "chart")
        XCTAssertEqual(IOSGenerativeWidgetSanitizer.sanitize(chartWidget?.widgetCode ?? "").status, .ready)

        let fullHtmlSpec = #"{"html":"<!DOCTYPE html><html><head><script src=\"https://amberagent.local/full-html/lucide.min.js\"></script></head><body><div id=\"deck\"><section class=\"slide\"><h1>Slide 1</h1></section></div></body></html>","allowRemoteImages":true,"allowRemoteFonts":true}"#
        let deck = try XCTUnwrap(IOSGuizangHtmlDeckValidator.normalizeSpecJson(fullHtmlSpec))
        XCTAssertTrue(IOSGuizangHtmlDeckValidator.validateDeck(deck).valid)
        let offlineHTML = IOSGuizangHtmlDeckValidator.prepareRuntimeHtml(deck, allowRemoteProxy: false)
        XCTAssertTrue(offlineHTML.contains("amber-full-html://runtime/lucide.min.js"))
        XCTAssertFalse(offlineHTML.contains("amber-full-html-resource:"), "Mac inline/offline path must not allow remote resource proxy")

        let darkReceiver = DesktopWidgetWebHTMLBuilder.receiverHTML(interactive: false, isDark: true)
        let lightReceiver = DesktopWidgetWebHTMLBuilder.receiverHTML(interactive: false, isDark: false)
        XCTAssertTrue(darkReceiver.contains("color-scheme: dark"))
        XCTAssertTrue(darkReceiver.contains("--amber-paper: #161512"))
        XCTAssertTrue(lightReceiver.contains("color-scheme: light"))
        XCTAssertTrue(lightReceiver.contains("--amber-paper: #FAF8F3"))
    }

    // MARK: - 3. Terminal Single-Round Repair Guard (Retry Once, Keep Draft, Cancel Never Retries)

    func testTerminalRepairGuardRetriesOnceAndRemovesNoticeOnSuccess() throws {
        let (workspace, provider) = try makeWorkspace()
        workspace.draft = "帮我画一个订单状态流转流程图"
        workspace.send()
        XCTAssertEqual(provider.runs.count, 1)

        // First round omits required show-widget -> should trigger exactly one repair round.
        workspace.apply([
            .snapshot(text: "订单会依次经过创建、支付、发货、完成四个阶段。", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: []),
            .complete
        ])
        XCTAssertEqual(provider.runs.count, 2, "Missing required widget must trigger one repair round")
        let messagesDuringRepair = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertTrue(messagesDuringRepair.contains { $0.text.contains("订单会依次经过创建") }, "Original draft must stay preserved")
        XCTAssertTrue(messagesDuringRepair.contains { $0.text == DesktopGenerativeUiRequestPolicy.repairNoticeText })

        let repairedWidgetText = """
        ```show-widget
        {"title":"订单流程","widget_code":"<svg width=\\"100%\\" viewBox=\\"0 0 680 180\\" xmlns=\\"http://www.w3.org/2000/svg\\"><rect x=\\"24\\" y=\\"24\\" width=\\"632\\" height=\\"132\\" rx=\\"12\\" fill=\\"#fff\\"/><text x=\\"48\\" y=\\"96\\" font-size=\\"18\\">订单创建到发货与完成全流程</text></svg>"}
        ```
        """
        workspace.apply([
            .snapshot(text: repairedWidgetText, reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: []),
            .complete
        ])
        XCTAssertEqual(provider.runs.count, 2, "Must not start a third round after success")
        let finalMessages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertFalse(finalMessages.contains { $0.text == DesktopGenerativeUiRequestPolicy.repairNoticeText }, "Transient notice must be removed on repair success")
        XCTAssertEqual(finalMessages.last?.state, .complete)
    }

    func testTerminalRepairGuardStopsAfterSecondFailureAndMarksFailed() throws {
        let (workspace, provider) = try makeWorkspace()
        workspace.draft = "画一个架构图"
        workspace.send()
        XCTAssertEqual(provider.runs.count, 1)

        workspace.apply([
            .snapshot(text: "这里先文字说明一下架构。", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: []),
            .complete
        ])
        XCTAssertEqual(provider.runs.count, 2)

        // Second round also fails to emit a valid widget -> no third round, neutral failure note, .failed state.
        workspace.apply([
            .snapshot(text: "依然只输出了文字说明。", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: []),
            .complete
        ])
        XCTAssertEqual(provider.runs.count, 2, "Must never retry more than once")
        let finalMessages = try XCTUnwrap(workspace.selectedConversation?.messages)
        XCTAssertTrue(finalMessages.contains { $0.text == DesktopGenerativeUiRequestPolicy.repairFailedText })
        XCTAssertFalse(finalMessages.contains { $0.text == DesktopGenerativeUiRequestPolicy.repairNoticeText })
        XCTAssertEqual(finalMessages.last?.state, .failed)
    }

    func testTerminalRepairGuardDoesNotRetryOnCancel() throws {
        let (workspace, provider) = try makeWorkspace()
        workspace.draft = "画一个系统流程图"
        workspace.send()
        XCTAssertEqual(provider.runs.count, 1)

        workspace.apply([
            .snapshot(text: "部分回答", reasoning: "", canonicalJSON: nil, unsupportedPartCount: 0, tools: []),
            .cancelled
        ])
        XCTAssertEqual(provider.runs.count, 1, "Cancelled turns must never trigger repair retry")
    }

    // MARK: - 4. macOS Segmented Mode Whitelisted GenUI Fence Passthrough

    func testSegmentedPolicyPassthroughForWhitelistedGenUIFencesAndRejectionOfOthers() {
        // 1. Cross-chunk split opening tag must NOT trigger before newline
        let splitOpening = "先看结论\n```show-"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: splitOpening, isStreaming: true),
            "先看结论"
        )

        // 2. Completed whitelisted opening fence streams live before closing fence (including single-line JSON SVG)
        let streamingSVG = "先看结论 🎯\r\n```show-widget\r\n{\"title\":\"图\",\"widget_code\":\"<svg width=\\\"100%\\\" viewBox=\\\"0 0 680 180\\\"><rect"
        let livePrefix = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: streamingSVG, isStreaming: true)
        XCTAssertEqual(livePrefix, streamingSVG, "show-widget should passthrough live before closing fence")

        // 3. Partial closing backticks at tail are held back until confirmed
        let partialClose = streamingSVG + "\"/></svg>\"}\n``"
        let heldPrefix = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: partialClose, isStreaming: true)
        XCTAssertFalse(heldPrefix.hasSuffix("``"), "Potential closing fence ticks must not flash into preview")

        // 4. Closing fence commits once and subsequent prose returns to buffered segmented commit
        let afterClose = streamingSVG + "\"/></svg>\"}\n```\n后续未完成的正文"
        let closedPrefix = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: afterClose, isStreaming: true)
        XCTAssertTrue(closedPrefix.hasSuffix("\n```"))
        XCTAssertFalse(closedPrefix.contains("后续未完成的正文"))

        // 5. `task-ui` also streams live before closing
        let streamingTaskUI = "请先选一个：\n```task-ui\n{\"version\":1,\"card_id\":\"c1\",\"kind\":\"decision\""
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: streamingTaskUI, isStreaming: true),
            streamingTaskUI
        )

        // 6. `genui` v2 JSONL commits preceding prose and isolates raw fence even when flushTextImmediately == true
        let streamingGenUI = "预算总计 1820 元。\n```genui\n{\"v\":2,\"op\":\"open\",\"mode\":\"native\",\"fallback\":\"共1820元\"}\n"
        let genUIDecision = DesktopSegmentedMarkdownCommitPolicy.evaluate(
            in: streamingGenUI,
            isStreaming: true,
            flushTextImmediately: true
        )
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.slicedPrefix(of: streamingGenUI, utf16Count: genUIDecision.committedUTF16Count),
            "预算总计 1820 元。"
        )
        XCTAssertEqual(genUIDecision.activeGenUIFence?.tag, .genui)
        XCTAssertTrue(genUIDecision.hasIsolatedGenUIFence)

        // 7. Ordinary code fences (swift/json/html), nested fences inside 4-backtick markdown, math blocks,
        //    and 4-space indented fences must NEVER trigger passthrough.
        let ordinaryJSON = "数据如下：\n```json\n{\"a\":1}\n"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: ordinaryJSON, isStreaming: true),
            "数据如下："
        )

        let nestedMarkdown = "示例：\n````markdown\n```show-widget\n{\"title\":\"nested\"}\n```\n"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: nestedMarkdown, isStreaming: true),
            "示例："
        )

        let insideMath = "公式：\n$$\n```show-widget\n{\"title\":\"math\"}\n"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: insideMath, isStreaming: true),
            "公式："
        )

        let indentedFence = "说明：\n\n    ```show-widget\n    {\"title\":\"indented\"}\n"
        let indentedPrefix = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: indentedFence, isStreaming: true)
        XCTAssertFalse(indentedPrefix.contains("indented"))
    }
}

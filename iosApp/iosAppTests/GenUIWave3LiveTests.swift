import SwiftUI
import XCTest
@preconcurrency import WebKit
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class GenUIWave3LiveTests: XCTestCase {

    // MARK: - 1. iOS Pool Sub-Cap (Total 4 / Interactive Live <= 2), 2s Offscreen Grace, Memory Warning & Crash Guard

    func testIOSWidgetPreviewPoolEnforcesTotalFourAndInteractiveLiveTwoCap() async throws {
        let pool = IOSWidgetPreviewPool(offscreenGraceNanoseconds: 60_000_000)
        let staticA = MockIOSClient(isInteractiveLive: false)
        let staticB = MockIOSClient(isInteractiveLive: false)
        let live1 = MockIOSClient(isInteractiveLive: true)
        let live2 = MockIOSClient(isInteractiveLive: true)
        let live3 = MockIOSClient(isInteractiveLive: true)
        let staticC = MockIOSClient(isInteractiveLive: false)

        // Mount 2 static + 2 interactive Live -> total 4, Live 2
        pool.request(staticA)
        pool.request(staticB)
        pool.request(live1)
        pool.request(live2)
        XCTAssertEqual(pool.residentCount, 4)
        XCTAssertEqual(pool.interactiveLiveResidentCount, 2)

        // Protect both Live cards -> 3rd Live card waits on readable placeholder without spawning a 3rd Live WebView
        live1.isActive = true
        live2.isActive = true
        pool.request(live3)
        XCTAssertFalse(live3.live)
        XCTAssertEqual(pool.interactiveLiveResidentCount, 2)
        XCTAssertNil(live1.pendingSnapshot)
        XCTAssertNil(live2.pendingSnapshot)

        // Meanwhile a non-Live card can still displace an idle static card without starving behind blocked live3
        pool.request(staticC)
        XCTAssertNotNil(staticA.pendingSnapshot)
        staticA.finishSnapshot(UIImage())
        XCTAssertFalse(staticA.live)
        XCTAssertTrue(staticC.live)
        XCTAssertEqual(pool.residentCount, 4)
        XCTAssertEqual(pool.interactiveLiveResidentCount, 2)

        // Release protection on live1 -> live3 immediately evicts live1 and takes its Live slot
        live1.isActive = false
        pool.reconcile()
        XCTAssertNotNil(live1.pendingSnapshot)
        live1.finishSnapshot(UIImage())
        XCTAssertFalse(live1.live)
        XCTAssertTrue(live3.live)
        XCTAssertEqual(pool.interactiveLiveResidentCount, 2)

        // Offscreen grace timer freezes invisible idle Live card
        live3.isVisible = false
        pool.reconcile()
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertNotNil(live3.pendingSnapshot)
        live3.finishSnapshot(UIImage())
        XCTAssertFalse(live3.live)
        XCTAssertEqual(pool.interactiveLiveResidentCount, 1)
    }

    // MARK: - 2. Offline Nonce CSP, SEP-1865 Bridge & Native Receipt Submission

    func testOfflineSandboxNonceCSPAndBridgePolicyOnIOS() async {
        let theme = GenUILiveThemeTokens.current(isDark: true)
        let html = "<!DOCTYPE html><body><canvas id=\"g\"></canvas><script>const a=1;</script></body>"
        let prepared = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: html,
            runtimes: ["three"],
            theme: theme,
            channelToken: "ios-tok"
        )
        XCTAssertTrue(prepared.valid)
        let doc = try! XCTUnwrap(prepared.prepared)
        XCTAssertTrue(doc.contentSecurityPolicy.contains("script-src 'nonce-\(doc.nonce)' amber-full-html:"))
        XCTAssertTrue(doc.contentSecurityPolicy.contains("connect-src 'none'"))
        XCTAssertTrue(doc.html.contains("touch-action: pan-y"))
        XCTAssertFalse(doc.html.contains("amber-full-html-resource://"))

        // Reject remote proxy & inline event handlers
        let badProxy = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: "<!DOCTYPE html><body><img src=\"amber-full-html-resource://image/123\"></body>",
            runtimes: [],
            theme: theme,
            channelToken: "ios-tok"
        )
        XCTAssertFalse(badProxy.valid)

        let customSizeHTML = "<p>" + String(repeating: "x", count: 12_100) + "</p>"
        XCTAssertFalse(GenUILiveSandbox.prepareInlineDocument(
            rawHTML: customSizeHTML, runtimes: [], theme: theme, channelToken: "ios-tok", maxChars: 12_000
        ).valid)
        XCTAssertTrue(GenUILiveSandbox.prepareInlineDocument(
            rawHTML: customSizeHTML, runtimes: [], theme: theme, channelToken: "ios-tok", maxChars: 13_000
        ).valid)

        // SEP-1865 bridge handshake + tools/call denial + ui/message -> GenUINativeHost receipt submission
        let ctx = GenUIMCPHostContext(
            theme: theme,
            viewportWidth: 375,
            safeAreaTop: 44,
            safeAreaBottom: 34,
            displayMode: .inline,
            platform: "ios",
            surfaceID: "ios_live_1",
            revision: 1
        )
        let bridge = GenUIMCPAppsBridgeController(
            sessionID: "conv-ios",
            surfaceID: "ios_live_1",
            revision: 1,
            hostContext: ctx
        )
        let wv = WKWebView(frame: .zero)
        let gen = bridge.beginGeneration(for: wv)

        var pendingConfirmation: GenUIMCPPendingMessageConfirmation?
        bridge.callbacks.onMessageRequested = {
            pendingConfirmation = $0
            return true
        }

        let initReply = bridge.handleInboundMessage(
            ["jsonrpc": "2.0", "id": 1, "method": "ui/initialize",
             "params": ["protocolVersion": GenUIMCPAppsBridgeScript.protocolVersion]],
            fromGeneration: gen
        )
        XCTAssertNil(((initReply?["result"] as? [String: Any])?["hostCapabilities"] as? [String: Any])?["tools/call"])
        _ = bridge.handleInboundMessage(
            ["jsonrpc": "2.0", "method": "ui/notifications/initialized", "params": [:]],
            fromGeneration: gen
        )
        XCTAssertTrue(bridge.isInitializedForActiveGeneration)

        let denied = bridge.handleInboundMessage(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "calendar_events_list"]],
            fromGeneration: gen
        )
        XCTAssertEqual((denied?["error"] as? [String: Any])?["code"] as? Int, -32001)

        _ = bridge.handleInboundMessage(
            ["jsonrpc": "2.0", "id": 3, "method": "ui/message", "params": ["text": "按当前参数生成对比方案"]],
            fromGeneration: gen
        )
        let confirmation = try! XCTUnwrap(pendingConfirmation)
        XCTAssertEqual(confirmation.text, "按当前参数生成对比方案")

        // Confirmed ui/message reuses Wave 2 GenUINativeHost submission loop
        var capturedText: String?
        let store = IOSIntelligentUIStateStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("genui-w3-\(UUID().uuidString).json"))
        let host = GenUINativeHost(stateStore: store) { _, _, _, text in
            capturedText = text
            return .started
        }
        let surface = GenUINativeSurface(
            surfaceId: "ios_live_1",
            mode: "live",
            fallback: "模拟器摘要",
            live: GenUILivePayload(html: html, runtime: ["three"])
        )
        let source = GenUINativeSource(
            conversationID: "conv-ios",
            branchNodeID: "main",
            messageID: "msg-1",
            surfaceID: "ios_live_1",
            revision: 1
        )
        let receipt = GenUINativeEventReceipt(
            eventId: "live_ev_1",
            surfaceId: "ios_live_1",
            revision: 1,
            sourceMessageId: "msg-1",
            action: "ask"
        )
        let submitResult = await host.submitLiveMessage(
            source: source,
            surface: surface,
            receipt: receipt,
            naturalText: confirmation.text
        )
        XCTAssertEqual(submitResult, .started)
        XCTAssertEqual(capturedText, "按当前参数生成对比方案")
    }

    // MARK: - 3. Historical Row Height Dirty Marking Never Dirties Neighbor Rows or Global Generation

    func testHistoricalRowLiveHeightChangeOnlyMarksOwningRowDirty() {
        let targetRowID = "hist-live-row-\(UUID().uuidString)"
        let neighborRowID = "hist-neighbor-row-\(UUID().uuidString)"
        let globalBefore = ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting()
        let targetBefore = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID)
        let neighborBefore = ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID)

        var policy = GenUILiveHeightPolicy(configuredMaxHeight: 720, platformCap: 440, initialHeight: 200)
        XCTAssertEqual(policy.maxInlineHeight, 440)
        if let next = policy.applyReportedHeight(320, reportedGeneration: 1, activeGeneration: 1) {
            ChatTimelineRowLayoutInvalidation.markRowDirty(targetRowID, remeasureOnChildUpdate: true)
            XCTAssertEqual(next, 320)
        } else {
            XCTFail("Expected height update")
        }

        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(targetRowID), targetBefore + 1)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.rowGenerationForTesting(neighborRowID), neighborBefore, "Neighbor row generation must stay untouched")
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.unscopedGenerationForTesting(), globalBefore, "Global invalidation must not fire for scoped row dirtying")
    }

    // MARK: - 4. WebContent Crash Recovers Once From Host State Then Stops Without Infinite Loop

    func testWebContentCrashRecoversOnceThenDegradesToFallbackWithoutLoop() async throws {
        let theme = GenUILiveThemeTokens.current(isDark: false)
        let cfg = GenUILiveWebHostConfiguration(
            surfaceID: "crash_live_1",
            revision: 1,
            sessionID: "s_crash",
            html: "<!DOCTYPE html><body><div id=\"a\">ok</div></body>",
            runtimes: [],
            fallback: "崩溃后保留的摘要",
            theme: theme,
            isVisible: true,
            isProtected: false,
            maxInlineHeight: 440,
            reloadNonce: 0
        )
        var terminalCrashMessages: [String] = []
        let host = GenUILiveIOSHostView(
            configuration: cfg,
            onMeasuredHeight: { _, _, _ in },
            onRequestDisplayMode: { _ in .inline },
            onMessageConfirmation: { _ in false },
            onTerminalCrash: { msg in terminalCrashMessages.append(msg) }
        )
        defer { host.close() }
        let initialView = try XCTUnwrap(host.subviews.compactMap { $0 as? WKWebView }.first)
        host.webViewWebContentProcessDidTerminate(initialView)
        XCTAssertTrue(terminalCrashMessages.isEmpty)
        let recoveredView = try XCTUnwrap(host.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertFalse(initialView === recoveredView)
        // The new production WebView must negotiate over its newly installed relay.
        let fallback = try XCTUnwrap(host.subviews.compactMap { $0 as? UILabel }.first)
        for _ in 0..<100 where !fallback.isHidden {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(fallback.isHidden)
        host.webViewWebContentProcessDidTerminate(initialView)
        XCTAssertTrue(terminalCrashMessages.isEmpty)
        host.webViewWebContentProcessDidTerminate(recoveredView)
        XCTAssertEqual(terminalCrashMessages.count, 1)
    }

    func testFullscreenReturnsSameLiveSlotAndInlineFocus() async throws {
        let pool = IOSWidgetPreviewPool()
        let inline = GenUILiveIOSHostView(
            configuration: GenUILiveWebHostConfiguration(
                surfaceID: "fullscreen", revision: 1, sessionID: UUID().uuidString,
                html: #"<button id="control">Focus</button><button id="other">Other</button><canvas id="chart"></canvas>"#,
                runtimes: [], fallback: "Focus", theme: .current(isDark: false),
                isVisible: true, isProtected: false, maxInlineHeight: 440, reloadNonce: 0
            ),
            pool: pool, onMeasuredHeight: { _, _, _ in }, onRequestDisplayMode: { $0 },
            onMessageConfirmation: { _ in false }, onTerminalCrash: { XCTFail($0) }
        )
        defer { inline.close() }
        inline.frame = CGRect(x: 0, y: 0, width: 320, height: 210)
        let fullscreen = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 750))
        let presentation = GenUILivePresentation()
        presentation.bind(inline)
        let webView = try XCTUnwrap(inline.subviews.compactMap { $0 as? WKWebView }.first)
        let placeholder = try XCTUnwrap(inline.subviews.compactMap { $0 as? UILabel }.first)
        for _ in 0..<100 where !placeholder.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(placeholder.isHidden)
        _ = try await webView.evaluateJavaScript("document.querySelector('#control').focus(); document.querySelector('#chart').sample = 78;")
        XCTAssertEqual(pool.interactiveLiveResidentCount, 1)

        presentation.present(in: fullscreen)
        XCTAssertTrue(webView.superview === fullscreen)
        XCTAssertEqual(webView.frame.size, fullscreen.bounds.size)
        XCTAssertEqual(inline.frame.height, 210)
        XCTAssertTrue(webView.scrollView.isScrollEnabled)
        pool.handleMemoryWarning()
        XCTAssertEqual(pool.residentCount, 1)
        _ = try await webView.evaluateJavaScript("document.querySelector('#other').focus();")
        let expandedFocus = try await webView.evaluateJavaScript("document.activeElement.id") as? String
        XCTAssertEqual(expandedFocus, "other")

        presentation.dismissFullscreen(from: fullscreen)
        presentation.restoreInlineFocus()
        XCTAssertTrue(webView.superview === inline)
        XCTAssertEqual(webView.frame.height, 210)
        XCTAssertFalse(webView.scrollView.isScrollEnabled)
        XCTAssertEqual(pool.residentCount, 1)
        let focus = try await webView.evaluateJavaScript("document.activeElement.id") as? String
        XCTAssertEqual(focus, "control")
        let canvasState = try await webView.evaluateJavaScript("document.querySelector('#chart').sample") as? Int
        XCTAssertEqual(canvasState, 78)
    }

    // MARK: - 5. iOS `render_live_widget` Tool Execution & `enableLiveWidgets` Degradation Switch

    func testIOSRenderLiveWidgetToolRespectsDegradationSwitchAndTurnArbiter() {
        let args = #"{"fallback":"三维旋转分子模型","initialHeight":300,"html":"<!DOCTYPE html><body><canvas id=\"c\"></canvas><script>const x=1;</script></body>","runtime":["three"]}"#
        let arbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "c1", branchNodeId: "main", triggeringUserMessageId: "u1"),
            initialCheckpoint: nil
        )
        let disabledSetting = GenerativeUiSetting(
            enabled: true, maxWidgetCodeChars: 12_000, maxWidgetHeightDp: 720,
            enableActions: true, enableStructuredRenderers: true, enableInteractiveCharts: true,
            slidesMagazineFontPack: "source-han-serif-sc-regular", slidesSwissFontPack: "source-han-sans-sc-regular",
            enableSemanticGeneration: true, enableToolDirectBinding: true, enableLiveWidgets: false
        )
        let disabledOut = IOSGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args, toolCallID: "tc_off", sourceMessageID: "m1",
            setting: disabledSetting, arbiter: arbiter
        )
        guard case .failed(let disabledReason) = disabledOut else { return XCTFail("Disabled live tool must fail") }
        XCTAssertTrue(disabledReason.contains("disabled"))

        let enabledSetting = GenerativeUiSetting(
            enabled: true, maxWidgetCodeChars: 12_000, maxWidgetHeightDp: 720,
            enableActions: true, enableStructuredRenderers: true, enableInteractiveCharts: true,
            slidesMagazineFontPack: "source-han-serif-sc-regular", slidesSwissFontPack: "source-han-sans-sc-regular",
            enableSemanticGeneration: true, enableToolDirectBinding: true, enableLiveWidgets: true
        )
        let invalidOut = IOSGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args.replacingOccurrences(of: "const x=1;", with: "fetch('https://example.com');"),
            toolCallID: "tc_invalid", sourceMessageID: "m1", setting: enabledSetting, arbiter: arbiter
        )
        guard case .failed(let invalidReason) = invalidOut else { return XCTFail("Network access must fail validation") }
        XCTAssertTrue(invalidReason.contains("live_forbidden_"))
        XCTAssertTrue(invalidReason.contains("html"))

        let liveOut = IOSGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args, toolCallID: "tc_live", sourceMessageID: "m1",
            setting: enabledSetting, arbiter: arbiter
        )
        guard case .filledParts(let parts) = liveOut else { return XCTFail("Valid offline widget must produce a card") }
        let textPart = parts.first as? UIMessagePart.Text
        XCTAssertEqual(textPart?.text, "三维旋转分子模型")
        let surfaceJSON = textPart.flatMap { IOSGenUIWave2Runtime.textSurfaceJSON(in: $0) }
        let decoded = surfaceJSON.flatMap { GenUINativeSurface.decodeValidated(from: $0) }
        XCTAssertEqual(decoded?.mode, "live")
        XCTAssertEqual(decoded?.live?.runtime, ["three"])
    }
}

@MainActor
private final class MockIOSClient: IOSWidgetPreviewClient {
    let isInteractiveLive: Bool
    var live = false
    var isActive = false
    var isVisible = true
    var canSnapshot: Bool { live }
    var pendingSnapshot: (@MainActor (UIImage?) -> Void)?

    init(isInteractiveLive: Bool) {
        self.isInteractiveLive = isInteractiveLive
    }

    func mount() {
        live = true
    }

    func captureSnapshot(_ completion: @escaping @MainActor (UIImage?) -> Void) {
        pendingSnapshot = completion
    }

    func finishSnapshot(_ image: UIImage?) {
        let cb = pendingSnapshot
        pendingSnapshot = nil
        cb?(image)
    }

    func suspend(with image: UIImage) {
        live = false
    }
}

import AppKit
import Network
import XCTest
@preconcurrency import WebKit
@testable import AmberMac
#if !AMBER_MAC_PREVIEW && canImport(Shared)
@preconcurrency import Shared
#endif

@MainActor
final class DesktopGenerativeUIWave3Tests: XCTestCase {

    // MARK: - 1. DesktopWidgetWebPool (4-slot cap, LRU, protection, 2s offscreen grace, memory pressure, snapshot failure)

    func testDesktopWidgetWebPoolEnforcesFourSlotCapProtectionLRUAndSnapshotFailure() {
        let pool = DesktopWidgetWebPool(offscreenGraceNanoseconds: 60_000_000_000)
        let cards = (0..<6).map { _ in MockDesktopPoolClient() }
        cards[1].isActive = true // protected (focused/expanded/streaming/pending receipt)

        // First 4 mount immediately
        for idx in 0..<4 { pool.request(cards[idx]) }
        XCTAssertEqual(pool.residentCount, 4)
        XCTAssertEqual(cards.filter(\.live).count, 4)

        // Request 5th -> starts snapshot on LRU victim cards[0]; slot remains occupied while capturing
        pool.request(cards[4])
        XCTAssertNotNil(cards[0].pendingSnapshot)
        XCTAssertFalse(cards[4].live)
        XCTAssertEqual(pool.residentCount, 4)

        // Re-focusing cards[0] during snapshot cancels eviction of cards[0] and skips protected cards[1] -> moves to cards[2]
        pool.request(cards[0])
        cards[0].finishSnapshot(NSImage(size: NSSize(width: 100, height: 100)))
        XCTAssertTrue(cards[0].live)
        XCTAssertNil(cards[1].pendingSnapshot)
        XCTAssertNotNil(cards[2].pendingSnapshot)

        // Snapshot failure on cards[2] keeps cards[2] alive and tries next evictable cards[3]
        cards[2].finishSnapshot(nil)
        XCTAssertTrue(cards[2].live)
        XCTAssertNotNil(cards[3].pendingSnapshot)

        // Successful snapshot on cards[3] frees slot and mounts cards[4]
        cards[3].finishSnapshot(NSImage(size: NSSize(width: 100, height: 100)))
        XCTAssertFalse(cards[3].live)
        XCTAssertTrue(cards[4].live)
        XCTAssertEqual(pool.residentCount, 4)

        // When all 4 residents are protected, 6th card stays waiting without spawning a 5th WebView
        for c in [cards[0], cards[1], cards[2], cards[4]] { c.isActive = true }
        pool.request(cards[5])
        XCTAssertFalse(cards[5].live)
        XCTAssertEqual(pool.residentCount, 4)
        XCTAssertEqual(pool.waitingCount, 1)
    }

    func testDesktopWidgetWebPoolOffscreenGraceAndMemoryPressureEviction() async throws {
        let pool = DesktopWidgetWebPool(offscreenGraceNanoseconds: 60_000_000) // 60ms for deterministic fast test
        let visible = MockDesktopPoolClient()
        let offscreen = MockDesktopPoolClient()
        let protectedOffscreen = MockDesktopPoolClient()
        protectedOffscreen.isVisible = false
        protectedOffscreen.isActive = true

        pool.request(visible)
        pool.request(offscreen)
        pool.request(protectedOffscreen)
        XCTAssertEqual(pool.residentCount, 3)

        // Mark `offscreen` not visible -> grace timer fires -> requests snapshot & evicts
        offscreen.isVisible = false
        pool.reconcile()
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertNotNil(offscreen.pendingSnapshot)
        XCTAssertNil(protectedOffscreen.pendingSnapshot)
        offscreen.finishSnapshot(NSImage(size: NSSize(width: 64, height: 64)))
        XCTAssertFalse(offscreen.live)
        XCTAssertTrue(visible.live)
        XCTAssertTrue(protectedOffscreen.live)

        // Memory pressure evicts idle visible resident while keeping protected resident alive
        pool.handleMemoryPressure()
        XCTAssertNotNil(visible.pendingSnapshot)
        visible.finishSnapshot(NSImage(size: NSSize(width: 64, height: 64)))
        XCTAssertFalse(visible.live)
        XCTAssertTrue(protectedOffscreen.live)
    }

    // MARK: - 2. Offline Sandbox, Random Nonce CSP & Zero-Network Enforcement

    func testOfflineSandboxGeneratesUniqueNonceCSPAndBlocksNetworkOrUnsafeConstructs() {
        let theme = GenUILiveThemeTokens.current(isDark: false)
        let validHTML = """
        <!DOCTYPE html>
        <html><body><canvas id="c"></canvas><script>const x = 1;</script></body></html>
        """

        let prep1 = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: validHTML,
            runtimes: ["three"],
            theme: theme,
            channelToken: "tok1"
        )
        let prep2 = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: validHTML,
            runtimes: ["three"],
            theme: theme,
            channelToken: "tok2"
        )
        XCTAssertTrue(prep1.valid)
        XCTAssertTrue(prep2.valid)
        let doc1 = try! XCTUnwrap(prep1.prepared)
        let doc2 = try! XCTUnwrap(prep2.prepared)
        XCTAssertNotEqual(doc1.nonce, doc2.nonce, "Each document must receive a fresh cryptographic nonce")
        XCTAssertEqual(
            doc1.contentSecurityPolicy,
            "default-src 'none'; script-src 'nonce-\(doc1.nonce)' amber-full-html:; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
        )
        XCTAssertTrue(doc1.html.contains("nonce=\"\(doc1.nonce)\""))
        XCTAssertTrue(doc1.html.contains("amber-full-html://runtime/three.min.js"))
        XCTAssertFalse(doc1.html.contains("amber-full-html-resource://"))

        // Reject external URLs, remote proxy, inline event attributes, fetch, iframes, popups, base tags
        let blockedSamples: [String] = [
            "<!DOCTYPE html><body><img src=\"https://example.com/a.png\"></body>",
            "<!DOCTYPE html><body><img src=\"amber-full-html-resource://image/abc\"></body>",
            "<!DOCTYPE html><body><button onclick=\"doIt()\">Run</button></body>",
            "<!DOCTYPE html><body><script>fetch('https://example.com')</script></body>",
            "<!DOCTYPE html><body><base href=\"https://evil.test/\"></body>",
            "<!DOCTYPE html><body><iframe src=\"about:blank\"></iframe></body>",
            "<!DOCTYPE html><body><a href=\"#\" download>dl</a></body>",
            "<!DOCTYPE html><body><script src=\"https://cdn.example.com/lib.js\"></script></body>",
            "<!DOCTYPE html><body><style>@import url('https://fonts.googleapis.com/css');</style></body>",
            "<script>const peer = RTCPeerConnection;</script>",
            "<script>const peer = webkitRTCPeerConnection;</script>",
            "<script>const channel = RTCDataChannel;</script>",
            "<script>const beacon = navigator.sendBeacon;</script>",
            "<script>const eventStream = EventSource;</script>",
        ]
        for bad in blockedSamples {
            let res = GenUILiveSandbox.prepareInlineDocument(
                rawHTML: bad,
                runtimes: [],
                theme: theme,
                channelToken: "tok"
            )
            XCTAssertFalse(res.valid, "Offline sandbox must reject: \(bad)")
            XCTAssertNil(res.prepared)
        }

        // Navigation delegate policy: only initial controlled offline document allowed
        XCTAssertTrue(GenUILiveSandbox.isAllowedNavigation(
            destination: GenUILiveSandbox.liveOriginURL,
            isMainFrame: true,
            shouldPerformDownload: false,
            navigationType: .other,
            pendingDocumentURL: GenUILiveSandbox.liveOriginURL
        ))
        XCTAssertFalse(GenUILiveSandbox.isAllowedNavigation(
            destination: URL(string: "https://example.com")!,
            isMainFrame: true,
            shouldPerformDownload: false,
            navigationType: .linkActivated,
            pendingDocumentURL: nil
        ))
        XCTAssertFalse(GenUILiveSandbox.isAllowedNavigation(
            destination: GenUILiveSandbox.liveOriginURL,
            isMainFrame: true,
            shouldPerformDownload: true,
            navigationType: .other,
            pendingDocumentURL: GenUILiveSandbox.liveOriginURL
        ))
    }

    // MARK: - 3. MCP Apps SEP-1865 Bridge Handshake, Generation Guard, Capability Denial

    func testMCPAppsBridgeHandshakeGenerationValidationAndToolsCallDenial() {
        let hostCtx = GenUIMCPHostContext(
            theme: GenUILiveThemeTokens.current(isDark: false),
            viewportWidth: 520,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            displayMode: .inline,
            platform: "macos",
            surfaceID: "mac_live_1",
            revision: 1
        )
        let bridge = GenUIMCPAppsBridgeController(
            sessionID: "conv_1",
            surfaceID: "mac_live_1",
            revision: 1,
            hostContext: hostCtx
        )
        let wv = WKWebView(frame: .zero)
        let gen1 = bridge.beginGeneration(for: wv)

        var initializedCount = 0
        var lastDisplayMode: GenUIMCPDisplayMode = .inline
        var lastConfirmation: GenUIMCPPendingMessageConfirmation?
        var lastSize: CGFloat?

        bridge.callbacks.onInitialized = { initializedCount += 1 }
        bridge.callbacks.onSizeChanged = { h, _ in lastSize = h }
        bridge.callbacks.onRequestDisplayMode = { mode in
            lastDisplayMode = mode
            return mode
        }
        bridge.callbacks.onMessageRequested = { confirmation in
            lastConfirmation = confirmation
            return true
        }

        let readyNotification: [String: Any] = ["jsonrpc": "2.0", "method": "ui/notifications/initialized"]
        XCTAssertNil(bridge.handleInboundMessage(readyNotification, fromGeneration: gen1))
        XCTAssertFalse(bridge.isInitializedForActiveGeneration)

        // 1. ui/initialize returns negotiated capabilities WITHOUT tools/call
        let initReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "ui/initialize",
            "params": ["protocolVersion": "2026-01-26"]
        ], fromGeneration: gen1)
        let initResult = initReply?["result"] as? [String: Any]
        let hostCaps = initResult?["hostCapabilities"] as? [String: Any]
        XCTAssertNotNil(initResult)
        XCTAssertNil(hostCaps?["tools/call"], "tools/call must NOT be declared in hostCapabilities")
        XCTAssertFalse(bridge.isInitializedForActiveGeneration)
        let earlyMessage = bridge.handleInboundMessage([
            "jsonrpc": "2.0", "id": 20, "method": "ui/message", "params": ["text": "示例消息"]
        ], fromGeneration: gen1)
        XCTAssertEqual((earlyMessage?["error"] as? [String: Any])?["code"] as? Int, -32001)
        XCTAssertNil(lastConfirmation)

        // Duplicate request ID rejected (at-most-once completion)
        let dupReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "ui/initialize",
            "params": [:]
        ], fromGeneration: gen1)
        XCTAssertEqual((dupReply?["error"] as? [String: Any])?["code"] as? Int, -32600)

        // 2. ui/notifications/initialized returns nil (notification has no RPC reply) and marks ready
        let notifReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "method": "ui/notifications/initialized",
            "params": [:]
        ], fromGeneration: gen1)
        XCTAssertNil(notifReply)
        XCTAssertTrue(bridge.isInitializedForActiveGeneration)
        XCTAssertNil(bridge.handleInboundMessage(readyNotification, fromGeneration: gen1))
        XCTAssertEqual(initializedCount, 1)

        // 3. tools/call denied by policy (-32001)
        let toolsCallReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "terminal_exec", "arguments": [:]]
        ], fromGeneration: gen1)
        XCTAssertEqual((toolsCallReply?["error"] as? [String: Any])?["code"] as? Int, -32001)

        // 4. Unknown method -> -32601; invalid display mode -> -32602
        let unknownReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "ui/nonexistent",
            "params": [:]
        ], fromGeneration: gen1)
        XCTAssertEqual((unknownReply?["error"] as? [String: Any])?["code"] as? Int, -32601)

        let badModeReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "ui/request-display-mode",
            "params": ["mode": "pip"]
        ], fromGeneration: gen1)
        XCTAssertEqual((badModeReply?["error"] as? [String: Any])?["code"] as? Int, -32602)

        // 5. Valid display mode fullscreen & inline roundtrip
        let fsReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "ui/request-display-mode",
            "params": ["mode": "fullscreen"]
        ], fromGeneration: gen1)
        XCTAssertEqual((fsReply?["result"] as? [String: Any])?["mode"] as? String, "fullscreen")
        XCTAssertEqual(lastDisplayMode, .fullscreen)

        // 6. ui/update-model-context filters forbidden keys and stages locally
        let ctxReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 6,
            "method": "ui/update-model-context",
            "params": ["content": ["angle": 45, "count": 1, "enabled": true, "token": "secret", "__proto__": "bad"]]
        ], fromGeneration: gen1)
        XCTAssertEqual((ctxReply?["result"] as? [String: Any])?["accepted"] as? Bool, true)
        XCTAssertEqual(bridge.stagedModelContext["angle"], .double(45))
        XCTAssertEqual(bridge.stagedModelContext["count"], .double(1))
        XCTAssertEqual(bridge.stagedModelContext["enabled"], .bool(true))
        XCTAssertNil(bridge.stagedModelContext["token"])
        XCTAssertNil(bridge.stagedModelContext["__proto__"])

        // 7. ui/message produces pending native confirmation (never silent send)
        let msgReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 7,
            "method": "ui/message",
            "params": ["role": "user", "content": ["type": "text", "text": "按 45° 角继续推演"]]
        ], fromGeneration: gen1)
        XCTAssertEqual((msgReply?["result"] as? [String: Any])?["status"] as? String, "pending_user_confirmation")
        XCTAssertEqual(lastConfirmation?.text, "按 45° 角继续推演")

        bridge.callbacks.onMessageRequested = { _ in false }
        let unavailable = bridge.handleInboundMessage([
            "jsonrpc": "2.0", "id": 21, "method": "ui/message", "params": ["text": "示例消息"]
        ], fromGeneration: gen1)
        XCTAssertEqual((unavailable?["error"] as? [String: Any])?["code"] as? Int, -32001)

        // 8. Size change accepted for active generation, rejected for stale generation
        _ = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "method": "ui/notifications/size-changed",
            "params": ["height": 340]
        ], fromGeneration: gen1)
        XCTAssertEqual(lastSize, 340)

        let gen2 = bridge.beginGeneration(for: wv)
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertTrue(bridge.stagedModelContext.isEmpty)
        XCTAssertFalse(bridge.isInitializedForActiveGeneration)
        let staleReply = bridge.handleInboundMessage([
            "jsonrpc": "2.0",
            "id": 8,
            "method": "ui/request-display-mode",
            "params": ["mode": "inline"]
        ], fromGeneration: gen1)
        XCTAssertEqual((staleReply?["error"] as? [String: Any])?["code"] as? Int, -32002)
        XCTAssertEqual(lastDisplayMode, .fullscreen, "Stale generation must not apply business side effects")
    }

    // MARK: - 4. Live WKWebView Theme Hot-Swap & State Export/Restore Without Reload

    func testLiveWKWebViewThemeHotSwapPreservesSliderAndExportsRestoresState() async throws {
        let lightTheme = GenUILiveThemeTokens.current(isDark: false)
        let darkTheme = GenUILiveThemeTokens.current(isDark: true)
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <input id="gain" type="range" min="0" max="100" value="30" />
          <div id="themeLog">light</div>
          <script>
            window.policyReadyAtFirstScript = window.networkAPIsLockedAtDocumentStart === true;
            window.addEventListener('amber:theme-change', function(e) {
              document.getElementById('themeLog').textContent = e.detail.theme;
            });
            window.exportState = function() {
              return { gain: Number(document.getElementById('gain').value) };
            };
            window.restoreState = function(s) {
              if (s && typeof s.gain === 'number') {
                document.getElementById('gain').value = String(s.gain);
              }
            };
          </script>
        </body>
        </html>
        """
        let channelToken = GenUILiveSandbox.generateNonce()
        let prepared = try XCTUnwrap(GenUILiveSandbox.prepareInlineDocument(
            rawHTML: html,
            runtimes: ["lucide"],
            theme: lightTheme,
            channelToken: channelToken
        ).prepared)

        let hostCtx = GenUIMCPHostContext(
            theme: lightTheme,
            viewportWidth: 480,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            displayMode: .inline,
            platform: "macos",
            surfaceID: "hot_swap_1",
            revision: 1
        )
        let bridge = GenUIMCPAppsBridgeController(
            sessionID: "s1",
            surfaceID: "hot_swap_1",
            revision: 1,
            hostContext: hostCtx
        )
        let config = GenUILiveSandbox.makeWebViewConfiguration(runtimes: prepared.declaredRuntimes)
        config.userContentController.addUserScript(WKUserScript(source: """
            (() => {
              const locked = (owner, key) => {
                const descriptor = Object.getOwnPropertyDescriptor(owner, key);
                return descriptor && descriptor.value === undefined && !descriptor.writable && !descriptor.configurable;
              };
              window.networkAPIsLockedAtDocumentStart = ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'EventSource']
                .every(key => locked(window, key)) && locked(navigator, 'sendBeacon')
                && locked(Navigator.prototype, 'sendBeacon');
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        config.userContentController.addScriptMessageHandler(
            bridge,
            contentWorld: .defaultClient,
            name: GenUIMCPAppsBridgeScript.handlerName
        )
        config.userContentController.addUserScript(
            GenUIMCPAppsBridgeScript.defaultClientRelayUserScript(channelToken: channelToken)
        )

        let webView = DesktopScrollForwardingWKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 240), configuration: config)
        _ = bridge.beginGeneration(for: webView)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: prepared.baseURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: prepared.responseHeaders
        ))
        // Verify the simulated HTTP response's CSP independently of the fallback meta elements.
        let responseHTML = prepared.html.replacingOccurrences(
            of: #"<meta http-equiv="Content-Security-Policy"[^>]*>"#,
            with: "",
            options: .regularExpression
        )
        webView.loadSimulatedRequest(
            URLRequest(url: prepared.baseURL),
            response: response,
            responseData: Data(responseHTML.utf8)
        )

        // Wait for SEP-1865 handshake to complete over the two-world postMessage relay
        try await waitUntil { bridge.isInitializedForActiveGeneration }
        let lockedAtStart = try await webView.evaluateJavaScript("window.policyReadyAtFirstScript") as? Bool
        XCTAssertEqual(lockedAtStart, true)
        let runtimeLoaded = try await webView.evaluateJavaScript("typeof window.lucide === 'object'") as? Bool
        XCTAssertEqual(runtimeLoaded, true)
        let result = try await webView.evaluateJavaScript("""
            const sample = document.createElement('script');
            sample.textContent = 'document.body.dataset.scriptRan = "yes"';
            document.body.appendChild(sample);
            const button = document.createElement('button');
            button.setAttribute('onclick', 'document.body.dataset.handlerRan = "yes"');
            document.body.appendChild(button);
            button.click();
            Boolean(document.body.dataset.scriptRan || document.body.dataset.handlerRan);
            """) as? Bool
        XCTAssertEqual(result, false)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters, on: .any)
        defer { listener.cancel() }
        var acceptedConnections = 0
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { acceptedConnections += 1 }
            connection.cancel()
        }
        listener.start(queue: .main)
        try await waitUntil("assigned loopback port") { (listener.port?.rawValue ?? 0) > 0 }
        let listenerPort = try XCTUnwrap(listener.port)
        let control = NWConnection(host: "127.0.0.1", port: listenerPort, using: .tcp)
        defer { control.cancel() }
        control.start(queue: .main)
        try await waitUntil("loopback control connection") { acceptedConnections == 1 }
        let port = listenerPort.rawValue
        let blockedAPIs = try await webView.evaluateJavaScript("""
            window.cspViolations = [];
            document.addEventListener('securitypolicyviolation', event => cspViolations.push(event.effectiveDirective));
            const loopback = 'https://127.0.0.1:\(port)/';
            fetch(loopback + 'fetch').catch(() => {});
            const xhr = new XMLHttpRequest();
            xhr.open('GET', loopback + 'xhr');
            xhr.send();
            try { new WebSocket('wss://127.0.0.1:\(port)/socket'); } catch (_) {}
            const sampleImage = document.createElement('img');
            sampleImage.src = loopback + 'image.png';
            document.body.appendChild(sampleImage);
            const sampleFont = new FontFace('Sample', 'url(' + loopback + 'font.woff2)');
            sampleFont.load().catch(() => {});
            const sampleStyle = document.createElement('style');
            sampleStyle.textContent = '@import url(' + loopback + 'style.css);';
            document.head.appendChild(sampleStyle);
            if (typeof navigator.sendBeacon === 'function') navigator.sendBeacon(loopback + 'beacon');
            if (typeof EventSource === 'function') new EventSource(loopback + 'events').close();
            [typeof RTCPeerConnection, typeof webkitRTCPeerConnection, typeof RTCDataChannel,
             typeof navigator.sendBeacon, typeof EventSource, self.origin];
            """) as? [String]
        XCTAssertEqual(blockedAPIs, ["undefined", "undefined", "undefined", "undefined", "undefined", "null"])
        var violations: [String] = []
        try await waitUntil("CSP categories") {
            violations = (try? await webView.evaluateJavaScript("window.cspViolations")) as? [String] ?? []
            return violations.contains("connect-src") && violations.contains("img-src") && violations.contains("font-src")
                && violations.contains(where: { $0.hasPrefix("style-src") })
        }
        XCTAssertGreaterThanOrEqual(violations.filter { $0 == "connect-src" }.count, 2, "\(violations)")

        // Mutate slider to 78, then hot-swap to dark theme WITHOUT reloading document
        _ = try await webView.evaluateJavaScript("document.getElementById('gain').value = '78';")
        var darkCtx = hostCtx
        darkCtx.theme = darkTheme
        bridge.updateHostContext(darkCtx)

        try await waitUntil {
            (try? await webView.evaluateJavaScript("document.getElementById('themeLog').textContent")) as? String == "dark"
        }
        let preservedSlider = try await webView.evaluateJavaScript("document.getElementById('gain').value") as? String
        XCTAssertEqual(preservedSlider, "78", "Theme hot-swap must NOT reload the document or reset slider state")
        let bgVar = try await webView.evaluateJavaScript("getComputedStyle(document.documentElement).getPropertyValue('--bg').trim()") as? String
        XCTAssertEqual(bgVar, darkTheme.bg)

        // Export state, reset slider to 10, then restore state and verify 78 returns
        let exportedRaw = await bridge.exportState()
        let exported = try XCTUnwrap(exportedRaw)
        XCTAssertTrue(exported.contains("78"))
        _ = try await webView.evaluateJavaScript("document.getElementById('gain').value = '10';")
        await bridge.restoreState(exported)
        try await waitUntil {
            (try? await webView.evaluateJavaScript("document.getElementById('gain').value")) as? String == "78"
        }

        _ = try await webView.evaluateJavaScript("""
            amberMcpApps.onNotification((msg) => { document.body.dataset.lastNotification = msg.method; });
            void 0;
            """)
        await bridge.finishResourceTeardown()
        let teardown = try await webView.evaluateJavaScript("document.body.dataset.lastNotification") as? String
        XCTAssertEqual(teardown, "ui/resource-teardown")
        XCTAssertEqual(acceptedConnections, 1, "Only the native control connection should reach the listener")

        // Cleanup
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: GenUIMCPAppsBridgeScript.handlerName,
            contentWorld: .defaultClient
        )
    }

    func testOfflineVChartAndTurnImageInBothDisplayModes() async throws {
        let html = """
        <div class="a-inline-only">概览</div>
        <div class="a-fullscreen-only">完整数据</div>
        <img src="mediaRef:image1">
        """
        let inline = GenUILiveMacHostView(
            configuration: GenUILiveWebHostConfiguration(
                surfaceID: "offline-kit", revision: 1, sessionID: UUID().uuidString,
                html: html, runtimes: ["vchart"], fallback: "概览", theme: .current(isDark: true),
                isVisible: true, isProtected: false, maxInlineHeight: 520, reloadNonce: 0,
                images: [.init(url: DesktopGenerativeUIRedTeamTests.png)]
            ),
            pool: DesktopWidgetWebPool(), onMeasuredHeight: { _, _, _ in }, onRequestDisplayMode: { $0 },
            onMessageConfirmation: { _ in false }, onTerminalCrash: { XCTFail($0) }
        )
        defer { inline.close() }
        let web = try XCTUnwrap(inline.subviews.compactMap { $0 as? WKWebView }.first)
        try await waitUntil("bundled VChart and current-turn image") {
            (try? await web.evaluateJavaScript("""
                typeof window.VChart?.default === 'function' && document.images[0]?.naturalWidth === 1 &&
                getComputedStyle(document.querySelector('.a-fullscreen-only')).display === 'none' &&
                getComputedStyle(document.querySelector('.a-inline-only')).display !== 'none'
            """)) as? Bool == true
        }
        let expanded = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
        inline.setFullscreenContainer(expanded)
        try await waitUntil("kit fullscreen styles") {
            (try? await web.evaluateJavaScript("""
                getComputedStyle(document.querySelector('.a-fullscreen-only')).display !== 'none' &&
                getComputedStyle(document.querySelector('.a-inline-only')).display === 'none'
            """)) as? Bool == true
        }
        inline.setFullscreenContainer(nil)
    }

    func testLiveHostExportsBeforeDismantleAndRestoresOnlyWithinTheSameConversation() async throws {
        let session = UUID().uuidString
        let html = #"<input id="gain" type="range" value="30">"#
        func makeHost(sessionID: String) -> GenUILiveMacHostView {
            GenUILiveMacHostView(
                configuration: GenUILiveWebHostConfiguration(
                    surfaceID: "handoff", revision: 1, sessionID: sessionID, sourceMessageID: "message",
                    html: html, runtimes: [], fallback: "参数", theme: .current(isDark: false),
                    isVisible: true, isProtected: false, maxInlineHeight: 520,
                    reloadNonce: 0
                ),
                onMeasuredHeight: { _, _, _ in }, onRequestDisplayMode: { $0 },
                onMessageConfirmation: { _ in false }, onTerminalCrash: { XCTFail($0) }
            )
        }

        let inline = makeHost(sessionID: session)
        defer { inline.close() }
        let inlineWebView = try XCTUnwrap(inline.subviews.compactMap { $0 as? WKWebView }.first)
        let inlineFallback = try XCTUnwrap(inline.subviews.compactMap { $0 as? NSTextField }.first)
        try await waitUntil { inlineFallback.isHidden }
        // No pointer or change event has populated the periodic cache.
        _ = try await inlineWebView.evaluateJavaScript("document.getElementById('gain').value = '78';")
        inline.close()

        let expanded = makeHost(sessionID: session)
        defer { expanded.close() }
        let expandedWebView = try XCTUnwrap(expanded.subviews.compactMap { $0 as? WKWebView }.first)
        let expandedFallback = try XCTUnwrap(expanded.subviews.compactMap { $0 as? NSTextField }.first)
        try await waitUntil { expandedFallback.isHidden }
        let restored = try await expandedWebView.evaluateJavaScript("document.getElementById('gain').value") as? String
        XCTAssertEqual(restored, "78")

        let otherConversation = makeHost(sessionID: session + "-other")
        defer { otherConversation.close() }
        let otherWebView = try XCTUnwrap(otherConversation.subviews.compactMap { $0 as? WKWebView }.first)
        let otherFallback = try XCTUnwrap(otherConversation.subviews.compactMap { $0 as? NSTextField }.first)
        try await waitUntil { otherFallback.isHidden }
        let isolated = try await otherWebView.evaluateJavaScript("document.getElementById('gain').value") as? String
        XCTAssertEqual(isolated, "30")
    }

    func testFullscreenReturnsSameLiveSlotAndInlineFocus() async throws {
        let pool = DesktopWidgetWebPool()
        let inline = GenUILiveMacHostView(
            configuration: GenUILiveWebHostConfiguration(
                surfaceID: "fullscreen", revision: 1, sessionID: UUID().uuidString,
                html: #"<button id="control">Focus</button><button id="other">Other</button><canvas id="chart"></canvas>"#,
                runtimes: [], fallback: "Focus", theme: .current(isDark: false),
                isVisible: true, isProtected: false, maxInlineHeight: 520, reloadNonce: 0
            ),
            pool: pool, onMeasuredHeight: { _, _, _ in }, onRequestDisplayMode: { $0 },
            onMessageConfirmation: { _ in false }, onTerminalCrash: { XCTFail($0) }
        )
        defer { inline.close() }
        inline.frame = NSRect(x: 0, y: 0, width: 320, height: 210)
        let fullscreen = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let presentation = GenUILivePresentation()
        presentation.bind(inline)
        let webView = try XCTUnwrap(inline.subviews.compactMap { $0 as? WKWebView }.first)
        let placeholder = try XCTUnwrap(inline.subviews.compactMap { $0 as? NSTextField }.first)
        try await waitUntil { placeholder.isHidden }
        _ = try await webView.evaluateJavaScript("document.querySelector('#control').focus(); document.querySelector('#chart').sample = 78;")
        XCTAssertEqual(pool.residentCount, 1)

        presentation.present(in: fullscreen)
        XCTAssertTrue(webView.superview === fullscreen)
        XCTAssertEqual(webView.frame.size, fullscreen.bounds.size)
        XCTAssertEqual(inline.frame.height, 210)
        pool.handleMemoryPressure()
        XCTAssertEqual(pool.residentCount, 1)
        try await waitUntil("fullscreen display mode") {
            (try? await webView.evaluateJavaScript("document.body.dataset.amberDisplayMode")) as? String == "fullscreen"
        }
        _ = try await webView.evaluateJavaScript("document.querySelector('#other').focus();")
        let expandedFocus = try await webView.evaluateJavaScript("document.activeElement.id") as? String
        XCTAssertEqual(expandedFocus, "other")

        presentation.dismissFullscreen(from: fullscreen)
        presentation.restoreInlineFocus()
        XCTAssertTrue(webView.superview === inline)
        XCTAssertEqual(webView.frame.height, 210)
        XCTAssertEqual(pool.residentCount, 1)
        try await waitUntil("inline focus") {
            (try? await webView.evaluateJavaScript("document.activeElement.id")) as? String == "control"
        }
        let canvasState = try await webView.evaluateJavaScript("document.querySelector('#chart').sample") as? Int
        XCTAssertEqual(canvasState, 78)
    }

    // MARK: - 5. Height Cap (520pt Mac), Oscillation Lock, Scroll-Wheel Forwarding & Degradation Switch

    func testHeightPolicyCapOscillationLockAndScrollWheelForwarding() {
        var policy = GenUILiveHeightPolicy(configuredMaxHeight: 720, platformCap: 520, initialHeight: 200)
        XCTAssertEqual(policy.maxInlineHeight, 520)
        XCTAssertEqual(policy.currentHeight, 200)

        // Stale generation & invalid heights rejected
        XCTAssertNil(policy.applyReportedHeight(300, reportedGeneration: 1, activeGeneration: 2))
        XCTAssertNil(policy.applyReportedHeight(-20, reportedGeneration: 2, activeGeneration: 2))
        XCTAssertNil(policy.applyReportedHeight(.nan, reportedGeneration: 2, activeGeneration: 2))

        // Delta <= 2pt ignored
        XCTAssertNil(policy.applyReportedHeight(201.5, reportedGeneration: 2, activeGeneration: 2))

        // Over-cap clamped to 520 and marks exceedsInlineCap for expand affordance
        XCTAssertEqual(policy.applyReportedHeight(900, reportedGeneration: 2, activeGeneration: 2), 520)
        XCTAssertTrue(policy.exceedsInlineCap)

        // Same-width oscillation locks to larger valid height
        var osc = GenUILiveHeightPolicy(configuredMaxHeight: 720, platformCap: 520, initialHeight: 200)
        osc.updateWidth(480)
        XCTAssertEqual(osc.applyReportedHeight(260, reportedGeneration: 1, activeGeneration: 1), 260)
        XCTAssertEqual(osc.applyReportedHeight(220, reportedGeneration: 1, activeGeneration: 1), 220)
        XCTAssertEqual(osc.applyReportedHeight(270, reportedGeneration: 1, activeGeneration: 1), 270)
        // 4th oscillating update locks at max(260, 220, 270, 225) = 270 and ignores subsequent downward oscillation
        _ = osc.applyReportedHeight(225, reportedGeneration: 1, activeGeneration: 1)
        XCTAssertEqual(osc.currentHeight, 270)
        XCTAssertTrue(osc.exceedsInlineCap)
        XCTAssertNil(osc.applyReportedHeight(230, reportedGeneration: 1, activeGeneration: 1))

        // Scroll-wheel forwarding on macOS inline WebView forwards vertical scroll once to nextResponder
        let recorder = ScrollWheelRecorderResponder()
        let webView = DesktopScrollForwardingWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.nextResponder = recorder
        webView.forwardsVerticalScrollToParent = true
        if let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -12, wheel2: 0, wheel3: 0),
           let nsEvent = NSEvent(cgEvent: cgEvent) {
            webView.scrollWheel(with: nsEvent)
            XCTAssertEqual(recorder.receivedScrollCount, 1)

            // Fullscreen disables forwarding so the live 3D/canvas owns wheel zoom
            webView.forwardsVerticalScrollToParent = false
            webView.scrollWheel(with: nsEvent)
            XCTAssertEqual(recorder.receivedScrollCount, 1)
        }
    }

    #if !AMBER_MAC_PREVIEW && canImport(Shared)
    func testMacLiveToolExecutionAndDegradationSwitch() {
        let html = "<!DOCTYPE html><body><canvas id=\"c\"></canvas><script>const v = 1;</script></body>"
        let args = #"{"fallback":"可拖动波形模拟器","initialHeight":300,"html":"<!DOCTYPE html><body><canvas id=\"c\"></canvas><script>const v = 1;</script></body>","runtime":["three"]}"#
        let arbiter = GenUiTurnArbiter(owner: GenUiTurnOwnerKey(conversationId: "c1", branchNodeId: "main", triggeringUserMessageId: "u1"), initialCheckpoint: nil)

        // When disabled, tool returns disabled marker without storing a live surface
        let disabledParts = DesktopGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args,
            toolCallID: "tc_off",
            sourceMessageID: "m1",
            enabled: false,
            arbiter: arbiter
        )
        guard case .failed(let disabledReason) = disabledParts else { return XCTFail("Disabled live tool must fail") }
        XCTAssertTrue(disabledReason.contains("disabled"))

        let invalid = DesktopGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args.replacingOccurrences(of: #"["three"]"#, with: #"["unsupported"]"#),
            toolCallID: "tc_invalid", sourceMessageID: "m1", enabled: true, arbiter: arbiter
        )
        guard case .failed(let invalidReason) = invalid else { return XCTFail("Unsupported runtime must fail") }
        XCTAssertTrue(invalidReason.contains("unsupported_live_runtime"))
        XCTAssertTrue(invalidReason.contains("runtime"))

        // When enabled, normalizes to zero-DDL JSON string metadata & locks turn arbiter
        let outcome = DesktopGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args,
            toolCallID: "tc_live",
            sourceMessageID: "m1",
            enabled: true,
            arbiter: arbiter
        )
        guard case .filledParts(let parts) = outcome else { return XCTFail("Valid offline widget must produce a card") }
        let textPart = parts.first as? UIMessagePart.Text
        XCTAssertEqual(textPart?.text, "可拖动波形模拟器")
        let surfaceJSON = textPart.flatMap { IosToolOutputJsonBridge.shared.metadataRawJson(part: $0, key: GenUINativeSurface.metadataKey) }
        let decoded = surfaceJSON.flatMap { GenUINativeSurface.decodeValidated(from: $0) }
        XCTAssertEqual(decoded?.mode, "live")
        XCTAssertEqual(decoded?.live?.html, html)
        XCTAssertEqual(decoded?.live?.runtime, ["three"])

        // Second render_live_widget in same turn gets already_handled
        let secondParts = DesktopGenUIWave2Runtime.executeRenderLiveWidgetTool(
            arguments: args,
            toolCallID: "tc_live_2",
            sourceMessageID: "m1",
            enabled: true,
            arbiter: arbiter
        )
        guard case .failed(let duplicateReason) = secondParts else { return XCTFail("Duplicate live card must not report success") }
        XCTAssertTrue(duplicateReason.contains("already_handled"))
    }
    #endif

    private func waitUntil(_ label: String = "Live WebView condition", timeoutSeconds: Double = 6.0, _ predicate: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(label)")
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

@MainActor
private final class MockDesktopPoolClient: DesktopWidgetWebClient {
    var live = false
    var mounts = 0
    var isActive = false
    var isVisible = true
    var canSnapshot: Bool { live }
    var pendingSnapshot: (@MainActor (NSImage?) -> Void)?

    func mount() {
        live = true
        mounts += 1
    }

    func captureSnapshot(_ completion: @escaping @MainActor (NSImage?) -> Void) {
        pendingSnapshot = completion
    }

    func finishSnapshot(_ image: NSImage?) {
        let cb = pendingSnapshot
        pendingSnapshot = nil
        cb?(image)
    }

    func suspend(with image: NSImage) {
        live = false
    }
}

private final class ScrollWheelRecorderResponder: NSResponder {
    var receivedScrollCount = 0

    override func scrollWheel(with event: NSEvent) {
        receivedScrollCount += 1
    }
}

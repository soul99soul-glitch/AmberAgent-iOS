import AppKit
@preconcurrency import WebKit
import XCTest
@testable import AmberMac

@MainActor
final class DesktopGenerativeWidgetHostTests: XCTestCase {
    func testFullHTMLAppliesPolicyBeforeGeneratedMarkupAndLoadsOfflineAssets() async throws {
        let html = """
        <!doctype html><html>
        <script>
        try {
          window.fixtureResult = eval('1 + 1');
        } catch (error) {
          window.fixtureResult = error.name;
        }
        </script>
        <link rel="stylesheet" href="http://127.0.0.1:9/fixture.css">
        <head><script src="https://amberagent.local/full-html/lucide.min.js"></script></head>
        <body><a id="section-link" href="#details">Details</a><button id="counter">0</button>
        <section id="details"></section>
        <script>
        document.getElementById('counter').addEventListener('click', event => {
          event.currentTarget.textContent = '1';
        });
        </script></body></html>
        """
        let data = try JSONSerialization.data(withJSONObject: ["html": html])
        let spec = try XCTUnwrap(String(data: data, encoding: .utf8))
        let host = DesktopFullHTMLDeckWebView.Coordinator(specJson: spec)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(DesktopFullHTMLRuntimeSchemeHandler(), forURLScheme: "amber-full-html")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        defer { host.closeDocument() }
        host.load(in: webView)

        try await wait(in: webView, for: "document.readyState === 'complete' && !!window.lucide && !!window.fixtureResult")
        let outcome = try await webView.callAsyncJavaScript(
            """
            document.getElementById('counter').click();
            return [document.compatMode, String(window.fixtureResult), document.getElementById('counter').textContent];
            """, arguments: [:], in: nil, contentWorld: .page
        )
        XCTAssertEqual(outcome as? [String], ["CSS1Compat", "EvalError", "1"], String(describing: outcome))
        _ = try await webView.evaluateJavaScript("document.getElementById('section-link').click(); true")
        try await wait(in: webView, for: "location.hash === '#details'")
    }

    func testSlidesLoadsBundledFontsAndKeepsSlideOnThemeChange() async throws {
        let spec = #"{"style":"magazine","slides":[{"title":"First"},{"title":"Second"}]}"#
        let (host, webView) = makeRichWidget(renderer: "slides", spec: spec, isDark: false)
        defer { host.closeDocument() }
        try await wait(in: webView, for: "window.__getSlideCount?.() === 2")
        let fonts = try await webView.callAsyncJavaScript(
            """
            const fonts = await Promise.all([
              document.fonts.load('16px Inter'),
              document.fonts.load('16px "Playfair Display"')
            ]);
            return fonts.map(faces => faces[0].status);
            """, arguments: [:], in: nil, contentWorld: .page
        ) as? [String]
        XCTAssertEqual(fonts, ["loaded", "loaded"])
        let light = try await webView.evaluateJavaScript("""
        window.__jumpToSlideInstant(1);
        getComputedStyle(document.querySelector('.slide')).backgroundColor;
        """) as? String
        webView.appearance = NSAppearance(named: .darkAqua)
        try await wait(in: webView, for: "getComputedStyle(document.querySelector('.slide')).backgroundColor === 'rgb(22, 21, 18)'")
        let activeSlide = try await webView.evaluateJavaScript("window.__getCurrentSlide()") as? Int
        XCTAssertNotEqual(light, "rgb(22, 21, 18)")
        XCTAssertEqual(activeSlide, 1)
    }

    func testChartUpdatesCanvasThemeInSameDocument() async throws {
        let spec = #"{"type":"bar","data":[{"id":"data","values":[{"day":"Mon","visits":12},{"day":"Tue","visits":24}]}],"xField":"day","yField":"visits"}"#
        let (host, webView) = makeRichWidget(renderer: "vchart", spec: spec, isDark: true)
        defer { host.closeDocument() }
        try await wait(in: webView, for: """
        !!document.querySelector('#root canvas') && VChart.ThemeManager.getCurrentThemeName() === 'dark'
        """)
        _ = try await webView.evaluateJavaScript("window.testChartCanvas = document.querySelector('#root canvas'); 0")
        webView.appearance = NSAppearance(named: .aqua)
        try await wait(in: webView, for: "window.VChart?.ThemeManager.getCurrentThemeName() === 'light'")
        let existingCanvas = try await webView.evaluateJavaScript("window.testChartCanvas === document.querySelector('#root canvas')") as? Bool
        XCTAssertEqual(existingCanvas, true)
    }

    func testInlineWidgetForwardsTheOriginalVerticalScrollEventOnce() throws {
        let webView = DesktopScrollForwardingWKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let responder = ScrollRecorder()
        webView.nextResponder = responder
        let wheelEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 16, wheel2: 0, wheel3: 0
        ))
        let event = try XCTUnwrap(NSEvent(cgEvent: wheelEvent))
        webView.scrollWheel(with: event)
        XCTAssertEqual(responder.events.count, 1)
        XCTAssertTrue(responder.events.first === event)
    }

    private final class ScrollRecorder: NSResponder {
        var events: [NSEvent] = []

        override func scrollWheel(with event: NSEvent) {
            events.append(event)
        }
    }

    private func makeRichWidget(renderer: String, spec: String, isDark: Bool) -> (DesktopRichSandboxWebView.Coordinator, WKWebView) {
        let host = DesktopRichSandboxWebView.Coordinator(renderer: renderer, specJson: spec)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(DesktopWidgetWebHTMLBuilder.themeUserScript(slides: true))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        host.load(in: webView)
        return (host, webView)
    }

    private func wait(in webView: WKWebView, for condition: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let ready = try? await webView.evaluateJavaScript(condition) as? Bool, ready {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Web view condition was false: \(condition)")
        throw CancellationError()
    }
}

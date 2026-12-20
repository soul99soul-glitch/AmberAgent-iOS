import XCTest
@preconcurrency import WebKit
@testable import AmberMac

@MainActor
final class DesktopGenerativeUIRedTeamTests: XCTestCase {
    private func blocked(_ cases: [String]) {
        for html in cases {
            let outcome = GenUILiveSandbox.prepareInlineDocument(rawHTML: html, runtimes: [],
                theme: .current(isDark: false), channelToken: "test")
            XCTAssertFalse(outcome.valid, String(html.prefix(80)))
            XCTAssertNil(outcome.prepared)
        }
    }

    func testRemoteResources() {
        for scheme in ["http","https","ws","wss"] {
            let url = scheme + "://outside.invalid/x"
            blocked(["<script src='\(url)'></script>", "<img src='\(url)'>", "<link href='\(url)'>"])
        }
    }

    func testNetworkAPIs() {
        blocked(["fetch('/x')", "new XMLHttpRequest()", "new WebSocket('/')", "navigator.sendBeacon('/')"]
            .map { "<script>\($0)</script>" })
    }

    func testEmbeds() {
        blocked(["iframe","object","embed","base"].map { "<\($0) src='/x'>" })
    }

    func testEventHandlersAndJavascript() {
        blocked(["<b onclick='x()'>", "<img onerror=x()>", "<body ONLOAD = 'x()'>", "<a href='javascript:alert(1)'>"])
    }

    func testStyleLeaks() {
        blocked(["<style>x{background:url(https://outside.invalid)}</style>", "<style>@import '//outside.invalid';</style>"])
    }

    func testPrototypeAndDuplicateKeys() {
        for key in ["__proto__", "constructor", "prototype"] {
            XCTAssertNil(GenUIJSON.object("{\"data\":{\"\(key)\":1}}"))
            blocked(["<script>const o={'\(key)':{}}</script>"])
        }
        for raw in [#"{"x":1,"x":2}"#, #"{"data":[{"x":1,"\u0078":2}]}"#, #"{"\u005f_proto__":0}"#] {
            XCTAssertNil(GenUIJSON.object(raw))
        }
    }

    func testBoundsAndCycles() {
        blocked([String(repeating: "界", count: 22000)])
        XCTAssertNil(GenUIJSON.object("{\"x\":\"" + String(repeating: "a", count: 65536) + "\"}"))
        let deep = String(repeating: "!", count: 7) + "true"
        let wide = "add(" + Array(repeating: "mul(1,2)", count: 32).joined(separator: ",") + ")"
        let result = GenUIFormula.evaluate([:], ["a":.string("b"), "b":.string("a"),
            "depth":.string(deep), "ops":.string(wide), "safe":.string("2+3")])
        XCTAssertEqual(Set(result.errors.keys), ["a","b","depth","ops"])
        XCTAssertEqual(result.values, ["safe":.int(5)])
    }

    static let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="

    func testMediaCapabilities() throws {
        let html = #"<img src="mediaRef:image1">"#
        let media = GenUIMedia(images: [.init(url: Self.png)], html: html)
        let token = try XCTUnwrap(media.tokens["image1"])
        let handler = GenUILiveRuntimeSchemeHandler(media: media)
        let base = "amber-full-html://live/media/"
        func request(_ path: String) throws -> URLRequest { URLRequest(url: try XCTUnwrap(URL(string: path))) }
        let valid = try request(base + token)
        XCTAssertEqual(handler.resource(valid)?.mime, "image/png")
        XCTAssertNil(GenUILiveRuntimeSchemeHandler().resource(valid))
        var post = valid
        post.httpMethod = "POST"
        XCTAssertNil(handler.resource(post))
        for suffix in ["fake","../../etc/passwd",token + "?a=1",token + "#x",token + "/x","%2e%2e/" + token] {
            XCTAssertNil(handler.resource(try request(base + suffix)))
        }
        XCTAssertNil(handler.resource(try request("https://live/media/" + token)))
        XCTAssertNil(GenUIMedia.load(.init(url: "file:///etc/passwd")))
        let doc = try XCTUnwrap(GenUILiveSandbox.prepareInlineDocument(rawHTML: html, runtimes: [],
            theme: .current(isDark: true), channelToken: "tok", media: media).prepared)
        XCTAssertTrue(doc.html.contains(base + token))
        XCTAssertTrue(doc.contentSecurityPolicy.contains("img-src data: amber-full-html://live/media/;"))
    }

    func testRuntimeRequiresDeclaration() throws {
        let vchart = URLRequest(url: try XCTUnwrap(URL(string: GenUILiveSandbox.vchartURL)))
        XCTAssertNil(GenUILiveRuntimeSchemeHandler().resource(vchart))
        let enabled = GenUILiveRuntimeSchemeHandler(runtimes: ["vchart"])
        XCTAssertGreaterThan(enabled.resource(vchart)?.data.count ?? 0, 100000)
        XCTAssertNil(enabled.resource(URLRequest(url: try XCTUnwrap(URL(string: "amber-full-html://runtime/evil.js")))))
        blocked(["<script src='/runtime/evil.js'></script>", "<script src='/runtime/vchart.min.js'></script>"])
    }

    func testBridgeRejectsForgeryOversizeAndUnknownMethod() async throws {
        let context = GenUIMCPHostContext(theme: .current(isDark: false), viewportWidth: 450, safeAreaTop: 0,
            safeAreaBottom: 0, displayMode: .inline, platform: "macos", surfaceID: "test", revision: 1)
        let bridge = GenUIMCPAppsBridgeController(sessionID: "s", surfaceID: "test", revision: 1, hostContext: context)
        let config = GenUILiveSandbox.makeWebViewConfiguration()
        let controller = config.userContentController
        controller.addScriptMessageHandler(bridge, contentWorld: .defaultClient, name: GenUIMCPAppsBridgeScript.handlerName)
        controller.addUserScript(GenUIMCPAppsBridgeScript.defaultClientRelayUserScript(channelToken: "real"))
        let web = WKWebView(frame: .zero, configuration: config)
        let generation = bridge.beginGeneration(for: web)
        let url = GenUILiveSandbox.liveOriginURL
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type":"text/html"]))
        web.loadSimulatedRequest(URLRequest(url: url), response: response, responseData: Data("<body>ok</body>".utf8))
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript("""
        for(const token of ['forged','real']) {
          window.postMessage({__amberBridgeDir:'page->host',__amberToken:token,payload:{
            jsonrpc:'2.0',id:token,method:'ui/initialize',params:{protocolVersion:'2026-01-26'}}},'*');
          if(token==='forged') window.postMessage({__amberBridgeDir:'page->host',__amberToken:token,
            payload:{jsonrpc:'2.0',method:'ui/notifications/initialized'}},'*');
        }
        """)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(bridge.isInitializedForActiveGeneration)
        _ = bridge.handleInboundMessage(["jsonrpc":"2.0","method":"ui/notifications/initialized"], fromGeneration:generation)
        XCTAssertTrue(bridge.isInitializedForActiveGeneration)
        let huge = ["x":String(repeating:"a",count:8193)]
        XCTAssertNil(GenUIMCPAppsBridgeController.filterModelContext(huge))
        for method in ["ui/update-model-context","ui/unknown"] {
            let reply = bridge.handleInboundMessage(["jsonrpc":"2.0","id":method,"method":method,
                "params":["content":huge]], fromGeneration:generation)
            XCTAssertNotNil(reply?["error"])
        }
        XCTAssertTrue(bridge.stagedModelContext.isEmpty)
    }
}

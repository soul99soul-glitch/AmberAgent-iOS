import XCTest
import WebKit
import JavaScriptCore
@testable import iosApp

@MainActor
final class GenUIRedTeamTests: XCTestCase {
    private func reject(_ inputs: [String], file: StaticString = #filePath, line: UInt = #line) {
        for html in inputs {
            XCTAssertFalse(GenUILiveSandbox.prepareInlineDocument(
                rawHTML: html, runtimes: [], theme: .current(isDark: false),
                channelToken: "test", maxChars: 65536
            ).valid, String(html.prefix(60)), file: file, line: line)
        }
    }

    func testRemoteResources() {
        for scheme in ["http","https","ws","wss"] {
            let url = scheme + "://invalid.example/x"
            reject(["<script src='\(url)'></script>", "<img src='\(url)'>","<link rel=stylesheet href='\(url)'>"])
        }
    }

    func testConnections() {
        reject(["fetch('x')","new XMLHttpRequest()","new WebSocket('x')","navigator.sendBeacon('x')"].map { "<script>\($0)</script>" })
    }

    func testEmbeddedDocuments() {
        reject(["iframe","object","embed","base"].map { "<\($0) src='x'>" })
    }

    func testEventHandlers() {
        reject(["<i onclick='run()'>","<img onerror = 'bad()'>","<body onload=x>","<a href='javascript:run()'>"])
    }

    func testStyles() {
        reject(["<style>body{background:url(https://example.org/x)}</style>", "<style>@import '//example.org';</style>"])
    }

    func testUnsafeJSONBeforeKeyFolding() {
        for key in ["constructor","prototype","__proto__", #"__pr\u006fto__"#] {
            XCTAssertNil(GenUIWire.object("{\"data\":[{\"\(key)\":1}]}"))
        }
        XCTAssertNil(GenUIWire.object(#"{"html":"a","h\u0074ml":"b"}"#))
        XCTAssertNil(GenUINativeBridgeClient.normalizeRenderLiveTool(
            toolInputJson: #"{"html":"ok","html":"bad","fallback":"test"}"#,
            surfaceId: "a", sourceMessageId: "b", sourceToolCallId: "c").surface)
    }

    func testDocumentFormulaLimitsAndCycles() {
        reject([String(repeating: "字", count: 22000),String(repeating: "x",count: 65537)])
        let expr = "sum(" + Array(repeating:"1",count:32).joined(separator:",") + ")"
        let result = GenUINativeBridgeClient.evaluateFormulas(data: [:], computed: [
            "depth":.string("!!!!!!true"),"wide":.string(expr),"a":.string("b"),"b":.string("a"),
            "code":.string("window.alert(1)"),"ok":.string("1+2")
        ])
        XCTAssertEqual(Set(result.errors.keys), ["a","b","depth","wide","code"])
        XCTAssertEqual(result.values, ["ok":.int(3)])
    }

    func testOnlyDocumentTokensAndGET() throws {
        let dir = URL.documentsDirectory.appending(path: "image-generation")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: UUID().uuidString + ".png")
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 3,height: 3)).pngData { _ in } as Data?)
        try png.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let media = GenUIMedia.load([file.absoluteString], conversation: "turn")
        let handler = GenUILiveRuntimeSchemeHandler(declared: [],media: media)
        let path = String(media.materialize("'/media/image1'").dropFirst().dropLast())
        XCTAssertNotEqual(path, "/media/image1")
        let origin = "amber-full-html://live"
        var req = URLRequest(url: try XCTUnwrap(URL(string: origin + path)))
        XCTAssertEqual(handler.resource(req)?.bytes,png)
        XCTAssertNil(GenUILiveRuntimeSchemeHandler(declared: []).resource(req))
        for method in ["POST","PUT","HEAD"] {
            req.httpMethod = method
            XCTAssertNil(handler.resource(req))
        }
        for bad in ["/media/fake","/media/../../etc/passwd","/media/%2e%2e%2fetc",path+"?x=1",path+"#x",path+"/file"] {
            XCTAssertNil(handler.resource(URLRequest(url: try XCTUnwrap(URL(string:origin + bad)))))
        }
        XCTAssertNil(GenUIMedia.load(["https://invalid.example/a","file:///etc/passwd"],conversation:"x").image("image1"))
    }

    func testUndeclaredRuntime() throws {
        let name = "amber-full-html://runtime/vchart.min.js"
        let request = URLRequest(url: try XCTUnwrap(URL(string:name)))
        XCTAssertNil(GenUILiveRuntimeSchemeHandler(declared: []).resource(request))
        let handler = GenUILiveRuntimeSchemeHandler(declared:["vchart","evil"])
        XCTAssertGreaterThan(handler.resource(request)?.bytes.count ?? 0, 1000)
        XCTAssertNil(handler.resource(URLRequest(url: try XCTUnwrap(URL(string:"amber-full-html://runtime/evil.js")))))
        reject(["<script src='\(name)'></script>", "<script src='amber-full-html://runtime/evil.js'></script>"])
    }

    func testForgedChannelAndRPC() throws {
        // Execute the actual isolated relay against an in-memory postMessage sink.
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var hits=0, listener;
        var document={addEventListener(){}};
        var window={addEventListener(_,fn){listener=fn},webkit:{messageHandlers:{
          amberMcpAppsBridge:{postMessage(){hits++;return Promise.resolve({})}}
        }}};
        function relay(token){listener({source:window,data:{__amberBridgeDir:'page->host',__amberToken:token,payload:{id:1}}})}
        """)
        context.evaluateScript(GenUIMCPAppsBridgeScript.defaultClientRelayUserScript(channelToken:"valid").source)
        XCTAssertEqual(context.evaluateScript("relay('forged');hits")?.toInt32(),0)
        XCTAssertEqual(context.evaluateScript("relay('valid');hits")?.toInt32(),1)
        let host = GenUIMCPHostContext(theme: .current(isDark: false), viewportWidth: 380, safeAreaTop: 0,
            safeAreaBottom: 0, displayMode: .inline, platform:"ios",surfaceID:"card",revision:1)
        let bridge = GenUIMCPAppsBridgeController(sessionID:"s",surfaceID:"card",revision:1,hostContext:host)
        let view = WKWebView(frame:.zero)
        let gen = bridge.beginGeneration(for:view)
        _ = bridge.handleInboundMessage(["jsonrpc":"2.0","id":1,"method":"ui/initialize",
            "params":["protocolVersion":GenUIMCPAppsBridgeScript.protocolVersion]],fromGeneration:gen)
        _ = bridge.handleInboundMessage(["jsonrpc":"2.0","method":"ui/notifications/initialized","params":[:]],fromGeneration:gen)
        XCTAssertTrue(bridge.isInitializedForActiveGeneration)
        for (i,method) in ["ui/update-model-context","tools/call","unknown/method"].enumerated() {
            let reply = bridge.handleInboundMessage(["jsonrpc":"2.0","id":i+2,"method":method,
                "params":["content":["text":String(repeating:"x",count:8193)]]],fromGeneration:gen)
            XCTAssertNotNil(reply?["error"])
        }
    }
}

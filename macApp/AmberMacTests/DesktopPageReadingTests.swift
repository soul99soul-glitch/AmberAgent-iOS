import Foundation
import Testing
@testable import AmberMac

struct DesktopPageReadingTests {
    private let url = "https://93.184.216.34/story?part=2#intro"

    private actor Fixture {
        let html: String
        let status: Int
        var urls: [URL] = []
        init(_ html: String, status: Int = 200) { self.html = html; self.status = status }
        func fetch(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            urls.append(url)
            #expect(request.httpMethod == "GET")
            #expect(!request.httpShouldHandleCookies)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            let image = url.path.hasSuffix(".png")
            let data = image ? Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")! : Data(html.utf8)
            return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": image ? "image/png" : "text/html"])!)
        }
    }

    @Test func onlyDeclaredInputsAndUntrustedRead() throws {
        let declarations = DesktopToolRegistry.declarations.filter { $0.name == "read_page" }
        #expect(declarations.count == 1)
        #expect(DesktopTaintGuard.isUntrustedSource(toolName: "read_page"))
        #expect(DesktopToolRegistry.effect(for: "read_page", arguments: "{}") == .networkRead)
        for extra in ["headers", "cookie", "script", "click", "reader", "selector"] {
            #expect(PageReading.Request(#"{"url":"https://example.org","\#(extra)":"x"}"#) == nil)
        }
        for raw in ["file:///x", "http://localhost", "https://u:p@example.org/", "https://example.org/?%74oken=abc",
                    "https://example.org/?X-Amz-Signature=x", "https://example.org/#xsec%255Ftoken=x",
                    "https://example.org/?auth-key=x", "https://example.org/?%2573ession-id=x"] {
            #expect(PageReading.Request(#"{"url":"\#(raw)"}"#) == nil)
        }
    }

    @Test func loginWallsAndEmptyDocumentsNeverLeaveTheOrigin() async throws {
        for (code, body) in [(401, "登录"), (403, "禁止"), (200, "<html><body>请先登录<img src='/image.png'></body></html>"),
                             (200, "<html><body><script>showArticle()</script></body></html>"),
                             (200, "<input type='password'><p>Private</p>")] {
            let fixture = Fixture(body, status: code)
            let output = await DesktopPageReader.run(#"{"url":"\#(url)","question":"分析图片、视频"}"#,
                conversation: "home", transport: { try await fixture.fetch($0) },
                imageReader: { _, _ in Issue.record("unexpected vision"); return "" },
                videoReader: { _, _, _ in Issue.record("unexpected video"); return nil })
            let report = try JSONDecoder().decode(VideoReading.Report.self, from: Data(output.utf8))
            #expect(!report.ok && report.source_ref == nil)
            #expect(await fixture.urls.count == 1)
        }
    }

    @Test func tailQuestionChapterAndOriginIsolation() async throws {
        let html = "<html><head><title>试读</title></head><body><article><h1>开头</h1>" +
            String(repeating: "<p>中文🙂文本\"\\</p>", count: 3000) +
            "<h2>结论</h2><p>通关口令是琥珀</p><script>alert('secret')</script></article></body></html>"
        let fixture = Fixture(html)
        func read(_ owner: String?, _ ref: String? = nil, _ target: String? = nil) async throws -> VideoReading.Report {
            var args = ["url": target ?? url, "question": "通关口令是什么"]
            if let ref { args["source_ref"] = ref; args["focus"] = "chapter:2" }
            let output = await DesktopPageReader.run(String(decoding: try JSONEncoder().encode(args), as: UTF8.self),
                conversation: owner, transport: { try await fixture.fetch($0) })
            #expect(output.utf8.count <= (ref == nil ? 10240 : 49152))
            #expect(!output.contains("secret"))
            return try JSONDecoder().decode(VideoReading.Report.self, from: Data(output.utf8))
        }
        let first = try await read("home")
        #expect(first.ok && first.excerpt?.contains("琥珀") == true)
        let ref = try #require(first.source_ref)
        let next = try await read("home", ref)
        #expect(next.source_ref == ref && next.excerpt?.contains("开头") == false)
        #expect(try await read("other", ref).source_ref != ref)
        #expect(try await read("home", ref, url + "2").source_ref != ref)
        #expect(try await read(nil, ref).source_ref == nil)
    }

    @Test func captionsAreNotVisionAndVideoFailurePreservesText() async throws {
        let fixture = Fixture("<html><body><p>正文</p><img src='/image.png' alt='地图'><p>后记</p><iframe src='https://www.youtube.com/embed/abcdefghijk'></iframe></body></html>")
        let first = await DesktopPageReader.run(#"{"url":"\#(url)"}"#, conversation: "home",
            transport: { try await fixture.fetch($0) })
        let body = try JSONDecoder().decode(VideoReading.Report.self, from: Data(first.utf8))
        #expect(body.excerpt?.contains("地图") == true && !body.evidence.contains("images"))
        #expect(await fixture.urls.count == 1)
        let output = await DesktopPageReader.run(#"{"url":"\#(url)","question":"图片和视频内容"}"#, conversation: "home",
            transport: { try await fixture.fetch($0) }, imageReader: { data, _ in
                #expect(!data.isEmpty)
                return "实际读图"
            }, videoReader: { media, _, _ in
                #expect(media.absoluteString == "https://www.youtube.com/watch?v=abcdefghijk")
                return nil
            })
        let result = try JSONDecoder().decode(VideoReading.Report.self, from: Data(output.utf8))
        #expect(result.evidence.contains("images") && result.evidence.contains("text"))
        #expect(output.contains("实际读图") && output.contains("正文") && !output.contains("base64"))
        #expect(result.source_ref != nil && result.limitations.contains { $0.contains("视频") })
    }

    @Test func staleChapterReturnsNewDirectoryWithoutReadingReplacement() async throws {
        func read(_ html: String, _ ref: String?) async throws -> VideoReading.Report {
            let fixture = Fixture("<html><body>\(html)</body></html>")
            var args = ["url": url]
            if let ref { args["source_ref"] = ref; args["focus"] = "chapter:1" }
            let output = await DesktopPageReader.run(String(decoding: try JSONEncoder().encode(args), as: UTF8.self),
                conversation: "home", transport: { try await fixture.fetch($0) })
            return try JSONDecoder().decode(VideoReading.Report.self, from: Data(output.utf8))
        }
        let original = try await read("<h1>原章</h1><p>原文</p>", nil)
        let ref = try #require(original.source_ref)
        let html = "<h1>新增章</h1><p>不能误读</p><h2>原章</h2>"
        let stale = try await read(html, ref)
        #expect(!stale.ok && stale.excerpt == "" && !stale.limitations.isEmpty)
        #expect(stale.outline?.map(\.text) == ["新增章", "原章"])
        let next = try #require(stale.source_ref)
        #expect(next != ref)
        #expect(try await read(html, next).ok)
    }

    @Test func chapterMediaFollowsDOMAndTimeRequiresVideoEvidence() async throws {
        let fixture = Fixture("""
        <html><body><h1>甲</h1><img src="/one.png"><iframe src="https://youtu.be/aaaaaaaaaaa"></iframe>
        <h2>乙</h2><img src="/two.png"><a href="https://youtu.be/bbbbbbbbbbb">视频</a>
        <h2>丙</h2><p>正文</p></body></html>
        """)
        func read(_ focus: String) async throws -> VideoReading.Report {
            let output = await DesktopPageReader.run(#"{"url":"\#(url)","focus":"\#(focus)","question":"图片和视频"}"#,
                conversation: "home", transport: { try await fixture.fetch($0) }, imageReader: { _, _ in "读图" },
                videoReader: { video, _, time in
                    #expect(focus != "chapter:3")
                    if focus == "chapter:2" { #expect(video.absoluteString.hasSuffix("bbbbbbbbbbb")) }
                    if let time {
                        #expect(time == focus)
                        return .init(ok: true, source: "web", executor: "mac_local", evidence: ["metadata"], excerpt: "标题")
                    }
                    return nil
                })
            return try JSONDecoder().decode(VideoReading.Report.self, from: Data(output.utf8))
        }
        let second = try await read("chapter:2")
        #expect(second.evidence.contains("images"))
        #expect(await fixture.urls.last?.path == "/two.png")
        let third = try await read("chapter:3")
        #expect(!third.evidence.contains("images") && third.limitations.contains { $0.contains("本章") })
        #expect(await fixture.urls.count == 3)
        let time = try await read("time:1-3")
        #expect(!time.ok && time.excerpt?.contains("正文") == true && time.outline?.count == 3)
        #expect(time.limitations.contains { $0.contains("视频") })
    }
}

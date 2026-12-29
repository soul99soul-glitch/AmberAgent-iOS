import Foundation
import ImageIO
import UniformTypeIdentifiers

enum DesktopPageReader {
    typealias ImageReader = @Sendable (Data, String) async throws -> String
    typealias VideoReader = @Sendable (URL, String?, String?) async -> VideoReading.Report?

    @MainActor static func read(_ input: String, conversation: String, settings: DesktopSettings?, canWatch: Bool) async -> String {
        let video = DesktopVideoWatchService.configured(settings)
        return await run(input, conversation: conversation, transport: { request in
            let (response, data) = try await IOSURLSessionSearchHTTPTransport(readingPage: true).sendPublic(request, maximumResponseBytes: 4 * 1024 * 1024)
            return (data, response)
        }, imageReader: DesktopVideoWatchService.configured(settings, pageImage: true).describe, videoReader: { url, question, focus in
            guard canWatch else { return nil }
            var args: DesktopVideoWatchService.Arguments = ["url": .string(url.absoluteString)]
            if let question { args["question"] = .string(question) }
            if let focus { args["focus"] = .string(focus) }
            return await video.watch(args, remote: false, conversationId: conversation).wire
        })
    }

    static func run(_ input: String, conversation: String?, transport: DesktopSearchHTTPHandler,
                    imageReader: ImageReader? = nil, videoReader: VideoReader? = nil) async -> String {
        let executor = "mac_local"
        guard let request = PageReading.Request(input) else { return PageReading.failure(executor) }
        do {
            // Recheck public access before every read, including when reusing a parsed page.
            let (final, html) = try await DesktopSearchEngine.fetchScrapePage(request.url.absoluteString,
                anonymous: true, transport: transport)
            try Task.checkCancellation()
            let scope = VideoReading.Scope(device: executor, conversation: conversation,
                source: ["read_page", request.url.absoluteString, final.absoluteString, html])
            let cached = await VideoReadingCache.shared.page(request.ref, scope: scope)
            var page: Parsed
            if let cached, !request.wantsImages, !request.wantsVideo {
                page = Parsed(document: cached)
            } else {
                page = try parse(html, base: final)
            }
            guard page.document.hasText else {
                return PageReading.failure(executor, "未取得公开正文，页面可能需要登录或动态加载。")
            }
            var report = page.document.report(request, executor: executor, cacheHit: cached != nil)
            if !report.ok {
                if request.ref != nil, cached == nil, request.focus?.hasPrefix("chapter:") == true {
                    report.source_ref = await VideoReadingCache.shared.putPage(page.document, scope: scope)
                }
                return report.json(focused: request.focus != nil)
            }
            let chapter = request.focus.flatMap { $0.hasPrefix("chapter:") ? $0 : nil }
            if request.wantsImages {
                var analysis: String?
                let image = page.images.first { chapter == nil || chapter == $0.chapter }
                if image == nil, chapter != nil { report.limitations.append("本章没有可读取的配图。") }
                if let imageReader, let image,
                   let data = try? await fetchImage(image.url, transport: transport) {
                    analysis = try? await imageReader(data, request.question ?? "")
                }
                PageReading.mergeImage(analysis, into: &report)
            }
            if request.wantsVideo {
                try Task.checkCancellation()
                var video: VideoReading.Report?
                if let candidate = page.videos.first(where: { chapter == nil || chapter == $0.chapter }) {
                    let time = request.focus.flatMap { $0.hasPrefix("time:") ? $0 : nil }
                    video = await videoReader?(candidate.url, request.question, time)
                } else if chapter != nil {
                    report.limitations.append("本章没有可读取的公开视频。")
                }
                PageReading.mergeVideo(video, focus: request.focus, into: &report)
            }
            try Task.checkCancellation()
            report.source_ref = cached != nil ? request.ref : await VideoReadingCache.shared.putPage(page.document, scope: scope)
            return report.json(focused: request.focus != nil)
        } catch {
            return PageReading.failure(executor, Task.isCancelled ? "已停止阅读。" : "无法读取公开网页，请检查地址、登录要求或访问限制。")
        }
    }

    private struct Parsed {
        var document = PageReading.Document()
        var images: [(chapter: String?, url: URL)] = []
        var videos: [(chapter: String?, url: URL)] = []
    }

    private static func parse(_ html: String, base: URL) throws -> Parsed {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !html.localizedCaseInsensitiveContains("<!ENTITY"),
              html.range(of: #"(?i)<input\b[^>]*type\s*=\s*['"]?password\b|<(?:div|iframe)\b[^>]*(?:g-recaptcha|hcaptcha|cf-challenge)"#,
                         options: .regularExpression) == nil else { throw URLError(.userAuthenticationRequired) }
        var page = Parsed()
        if !html.contains("<") {
            for line in html.split(whereSeparator: \.isNewline) { page.document.append(String(line)) }
        } else {
            let document = try XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
            if let title = try document.nodes(forXPath: "//title").first?.stringValue, !PageReading.sensitive(title) {
                page.document.title = PageReading.scrubLinks(title)
            }
            let body = try document.nodes(forXPath: "//article | //main").first ?? document.nodes(forXPath: "//body").first
            var chapter = 0
            var buffer = ""
            func flush() {
                page.document.append(buffer)
                buffer = ""
            }
            func visit(_ node: XMLNode) {
                if node.kind == .text { buffer += node.stringValue ?? ""; return }
                guard let element = node as? XMLElement, let tag = element.name?.lowercased(),
                      !["script", "style", "noscript", "svg", "form", "nav", "footer", "template"].contains(tag),
                      element.attribute(forName: "hidden") == nil,
                      element.attribute(forName: "aria-hidden")?.stringValue != "true" else { return }
                let block = ["p", "div", "li", "br", "section", "blockquote", "figure", "tr", "details", "summary"].contains(tag)
                if block { flush() }
                if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(tag) {
                    flush()
                    chapter += 1
                    page.document.append(element.stringValue ?? "", anchor: "chapter:\(chapter)")
                    return
                }
                if tag == "img" {
                    flush()
                    if let alt = element.attribute(forName: "alt")?.stringValue { page.document.append(alt, caption: true) }
                    if let path = element.attribute(forName: "src")?.stringValue,
                       let raw = URL(string: path, relativeTo: base)?.absoluteURL,
                       let url = PageReading.safeURL(raw.absoluteString) {
                        page.images.append(("chapter:\(chapter)", url))
                    }
                }
                if ["video", "iframe", "a", "source"].contains(tag),
                   let path = element.attribute(forName: tag == "a" ? "href" : "src")?.stringValue,
                   let raw = URL(string: path, relativeTo: base)?.absoluteURL, let url = PageReading.publicVideo(raw.absoluteString) {
                    page.videos.append(("chapter:\(chapter)", url))
                }
                for child in element.children ?? [] { visit(child) }
                if block { flush() }
            }
            if let body { visit(body) }
            flush()
            if page.images.isEmpty,
               let image = DesktopSearchEngine.extractHeroImageURLs(from: html).compactMap(PageReading.safeURL).first {
                page.images.append((nil, image))
            }
        }
        let start = page.document.title + "\n" + page.document.blocks.prefix(5).map(\.text).joined(separator: "\n")
        guard !PageReading.isWall(start) else { throw URLError(.userAuthenticationRequired) }
        return page
    }

    private static func fetchImage(_ url: URL, transport: DesktopSearchHTTPHandler) async throws -> Data {
        guard !PageReading.blockedPath(url) else { throw URLError(.badURL) }
        var request = URLRequest(url: try await DesktopPublicSearchURL.validate(url), timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        let (bytes, response) = try await transport(request)
        guard response.statusCode == 200, response.mimeType?.hasPrefix("image/") == true,
              bytes.count <= 4 * 1024 * 1024, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1440,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { throw URLError(.cannotDecodeContentData) }
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw URLError(.cannotDecodeContentData) }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw URLError(.cannotDecodeContentData) }
        return output as Data
    }
}

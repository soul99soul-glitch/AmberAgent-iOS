import Foundation
import CryptoKit

/// The session never follows redirects. Only the short-link resolver reads Location, without cookies.
private final class BiliNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
enum IOSBiliSubtitles {
    private static let api = URL(string: "https://api.bilibili.com/x/")!
    private static let redirectPolicy = BiliNoRedirect()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()

    static func load(_ url: URL, ref: String? = nil, conversationId: String? = nil) async -> IOSWatchVideo.Report? {
        let registry = IOSWebMountController.shared.registry
        guard let cookie = await IOSWebMountCookieStore().biliSession(
            for: api.appendingPathComponent("web-interface/view"), registry: registry
        ) else { return nil }
        let scope = VideoReading.Scope(device: "ios_local", conversation: conversationId,
                                       source: ["watch_video", "bilibili", url.absoluteString, cookie.value])
        if var cached = await VideoReadingCache.shared.get(ref, scope: scope) {
            cached.source_ref = ref
            return cached
        }
        var report = await read(url, cookie: cookie) { request in
            guard registry.site(id: "bilibili")?.enabled == true else { throw CancellationError() }
            let (data, response) = try await session.data(for: request, delegate: redirectPolicy)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
        if let material = report, registry.site(id: "bilibili")?.enabled == true {
            report?.source_ref = await VideoReadingCache.shared.put(material, scope: scope)
        }
        return report
    }

    typealias Fetch = (URLRequest) async throws -> (Data, HTTPURLResponse)

    static func read(_ original: URL, cookie: HTTPCookie, fetch: Fetch) async -> IOSWatchVideo.Report? {
        guard let report = await fetchReport(original, cookie: cookie, fetch: fetch) else { return nil }
        // Inspect the decoded fields, including partial results and JSON-escaped echoes.
        for field in [report.title, report.author, report.transcript_excerpt].compactMap({ $0 }) {
            if field.contains(cookie.value) || IOSWatchVideo.hasCredentials(field) { return nil }
        }
        return report
    }

    private static func fetchReport(_ original: URL, cookie: HTTPCookie, fetch: Fetch) async -> IOSWatchVideo.Report? {
        var report = IOSWatchVideo.Report(source: "bilibili", executor: "ios_site_only")
        func get(_ url: URL) async throws -> [String: Any] {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            if url.host == api.host {
                guard IOSWebMountCookieStore.matchesBiliSession(cookie, url: url) else { throw URLError(.userAuthenticationRequired) }
                request.allHTTPHeaderFields = (request.allHTTPHeaderFields ?? [:]).merging(
                    HTTPCookie.requestHeaderFields(with: [cookie])) { _, new in new }
            }
            let (data, response) = try await fetch(request)
            guard response.statusCode == 200, data.count <= 4 * 1024 * 1024,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw URLError(.badServerResponse)
            }
            return json
        }
        func endpoint(_ path: String, _ query: [URLQueryItem]) -> URL {
            api.appendingPathComponent(path).appending(queryItems: query)
        }
        do {
            var url = original
            if original.host?.lowercased() == "b23.tv" {
                guard original.port == nil, original.user == nil, original.password == nil,
                      var parts = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return nil }
                parts.scheme = "https"
                guard let short = parts.url else { return nil }
                let (_, response) = try await fetch(URLRequest(url: short))
                guard (300..<400).contains(response.statusCode),
                      let location = response.value(forHTTPHeaderField: "Location"),
                      let target = URL(string: location, relativeTo: short)?.absoluteURL else { return nil }
                url = target
            }
            guard let host = url.host?.lowercased(), host == "bilibili.com" || host.hasSuffix(".bilibili.com"),
                  let id = url.pathComponents.first(where: { $0.range(of: #"^(BV[A-Za-z0-9]{10}|av[0-9]+)$"#,
                                                                 options: .regularExpression) != nil }) else { return nil }
            let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "p" })?.value.flatMap(Int.init) ?? 1
            let key = id.hasPrefix("BV") ? URLQueryItem(name: "bvid", value: id)
                : URLQueryItem(name: "aid", value: String(id.dropFirst(2)))
            let view = try await get(endpoint("web-interface/view", [key]))
            guard let info = view["data"] as? [String: Any], let bvid = info["bvid"] as? String, page > 0 else { return nil }
            let pages = info["pages"] as? [[String: Any]] ?? []
            let selected = pages.first { $0["page"] as? Int == page }
            guard let cid = selected?["cid"] as? Int ?? (page == 1 ? info["cid"] as? Int : nil) else { return nil }
            report.title = info["title"] as? String
            report.author = (info["owner"] as? [String: Any])?["name"] as? String
            report.duration_seconds = selected?["duration"] as? Double ?? info["duration"] as? Double
            report.evidence = ["metadata"]

            let nav = try await get(api.appendingPathComponent("web-interface/nav"))
            guard let account = nav["data"] as? [String: Any], account["isLogin"] as? Bool == true,
                  let images = account["wbi_img"] as? [String: String],
                  let mix = mixKey(images) else { return report }
            let query = [URLQueryItem(name: "bvid", value: bvid), URLQueryItem(name: "cid", value: String(cid)),
                         URLQueryItem(name: "wts", value: String(Int(Date().timeIntervalSince1970)))]
            let player = endpoint("player/wbi/v2", query)
            let digest = Insecure.MD5.hash(data: Data(((player.query ?? "") + mix).utf8))
                .map { String(format: "%02x", $0) }.joined()
            let result = try await get(player.appending(queryItems: [.init(name: "w_rid", value: digest)]))
            let data = result["data"] as? [String: Any]
            let subtitles = data?["subtitle"] as? [String: Any]
            let tracks = (subtitles?["subtitles"] as? [[String: Any]] ?? []).filter {
                ($0["subtitle_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            func rank(_ track: [String: Any]) -> Int {
                let lang = (track["lan"] as? String ?? "").lowercased()
                return lang.hasPrefix("zh") ? 0 : lang.hasPrefix("ai-zh") ? 1 : lang.contains("en") ? 2 : 3
            }
            guard let raw = tracks.min(by: { rank($0) < rank($1) })?["subtitle_url"] as? String,
                  let file = URL(string: raw.hasPrefix("//") ? "https:" + raw : raw),
                  file.scheme == "https", file.user == nil, file.password == nil, file.port == nil,
                  let cdn = file.host?.lowercased(), cdn.hasSuffix(".hdslb.com") || cdn.hasSuffix(".bilibili.com"),
                  cdn != api.host else { return report }
            let subtitle = try await get(file)
            let body = subtitle["body"] as? [[String: Any]] ?? []
            let lines: [String] = body.compactMap { cue in
                guard let start = cue["from"] as? Double, start >= 0, start < 1e8,
                      let text = (cue["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return nil }
                return String(format: "[%02d:%02d] %@", Int(start) / 60, Int(start) % 60, text)
            }
            if !lines.isEmpty {
                report.transcript_excerpt = lines.joined(separator: "\n")
                report.evidence.append("subtitles")
                report.ok = true
            }
        } catch {
            // Server and transport errors can carry request data. Never forward them.
        }
        return report.evidence.isEmpty ? nil : report
    }

    private static func mixKey(_ images: [String: String]) -> String? {
        let keys = ["img_url", "sub_url"].compactMap { images[$0].flatMap(URL.init(string:))?.deletingPathExtension().lastPathComponent }
        let bytes = Array(keys.joined().utf8)
        guard bytes.count == 64 else { return nil }
        let indices = [46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,14,39,12,38,41,13]
        return String(decoding: indices.map { bytes[$0] }, as: UTF8.self)
    }
}

import CryptoKit
import Foundation
import UIKit
import WebKit

typealias IOSPageVideoReader = @MainActor (URL, String?, String?) async -> VideoReading.Report?

@MainActor
struct IOSPageReader {
    let controller: IOSWebMountController
    let commands: IOSWebMountLocalCommands
    private var sessions: IOSWebMountSessionStore { controller.sessionStore }
    private let executor = "ios_local"

    func read(_ input: String, context: IOSWebMountExecutionContext?, allowUnlistedHosts: Bool,
              visualRead: IOSWebMountVisualReadHandler?, video: IOSPageVideoReader?) async -> String {
        guard let request = PageReading.Request(input) else { return PageReading.failure(executor) }
        let site = controller.registry.site(for: request.url)
        guard controller.settings.globalEnabled, context?.hasCompleteBinding != false,
              UIApplication.shared.applicationState == .active, site?.enabled ?? allowUnlistedHosts else {
            return PageReading.failure(executor, "请在前台开启站点功能并确认该网址已获准。")
        }
        do {
            return try await read(request, site: site, context: context, allowUnlistedHosts: allowUnlistedHosts,
                                  visualRead: visualRead, video: video)
        } catch {
            return PageReading.failure(executor, Task.isCancelled ? "已停止阅读。" : "页面、站点权限或会话已变化，请重新打开原网址。")
        }
    }

    private func read(_ request: PageReading.Request, site: IOSWebMountSite?, context: IOSWebMountExecutionContext?,
                      allowUnlistedHosts: Bool, visualRead: IOSWebMountVisualReadHandler?,
                      video: IOSPageVideoReader?) async throws -> String {
        let hosts = site?.allowedHosts ?? [request.url.host ?? ""]
        var policy = IOSWebMountURLPolicy(settings: controller.settings, allowUnlistedHosts: allowUnlistedHosts,
                                          allowFakeIPFallback: true)
        policy.readingHosts = hosts
        _ = try await policy.validateResolvedPublicHost(request.url.absoluteString, site: site, resolveHost: controller.resolveHost).get()
        let id = try sessions.readingSession(url: request.url, site: site, context: context)
        guard sessions.record(sessionId: id)?.backend == .local else { throw URLError(.unsupportedURL) }
        sessions.beginToolUse(sessionId: id)
        defer { sessions.endToolUse(sessionId: id) }
        let args = ["session_id": id, "url": request.url.absoluteString]
        let runtime = try controller.sessionRuntime(from: args, context: context)
        (runtime as? IOSWebMountWKRuntime)?.setNavigationPolicy(policy, site: site, resolveHost: controller.resolveHost)
        func address() -> URL? {
            runtime.webView?.url ?? runtime.snapshot.currentURL.flatMap(URL.init(string:))
        }
        func checkAccess(requireControl: Bool = true) throws {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState == .active, controller.settings.globalEnabled,
                  controller.registry.site(for: request.url) == site,
                  sessions.runtimeIfPresent(sessionId: id) === runtime,
                  let record = sessions.record(sessionId: id), !record.needsReopen,
                  record.controlOwner != .user else { throw URLError(.cancelled) }
            if let context {
                guard record.ownerRunId == context.runId, record.ownerConversationId == context.conversationId,
                      !requireControl || record.controlOwner == .agent else { throw URLError(.cancelled) }
            }
        }
        try checkAccess()
        if address() != request.url || runtime.snapshot.status != .ready {
            let opened = try await commands.openResult(args: args, context: context, allowUnlistedHosts: allowUnlistedHosts,
                                                       readingHosts: hosts)
            guard IOSWebMountController.parseObject(opened)["ok"] as? Bool == true else {
                return PageReading.failure(executor, "当前站点不可用、未获准或打开超时。")
            }
        }
        try checkAccess()
        guard let final = address(), controller.registry.site(for: final) == site else { throw URLError(.badURL) }
        _ = try await policy.validateResolvedPublicHost(final.absoluteString, site: site, resolveHost: controller.resolveHost).get()
        let start = try await runtime.state()
        guard let document = start["document_id"] as? String, !document.isEmpty else { throw URLError(.badServerResponse) }
        func verify(requireControl: Bool = true) async throws -> String {
            let state = try await runtime.state()
            try checkAccess(requireControl: requireControl)
            guard address() == final, state["document_id"] as? String == document,
                  let snapshot = state["snapshot_id"] as? String, !snapshot.isEmpty,
                  runtime.snapshot.status == .ready else { throw URLError(.badServerResponse) }
            return snapshot
        }
        guard let finalHost = IOSWebMountURLPolicy.normalizedHost(final.host) else { throw URLError(.badURL) }
        func currentSession() async -> (key: String, isPublic: Bool) {
            guard let store = runtime.webView?.configuration.websiteDataStore.httpCookieStore else { return ("", false) }
            let domains = hosts.compactMap(IOSWebMountURLPolicy.normalizedHost) + [finalHost]
            let cookies = await store.allCookies().filter { cookie in
                guard let domain = IOSWebMountURLPolicy.normalizedHost(cookie.domain) else { return false }
                return domains.contains { $0 == domain || $0.hasSuffix("." + domain) }
            }
            let values = cookies.map { [$0.domain, $0.path, $0.name, $0.value].joined(separator: "\u{0}") }.sorted()
            let key = Data(SHA256.hash(data: Data(values.joined(separator: "\u{0}").utf8))).base64EncodedString()
            let landingSite = controller.registry.site(for: final)
            return (key, landingSite == site && IOSWebMountURLPolicy.isAnonymousReadingSession(site: landingSite, cookies: cookies))
        }
        let session = await currentSession()
        func scope(_ snapshot: String) -> VideoReading.Scope? {
            VideoReading.Scope(device: executor, conversation: context?.conversationId,
                source: ["read_page", request.url.absoluteString, final.absoluteString, site?.id ?? "", id, snapshot, session.key])
        }
        let current = try await verify()
        let cache = VideoReadingCache.shared
        let cached = await cache.page(request.ref, scope: scope(current))
        if let cached, !request.wantsImages, !request.wantsVideo {
            guard try await verify() == current else { throw URLError(.cancelled) }
            var report = cached.report(request, executor: executor, cacheHit: true)
            if report.ok { report.source_ref = request.ref }
            return report.json(focused: request.focus != nil)
        }

        var page = PageReading.Document()
        var snapshot = current
        var media: URL?
        var seen = Set<String>()
        var safeForVision = session.isPublic
        var redactedPage = false
        let deadline = ContinuousClock.now + .seconds(12)
        for step in 0..<4 {
            let wait = try? await runtime.interact(method: "wait", selector: nil, text: nil,
                                                   options: ["condition": "dom_stable", "wait_ms": 1500])
            snapshot = try await verify()
            let raw = try await commands.extractResult(args: ["session_id": id, "mode": "readable", "max_chars": 80000],
                                                       context: context)
            let fields = IOSWebMountController.parseObject(raw)
            guard let body = fields["result"] as? [String: Any] else { throw URLError(.badServerResponse) }
            let text = body["text"] as? String ?? ""
            let title = body["title"] as? String ?? runtime.snapshot.title ?? ""
            redactedPage = fields["credential_redacted"] as? Bool == true
            if redactedPage || PageReading.sensitive(text) || PageReading.sensitive(title) {
                safeForVision = false
            }
            if redactedPage {
                // A credential group can span rows. Discard earlier rows and never reopen the raw DOM for this report.
                guard !PageReading.isWall(title + "\n" + text) else { return PageReading.failure(executor, "页面要求登录或验证。") }
                page = PageReading.Document()
                for line in text.split(whereSeparator: \.isNewline) { page.append(String(line)) }
                page.limitations.append("已隐藏疑似凭据，仅保留脱敏正文。")
                break
            }
            let info = try await (runtime as? IOSWebMountWKRuntime)?.readingSections() ?? body
            guard try await verify() == snapshot else { throw URLError(.badServerResponse) }
            guard info["blocked"] as? Bool != true, !PageReading.isWall(title + "\n" + text) else {
                return PageReading.failure(executor, "页面要求登录或验证，请在站点中完成后重试。")
            }
            if !PageReading.sensitive(title) { page.title = PageReading.scrubLinks(title) }
            let previous = page.blocks.count
            let rows = info["rows"] as? [[String: String]] ?? []
            if !rows.contains(where: { $0["tag"] != "img" }), !text.isEmpty {
                for line in text.split(whereSeparator: \.isNewline) where seen.insert(String(line)).inserted {
                    page.append(String(line))
                }
            }
            for row in rows {
                guard let value = row["text"], let ref = row["ref"], ref.hasPrefix("wm:"),
                      !PageReading.sensitive(value), seen.insert(ref + "\n" + value).inserted else { continue }
                let clean = IOSWebMountRedactor.redactedCredentialGroups(value)
                guard !clean.1 else { continue }
                page.append(IOSWebMountRedactor.redactedText(clean.0), anchor: "element:" + ref, caption: row["tag"] == "img")
            }
            media = media ?? (info["media"] as? [String])?.compactMap(PageReading.publicVideo).first
            if wait?["matched"] as? Bool != true {
                safeForVision = false
                page.limitations.append("页面尚未稳定，仅返回已见内容。")
                break
            }
            if info["truncated"] as? Bool == true || body["text_truncated"] as? Bool == true {
                page.limitations.append("页面较长，仅读取已提取的部分。")
                break
            }
            guard info["more"] as? Bool == true else { break }
            let question = request.question ?? ""
            let enough = question.isEmpty
                ? page.blocks.reduce(0) { $0 + $1.text.utf8.count } >= 8192
                : page.blocks.contains { $0.text.localizedCaseInsensitiveContains(question) }
            if previous == page.blocks.count || step == 3 || ContinuousClock.now >= deadline ||
                request.wantsImages || request.focus != nil || enough {
                page.limitations.append("仅读取已加载区域。")
                break
            }
            try checkAccess()
            let scroll = try await runtime.interact(method: "scroll", selector: nil, text: nil,
                options: ["snapshot_id": snapshot, "dy": 640])
            guard scroll["ok"] as? Bool == true else { page.limitations.append("无法继续向下读取。"); break }
        }
        guard try await verify() == snapshot else { throw URLError(.badServerResponse) }
        let visual = redactedPage ? nil : try? await commands.visualSnapshotResult(args: ["session_id": id], context: context)
        let result = IOSWebMountController.parseObject(visual ?? "")["result"] as? [String: Any]
        let candidates = result?["visual_candidates"] as? [[String: Any]] ?? []
        let pictures = candidates.filter { ["img", "canvas", "picture"].contains($0["tag"] as? String ?? "") }
        if let pic = pictures.first, let ref = pic["ref"] as? String, ref.hasPrefix("wm:"),
           !page.blocks.contains(where: { $0.anchor == "element:" + ref }) {
            let value = try? await commands.getResult(args: ["session_id": id, "target": ref, "snapshot_id": snapshot,
                                                            "kind": "attr", "attr_name": "alt"], context: context)
            let attrs = IOSWebMountController.parseObject(value ?? "")["result"] as? [String: Any]
            page.append(attrs?["value"] as? String ?? pic["alt"] as? String ?? "", anchor: "element:" + ref, caption: true)
        }
        var report = page.report(request, executor: executor, cacheHit: cached != nil && snapshot == current)
        guard request.focus == nil || report.excerpt?.isEmpty == false else { return report.json() }
        if request.wantsImages {
            var analysis: String?
            if safeForVision, !pictures.isEmpty, let visualRead, try await verify() == snapshot {
                let output = try? await commands.visualReadResult(args: ["session_id": id, "question": request.question ?? ""],
                    context: context, reader: { capture, question in
                        guard await currentSession() == session, try await verify() == snapshot else {
                            throw URLError(.cancelled)
                        }
                        return try await visualRead(capture, question)
                    })
                let object = IOSWebMountController.parseObject(output ?? "")
                if object["ok"] as? Bool == true { analysis = object["analysis"] as? String }
            }
            PageReading.mergeImage(analysis, into: &report)
        }
        if request.wantsVideo {
            var watched: VideoReading.Report?
            if safeForVision, let media, let video, await currentSession() == session, try await verify() == snapshot {
                watched = await video(media, request.question, request.focus.flatMap { $0.hasPrefix("time:") ? $0 : nil })
            }
            PageReading.mergeVideo(watched, focus: request.focus, into: &report)
        }
        // Video may outlast the two-minute control lease. Final validation is read-only.
        guard await currentSession() == session, try await verify(requireControl: false) == snapshot else {
            throw URLError(.cancelled)
        }
        if !report.ok && !page.hasText { report.limitations.append("未读到可核对的页面内容。") }
        if report.ok && page.hasText {
            report.source_ref = cached != nil && snapshot == current ? request.ref : await cache.putPage(page, scope: scope(snapshot))
        }
        return report.json(focused: request.focus != nil)
    }
}
